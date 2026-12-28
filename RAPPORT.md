# Rapport — Examen Kubernetes

L'application (backend FastAPI, frontend React, Dockerfiles, script d'initialisation) est fournie avec l'énoncé. Ce rapport porte sur son déploiement.

## Architecture (vue d'ensemble de l'application)

```
navigateur ── HTTPS ── Ingress nginx ──┐
                             ▼
  namespace todolist     Service frontend:80 ── pod Nginx
                                                   │  /api, /health, /ready
                             Service backend:8000 ◄┘
                                   │
                             pod FastAPI ──► API Kubernetes (création de pods)
                                   │
  namespace db           Service postgres:5432 ── pod PostgreSQL ── PVC 1 Gi

  namespace monitoring   Prometheus ── relève /metrics du backend ──► Alertmanager
                             ▲
                          Grafana

  namespace vault        Vault ── comptes PostgreSQL temporaires en lecture seule
  namespace logging      Fluent Bit ──► OpenSearch ──► OpenSearch Dashboards
  namespace cert-manager cert-manager ── Secret TLS de l'Ingress
```

## Environnement

Minikube (driver Docker, sous WSL2), un seul nœud, 4 CPU, 8 Gio de mémoire, Kubernetes 1.35.

## Reproduire le déploiement

```bash
minikube start -p examen --driver=docker --cpus=4 --memory=8192 --kubernetes-version=v1.35.0

docker build -t exam-kubernetes-backend:latest ./backend
docker build -t exam-kubernetes-frontend:latest --build-arg VITE_API_BASE_URL="" ./frontend
minikube -p examen image load exam-kubernetes-backend:latest
minikube -p examen image load exam-kubernetes-frontend:latest

kubectl apply -f manifests/namespaces.yaml
./manifests/create-secrets.sh
kubectl apply -f manifests/rbac.yaml -f manifests/database/ -f manifests/backend/ -f manifests/frontend/
kubectl rollout status deploy/backend -n todolist

POD=$(kubectl get pod -n todolist -l app=backend -o jsonpath='{.items[0].metadata.name}')
kubectl cp resources/init_db.py "$POD":/tmp/init_db.py -n todolist
kubectl exec "$POD" -n todolist -- python3 /tmp/init_db.py

# Phase 2 : observabilité
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm install prometheus prometheus-community/kube-prometheus-stack --version 96.11.1 --namespace monitoring --create-namespace
kubectl apply -f manifests/monitoring/servicemonitor.yaml -f manifests/monitoring/prometheusrule.yaml
# puis importer manifests/monitoring/grafana-dashboard.json dans Grafana

kubectl port-forward svc/frontend 8080:80 -n todolist   # http://localhost:8080
```

## Phase 1 — Choix techniques

### Base de données : PostgreSQL
PostgreSQL plutôt que CockroachDB : une seule instance suffit ici, l'application parle nativement PostgreSQL (`psycopg2`), et la distribution de CockroachDB n'apporte rien sur un cluster à un seul nœud. Son installation est aussi plus simple à maîtriser.

- Image `postgres:18-alpine`. Depuis la version 18, le volume se monte sur `/var/lib/postgresql` (les données sont dans `18/docker`), et non plus sur `/var/lib/postgresql/data`.
- Stratégie `Recreate` : l'ancien pod s'arrête avant le démarrage du nouveau, pour que deux instances n'écrivent jamais sur le même volume.
- Probes avec `pg_isready` en TCP (`-h 127.0.0.1`), pour ne pas déclarer prêt le serveur temporaire lancé pendant la première initialisation.

### Namespaces
`todolist` pour l'application et `db` pour la base. Le backend joint la base par son FQDN, `postgres.db.svc.cluster.local`.

### Configuration et secrets
- Les valeurs non sensibles sont dans des ConfigMaps.
- Les Secrets sont créés par `manifests/create-secrets.sh` à partir d'un fichier `.env` ignoré par git, avec un mot de passe généré aléatoirement. Aucun mot de passe n'est donc versionné (le base64 d'un Secret en YAML n'est pas un chiffrement).
- Deux Secrets portent les mêmes identifiants (`backend-secret` et `postgres-secret`), car un pod ne peut pas référencer un Secret d'un autre namespace.
- `VITE_API_BASE_URL` figure dans la ConfigMap comme demandé, mais n'a pas d'effet à l'exécution : Vite l'intègre au moment du build de l'image.

### RBAC
ServiceAccount `todolist-sa`, lié à un Role qui n'autorise que `create` sur les pods de `todolist` (moindre privilège). Le frontend utilise ce ServiceAccount sans monter son jeton (`automountServiceAccountToken: false`), puisqu'il n'appelle pas l'API Kubernetes.

### Probes du backend
- `livenessProbe` sur `/health` : redémarre le conteneur s'il ne répond plus.
- `readinessProbe` sur `/ready` : retire le pod du Service tant que la base est injoignable, sans le redémarrer.

