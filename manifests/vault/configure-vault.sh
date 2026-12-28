#!/bin/bash
# Configure le Database Secrets Engine de Vault pour PostgreSQL.
# Vault en mode dev garde tout en mémoire : relancer ce script après un redémarrage.
set -euo pipefail
source "$(dirname "$0")/../../.env"

# Exécute la CLI vault dans le pod (token root du mode dev)
v() { kubectl exec -i -n vault vault-0 -- env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=root vault "$@"; }

v secrets list | grep -q '^database/' || v secrets enable database

# Le mot de passe passe par l'entrée standard (password=-), pas par la ligne de commande.
# sslmode=disable : le PostgreSQL du cluster n'a pas de TLS.
# Aucune rotation du compte utilisé par Vault : le backend s'en sert aussi.
printf '%s' "$DB_PASSWORD" | v write database/config/tpkubernetes \
  plugin_name=postgresql-database-plugin \
  allowed_roles=ro \
  connection_url="postgresql://{{username}}:{{password}}@postgres.db.svc.cluster.local:5432/${DB_NAME}?sslmode=disable" \
  username="$DB_USER" \
  password=-

v write database/roles/ro \
  db_name=tpkubernetes \
  default_ttl=1h \
  max_ttl=24h \
  creation_statements="CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
    GRANT CONNECT ON DATABASE ${DB_NAME} TO \"{{name}}\";
    GRANT USAGE ON SCHEMA public TO \"{{name}}\";
    GRANT SELECT ON ALL TABLES IN SCHEMA public TO \"{{name}}\";
    ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO \"{{name}}\";" \
  revocation_statements="ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE SELECT ON TABLES FROM \"{{name}}\";
    REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM \"{{name}}\";
    REVOKE USAGE ON SCHEMA public FROM \"{{name}}\";
    REVOKE CONNECT ON DATABASE ${DB_NAME} FROM \"{{name}}\";
    DROP ROLE IF EXISTS \"{{name}}\";" \
  rollback_statements="DROP ROLE IF EXISTS \"{{name}}\";"
