#!/usr/bin/env bash
# Start (or resume) the MedLink AWS environment:
#   1. terraform apply with cluster_enabled=true (EKS + Vault instance)
#   2. kubeconfig
#   3. the stable Sealed Secrets key, BEFORE Argo CD installs the controller
#   4. Argo CD + the medlink-gitops root app (argocd/bootstrap-prod.yaml)
#
#   GITOPS_DIR=../medlink-gitops ./scripts/cluster-up.sh
#   GITOPS_REPO_TOKEN=<read-only PAT> ...   # if medlink-gitops is private
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
GITOPS_DIR="${GITOPS_DIR:-../medlink-gitops}"
GITOPS_REPO_URL="${GITOPS_REPO_URL:-https://github.com/medlink-organisation/medlink-gitops.git}"
ARGOCD_MANIFEST="${ARGOCD_MANIFEST:-https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml}"

for tool in terraform aws kubectl; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done
[[ -f "$GITOPS_DIR/argocd/bootstrap-prod.yaml" ]] || {
  echo "medlink-gitops not found at $GITOPS_DIR (set GITOPS_DIR)" >&2
  exit 1
}

echo "==> terraform apply (about 15 minutes for EKS)"
terraform init -input=false
terraform apply -var cluster_enabled=true

echo "==> kubeconfig"
eval "$(terraform output -raw kubeconfig_command)"
kubectl wait --for=condition=Ready nodes --all --timeout=10m

echo "==> Sealed Secrets key"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
terraform output -raw sealed_secrets_private_key >"$tmp/tls.key"
terraform output -raw sealed_secrets_cert >"$tmp/tls.crt"
kubectl create namespace sealed-secrets --dry-run=client -o yaml | kubectl apply -f -
kubectl -n sealed-secrets create secret tls medlink-sealed-secrets-key \
  --cert="$tmp/tls.crt" --key="$tmp/tls.key" --dry-run=client -o yaml |
  kubectl label --local -f - sealedsecrets.bitnami.com/sealed-secrets-key=active -o yaml |
  kubectl apply -f -

echo "==> Argo CD"
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd --server-side --force-conflicts -f "$ARGOCD_MANIFEST"
kubectl -n argocd rollout status deployment/argocd-repo-server --timeout=10m
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=10m

if [[ -n "${GITOPS_REPO_TOKEN:-}" ]]; then
  kubectl -n argocd create secret generic medlink-gitops-repo \
    --from-literal=type=git \
    --from-literal=url="$GITOPS_REPO_URL" \
    --from-literal=username=git \
    --from-literal=password="$GITOPS_REPO_TOKEN" \
    --dry-run=client -o yaml |
    kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml |
    kubectl apply -f -
fi

echo "==> root app"
kubectl apply -n argocd -f "$GITOPS_DIR/argocd/bootstrap-prod.yaml"

node_ip="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}')"
cat <<EOF

Done. Argo CD is syncing the platform (a few minutes).

  Argo CD UI:     kubectl -n argocd port-forward svc/argocd-server 8080:443   -> https://localhost:8080
  Admin password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
  Apps (Traefik): http://$node_ip:30080   (point the prod hostnames at this IP, see README)

Pause when you stop working:  ./scripts/cluster-down.sh
EOF