Pendant un test de coupure de la base, le backend a tout de même été redémarré par la liveness probe : `/health` ne répondait plus. Explication probable : la connexion à la base est synchrone et sans délai maximal, et une tentative bloquée fige le serveur. L'ajout de `PGCONNECT_TIMEOUT=2` dans la ConfigMap (inférieur au délai de 3 s des probes) a corrigé le comportement, sans modifier le code : aucun redémarrage lors d'une coupure de 150 s.

Conséquence : sans base de données, `/ready` renvoie 503 sur le pod, mais un appel passant par le frontend reçoit 502, car le Service n'a plus aucun pod prêt.

### Ressources

| Conteneur | Requests (CPU / mémoire) | Limits (CPU / mémoire) |
|---|---|---|
| backend | 100m / 128Mi | 500m / 512Mi |
| frontend | 50m / 64Mi | 200m / 256Mi |
| postgres | 100m / 256Mi | 500m / 512Mi |

Les valeurs du backend et du frontend sont celles de l'énoncé.

### Images
Chargées avec `minikube image load`, sans registry. `imagePullPolicy: IfNotPresent` est nécessaire : avec le tag `latest`, Kubernetes tenterait sinon de télécharger l'image.

## Phase 2 — Observabilité

### Installation
`kube-prometheus-stack` (chart 96.11.1) dans le namespace `monitoring` : Prometheus, Grafana, Alertmanager, Prometheus Operator, kube-state-metrics et node-exporter.

### CRD du Prometheus Operator utilisées
- **ServiceMonitor** : décrit quel Service scraper. Il sélectionne le Service `backend` (label `app: backend`), port `http`, chemin `/metrics`, toutes les 15 s, et ajoute les labels `pod_name` et `namespace` par relabeling.
- **PrometheusRule** : décrit les règles d'alerte.

Les deux portent le label `release: prometheus`, exigé par les sélecteurs de Prometheus (`serviceMonitorSelector` et `ruleSelector`).

### Alertes
Les cinq règles de l'énoncé, avec une correction sur `BackendNotReady`. L'expression d'origine, `up == 1 and rate(...503...) > 0`, ne renvoie jamais de résultat : `and` exige des labels identiques des deux côtés, or la seconde mesure porte en plus `method`, `route` et `status`. Elle est remplacée par `and on (pod)`. Vérification pendant une coupure de la base : 0 résultat avec l'expression d'origine, 1 avec la correction.

Deux limites observées dans le manifest fourni, laissées en l'état :
- `HighErrorRate` multiplie le ratio par 100 puis applique `humanizePercentage`, qui multiplie à nouveau : le pourcentage affiché dans la description serait 100 fois trop grand.
- `BackendDown` se déclenche aussi quand le Deployment est mis à 0 réplica, grâce à `absent()`.

### Dashboard Grafana
Importé depuis `resources/dashboard.json`, puis exporté dans `manifests/monitoring/grafana-dashboard.json`. Le trafic de test comprend des appels à `/api/error` pour alimenter le panneau des erreurs 500.

## Phase 3 — Vault (identifiants dynamiques)

Vault (chart 0.35.0) est installé dans le namespace `vault` en mode dev, comme demandé. L'injecteur d'agents, inutilisé ici, est désactivé.

```bash
helm repo add hashicorp https://helm.releases.hashicorp.com
helm install vault hashicorp/vault --version 0.35.0 -n vault --create-namespace --set server.dev.enabled=true --set injector.enabled=false
./manifests/vault/configure-vault.sh
```

