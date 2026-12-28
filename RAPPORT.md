# Rapport — Examen Kubernetes

L'application (backend FastAPI, frontend React, Dockerfiles, script d'initialisation) est fournie avec l'énoncé. Ce rapport porte sur son déploiement.

## Architecture (état à la fin de la phase 1)

```
navigateur ── port-forward ──┐
                             ▼
  namespace todolist     Service frontend:80 ── pod Nginx
                                                   │  /api, /health, /ready
                             Service backend:8000 ◄┘
                                   │
                             pod FastAPI ──► API Kubernetes (création de pods)
                                   │
  namespace db           Service postgres:5432 ── pod PostgreSQL ── PVC 1 Gi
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

## Limites liées à Minikube
- Un seul nœud : pas de haute disponibilité.
- Le stockage (`hostPath`) est local au nœud et disparaît avec le cluster.
- Les images doivent être chargées à la main dans le cluster.

## Validation

| Point | Preuve |
|---|---|
| `/ready` renvoie 503 sans base de données | `captures/phase1-ready-503.png` |
| Création d'un pod de test (RBAC) | `captures/phase1-pod-de-test.png` |
| Persistance des données | les éléments sont toujours présents après suppression du pod PostgreSQL |
