#!/usr/bin/env bash
# Run on the Vault EC2 instance through AWS SSM Session Manager. The encrypted
# bundle is prepared on the Ubuntu workstation by export-vault-kubernetes-auth-config.sh.
set -euo pipefail
umask 077

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <encrypted-kubernetes-auth-bundle>" >&2
  exit 64
fi

ENCRYPTED_BUNDLE=$1
VAULT_ADDR=${VAULT_ADDR:-https://127.0.0.1:8200}
VAULT_CACERT=${VAULT_CACERT:-/etc/vault.d/tls/ca.crt}
AUTH_PATH=kubernetes

case "$VAULT_ADDR" in
  https://*) ;;
  *) echo "VAULT_ADDR must use https://" >&2; exit 64 ;;
esac
[ -s "$VAULT_CACERT" ] || { echo "VAULT_CACERT is missing or empty" >&2; exit 66; }
[ "${VAULT_SKIP_VERIFY:-false}" != "true" ] || { echo "VAULT_SKIP_VERIFY is forbidden" >&2; exit 64; }
[ -s "$ENCRYPTED_BUNDLE" ] || { echo "encrypted bundle is missing or empty" >&2; exit 66; }

for command in vault jq openssl mktemp; do
  command -v "$command" >/dev/null || { echo "missing command: $command" >&2; exit 69; }
done

BUNDLE=$(mktemp)
cleanup() {
  if [ -f "$BUNDLE" ]; then
    shred -u "$BUNDLE" 2>/dev/null || rm -f -- "$BUNDLE"
  fi
}
trap cleanup EXIT HUP INT TERM

# OpenSSL prompts for the bundle passphrase without echoing it. The plaintext
# TokenReview JWT exists only in this mode-600 temporary file for this session.
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
  -in "$ENCRYPTED_BUNDLE" -out "$BUNDLE"
chmod 600 "$BUNDLE"

jq -e '
  .namespace == "medlink" and
  .reviewer_service_account == "vault-auth" and
  .reviewer_secret == "vault-auth-token" and
  .cluster_role_binding == "vault-auth-delegator" and
  (.kubernetes_host | startswith("https://")) and
  (.kubernetes_ca_cert | length > 0) and
  (.token_reviewer_jwt | length > 0)
' "$BUNDLE" >/dev/null || {
  echo "bundle does not describe the approved production reviewer resources" >&2
  exit 65
}

vault status >/dev/null
vault auth list -format=json | jq -e --arg path "$AUTH_PATH/" 'has($path)' >/dev/null || {
  echo "Kubernetes auth is not enabled at $AUTH_PATH/; refusing to change auth mounts" >&2
  exit 1
}

# Feed the reviewer token through stdin. It is never placed in command arguments,
# Terraform, shell tracing, or terminal output.
jq '{
  token_reviewer_jwt,
  kubernetes_host,
  kubernetes_ca_cert
}' "$BUNDLE" | vault write "auth/$AUTH_PATH/config" - >/dev/null

declare -A role_namespaces=(
  [auth-service]=medlink
  [directory-service]=medlink
  [medical-record-service]=medlink
  [notification-service]=medlink
  [praticien-service]=medlink
  [scheduling-service]=medlink
  [workflow-service]=medlink
  [gateway-service]=platform
  [keycloak-service]=platform
)

declare -A role_service_accounts=(
  [auth-service]=auth-service
  [directory-service]=directory-service
  [medical-record-service]=medical-record-service
  [notification-service]=notification-service
  [praticien-service]=praticien-service
  [scheduling-service]=scheduling-service
  [workflow-service]=workflow-service
  [gateway-service]=gateway-service
  [keycloak-service]=keycloak
)

services=(
  auth-service
  directory-service
  medical-record-service
  notification-service
  praticien-service
  scheduling-service
  workflow-service
  gateway-service
  keycloak-service
)

for service in "${services[@]}"; do
  vault policy write "$service" - <<EOF
path "secret/data/$service" {
  capabilities = ["read"]
}
EOF
  vault write "auth/$AUTH_PATH/role/$service" \
    bound_service_account_names="${role_service_accounts[$service]}" \
    bound_service_account_namespaces="${role_namespaces[$service]}" \
    audience=vault \
    token_policies="$service" \
    token_ttl=1h \
    token_max_ttl=4h >/dev/null
done

vault policy write vault-bootstrap - <<'EOF'
path "secret/data/platform/medlink-db-credentials" {
  capabilities = ["read"]
}
path "secret/data/platform/keycloak-service-credentials" {
  capabilities = ["read"]
}
path "secret/data/platform/minio-credentials" {
  capabilities = ["read"]
}
path "secret/data/platform/pgadmin-credentials" {
  capabilities = ["read"]
}
path "secret/data/platform/config-service-credentials" {
  capabilities = ["read"]
}
EOF

vault write "auth/$AUTH_PATH/role/vault-bootstrap" \
  bound_service_account_names=vault-bootstrap \
  bound_service_account_namespaces=medlink \
  audience=vault \
  token_policies=vault-bootstrap \
  token_ttl=10m \
  token_max_ttl=15m >/dev/null

echo "Vault Kubernetes configuration, policies, and exact role bindings were reconciled."
echo "No Kubernetes resources, secrets, AppRole mounts, or legacy policies were changed."