- **Database Secrets Engine** : connexion `tpkubernetes` vers `postgres.db.svc.cluster.local`, avec `sslmode=disable` (le PostgreSQL du cluster n'a pas de TLS). Pas de rotation du compte utilisé par Vault, car le backend s'en sert aussi.
- **Rôle `ro`** : TTL 1 h, maximum 24 h, lecture seule.
- **Test** avec un pod `alpine/psql` : `SELECT` réussit, `INSERT` et `DELETE` échouent avec `permission denied`.

### Correction des instructions de révocation
Avec les seules instructions de l'énoncé, `DROP ROLE` échoue (`role cannot be dropped because some objects depend on it`) : les privilèges par défaut accordés à la création référencent encore le rôle. L'instruction `ALTER DEFAULT PRIVILEGES ... REVOKE` a été ajoutée en tête de la révocation. Après révocation, aucun rôle temporaire ne reste dans PostgreSQL.

### Limites
- Le mode dev garde tout en mémoire : après un redémarrage du pod Vault, la configuration est à rejouer avec le script. Le token `root` et l'absence de TLS ne conviennent pas à la production.
- Le backend utilise toujours le compte statique : le rôle `ro` ne permettrait pas d'écrire.

## Phase 4 — Ingress et HTTPS

```bash
helm repo add jetstack https://charts.jetstack.io
helm install cert-manager jetstack/cert-manager --version v1.22.0 -n cert-manager --create-namespace --set crds.enabled=true
minikube -p examen addons enable ingress
kubectl apply -f manifests/cert-manager/ -f manifests/ingress/
kubectl patch svc ingress-nginx-controller -n ingress-nginx -p '{"spec":{"type":"LoadBalancer"}}'
sudo -E minikube tunnel -p examen        # terminal séparé, puis https://app.localhost
```

### CRD de cert-manager
- **Issuer** (`selfsigned-issuer`) : la source des certificats, limitée au namespace. Un `ClusterIssuer` vaudrait pour tout le cluster.
- **Certificate** (`app-localhost-tls`) : le certificat voulu (domaine, durée 90 jours, renouvellement 15 jours avant la fin). cert-manager produit le Secret TLS du même nom.
- **CertificateRequest** : demande interne créée automatiquement par cert-manager.
- **Order** et **Challenge** : utilisées uniquement avec un émetteur ACME (Let's Encrypt), donc pas ici.

### Ingress
Contrôleur `ingress-nginx` fourni par l'addon Minikube, `ingressClassName: nginx`, TLS avec `app-localhost-tls`, routage `/api` vers le backend (8000) et `/` vers le frontend (80). `/health`, `/ready` et `/version` passent par le frontend, dont Nginx les relaie au backend.

Le certificat étant auto-signé, le navigateur affiche un avertissement. En production : un `ClusterIssuer` ACME.

## Phase 5 — Collecte des logs

```bash
helm repo add opensearch https://opensearch-project.github.io/helm-charts
helm repo add fluent https://fluent.github.io/helm-charts
helm install opensearch opensearch/opensearch --version 3.11.0 -n logging --create-namespace -f resources/values-opensearch.yaml
helm install opensearch-dashboards opensearch/opensearch-dashboards --version 3.10.0 -n logging -f resources/values-opensearch-dashboards.yaml
kubectl apply -f manifests/logging/custom-parsers.yaml
helm install fluent-bit fluent/fluent-bit --version 0.59.1 -n logging -f manifests/logging/values-fluentbit.yaml
kubectl port-forward -n logging svc/opensearch-dashboards 5601:5601
# puis créer l'index pattern todolist* avec le champ de temps @timestamp
```

- **Fluent Bit** (DaemonSet, un pod par nœud) lit les fichiers de logs des conteneurs, ne garde que le namespace `todolist`, sépare backend et frontend, les analyse avec un parser propre à chacun et les envoie à OpenSearch.
- **OpenSearch** (un nœud) les indexe par jour : `todolist-AAAA.MM.JJ`. L'index reste `yellow`, car sa réplique ne peut pas être placée sur un second nœud.
- **OpenSearch Dashboards** permet la recherche et le filtrage par namespace et par pod.

La sécurité d'OpenSearch est désactivée par les fichiers de valeurs fournis : acceptable pour un TP, pas en production.

### Adaptations par rapport au fichier Fluent Bit fourni (`manifests/logging/values-fluentbit.yaml`)
- Ajout de `multiline.parser cri` : le cluster utilise containerd, dont le format de log diffère de celui de Docker.
- Date rendue facultative dans le parser `uvicorn_access` : les logs d'accès d'Uvicorn n'en contiennent pas, l'expression d'origine ne pouvait pas correspondre.
- Chemin absolu pour `parsers.conf`.
- ConfigMap des parsers déclarée dans un manifest séparé (`custom-parsers.yaml`), à la place de `extraConfigMaps`.

## Limites liées à Minikube
- Un seul nœud : pas de haute disponibilité.
- Le stockage (`hostPath`) est local au nœud et disparaît avec le cluster.
- Les images doivent être chargées à la main dans le cluster.
- Prometheus signale des cibles injoignables (etcd, scheduler, controller-manager) : ces composants n'exposent par défaut leurs métriques que sur l'adresse locale du nœud.

## Validation

| Point | Preuve |
|---|---|
| `/ready` renvoie 503 sans base de données | `captures/phase1-ready-503.png` |
| Création d'un pod de test (RBAC) | `captures/phase1-pod-de-test.png` |
| Persistance des données | les éléments sont toujours présents après suppression du pod PostgreSQL |
| ServiceMonitor découvert par Prometheus | `captures/phase2-servicemonitor.png` |
| Métriques du backend dans Prometheus | `captures/phase2-metriques.png` |
| Alertes déclenchées | `captures/phase2-alerte-backenddown.png`, `captures/phase2-alerte-backendnotready.png` |
| Dashboard Grafana | `captures/phase2-grafana-dashboard.png` |
| Vault : secrets engine, rôle, identifiants générés | `captures/phase3-vault-*.png` |
| Connexion avec identifiants dynamiques, écritures refusées | `captures/phase3-vault-credentials-psql.txt` |
| HTTPS, certificat, Ingress et routage | `captures/phase4-https.txt`, `captures/phase4-application-https.png` |
| Logs du backend et du frontend, filtrage par pod | `captures/phase5-logs-*.png` |
| Index pattern `todolist*` | `captures/phase5-index-pattern.png` |
