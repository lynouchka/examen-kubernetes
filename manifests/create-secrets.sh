#!/bin/bash
# Crée les Secrets Kubernetes sans écrire de mot de passe dans un fichier versionné.
# Les valeurs sont lues dans .env (ignoré par git), généré au premier lancement.
# Attention : PostgreSQL n'applique le mot de passe qu'à la première initialisation
# du volume. Ne pas supprimer .env tant que le volume existe.
set -euo pipefail

ENV_FILE="$(dirname "$0")/../.env"

if [ ! -f "$ENV_FILE" ]; then
  (
    umask 077
    printf 'DB_USER=todolist\nDB_PASSWORD=%s\nDB_NAME=tpkubernetes\n' "$(openssl rand -hex 16)" > "$ENV_FILE"
  )
  echo ".env généré avec un mot de passe aléatoire"
fi

source "$ENV_FILE"

# "create --dry-run | apply" permet de relancer le script sans erreur
kubectl create secret generic backend-secret --namespace todolist \
  --from-literal=DB_USER="$DB_USER" \
  --from-literal=DB_PASSWORD="$DB_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

# Noms de variables imposés par l'image officielle postgres
kubectl create secret generic postgres-secret --namespace db \
  --from-literal=POSTGRES_USER="$DB_USER" \
  --from-literal=POSTGRES_PASSWORD="$DB_PASSWORD" \
  --from-literal=POSTGRES_DB="$DB_NAME" \
  --dry-run=client -o yaml | kubectl apply -f -
