#!/usr/bin/env bash
# Run on the local Ubuntu workstation. Reads the existing Kubernetes reviewer
# resources and writes an encrypted handoff for the Vault EC2 administrator.
set -euo pipefail
umask 077

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <encrypted-output-file>" >&2
  exit 64
fi

OUTPUT=$1
: "${EXPECTED_KUBE_CONTEXT:?set EXPECTED_KUBE_CONTEXT to the reviewed production context name}"
NAMESPACE=medlink
REVIEWER_SA=vault-auth
REVIEWER_SECRET=vault-auth-token
CLUSTER_ROLE_BINDING=vault-auth-delegator

for command in kubectl jq base64 openssl mktemp; do
  command -v "$command" >/dev/null || { echo "missing command: $command" >&2; exit 69; }
done
[ ! -e "$OUTPUT" ] || { echo "refusing to overwrite $OUTPUT" >&2; exit 73; }
[ "$(kubectl config current-context)" = "$EXPECTED_KUBE_CONTEXT" ] || {
  echo "current kubectl context does not match EXPECTED_KUBE_CONTEXT" >&2
  exit 65
}

# Validate and reuse the deployed resources. This script never applies manifests.
kubectl get namespace "$NAMESPACE" >/dev/null
[ "$(kubectl -n "$NAMESPACE" get serviceaccount "$REVIEWER_SA" -o jsonpath='{.metadata.name}')" = "$REVIEWER_SA" ]
[ "$(kubectl -n "$NAMESPACE" get secret "$REVIEWER_SECRET" -o jsonpath='{.metadata.annotations.kubernetes\.io/service-account\.name}')" = "$REVIEWER_SA" ]
[ "$(kubectl get clusterrolebinding "$CLUSTER_ROLE_BINDING" -o jsonpath='{.roleRef.kind}/{.roleRef.name}')" = "ClusterRole/system:auth-delegator" ]

binding_match=$(kubectl get clusterrolebinding "$CLUSTER_ROLE_BINDING" -o json | jq -r \
  --arg namespace "$NAMESPACE" --arg name "$REVIEWER_SA" \
  '[.subjects[] | select(.kind == "ServiceAccount" and .namespace == $namespace and .name == $name)] | length')
[ "$binding_match" -eq 1 ] || {
  echo "$CLUSTER_ROLE_BINDING is not bound exactly once to $NAMESPACE/$REVIEWER_SA" >&2
  exit 65
}

for service_account in \
  auth-service directory-service medical-record-service notification-service \
  praticien-service scheduling-service workflow-service vault-bootstrap; do
  kubectl -n medlink get serviceaccount "$service_account" >/dev/null
done
for service_account in gateway-service keycloak; do
  kubectl -n platform get serviceaccount "$service_account" >/dev/null
done

token_reviewer_jwt=$(kubectl -n "$NAMESPACE" get secret "$REVIEWER_SECRET" -o jsonpath='{.data.token}' | base64 -d)
kubernetes_host=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubernetes_ca=$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d)
[ -n "$token_reviewer_jwt" ] && [ -n "$kubernetes_host" ] && [ -n "$kubernetes_ca" ] || {
  echo "reviewer token or Kubernetes connection data is missing" >&2
  exit 1
}

PLAINTEXT=$(mktemp)
SUCCESS=false
cleanup() {
  unset token_reviewer_jwt TOKEN_REVIEWER_JWT kubernetes_ca KUBERNETES_CA
  if [ -f "$PLAINTEXT" ]; then
    shred -u "$PLAINTEXT" 2>/dev/null || rm -f -- "$PLAINTEXT"
  fi
  if [ "$SUCCESS" != true ] && [ -f "$OUTPUT" ]; then
    rm -f -- "$OUTPUT"
  fi
}
trap cleanup EXIT HUP INT TERM

TOKEN_REVIEWER_JWT="$token_reviewer_jwt" KUBERNETES_HOST="$kubernetes_host" KUBERNETES_CA="$kubernetes_ca" \
  jq -n '{
    namespace: "medlink",
    reviewer_service_account: "vault-auth",
    reviewer_secret: "vault-auth-token",
    cluster_role_binding: "vault-auth-delegator",
    kubernetes_host: env.KUBERNETES_HOST,
    kubernetes_ca_cert: env.KUBERNETES_CA,
    token_reviewer_jwt: env.TOKEN_REVIEWER_JWT
  }' >"$PLAINTEXT"

# OpenSSL prompts for a strong one-time passphrase without echoing it. Transfer
# that passphrase to the EC2 administrator through a separate approved channel.
openssl enc -aes-256-cbc -salt -pbkdf2 -iter 200000 \
  -in "$PLAINTEXT" -out "$OUTPUT"
chmod 600 "$OUTPUT"
SUCCESS=true
echo "Encrypted Kubernetes auth bundle written to $OUTPUT; no credential was printed."
