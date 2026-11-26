#!/usr/bin/env bash
# Pause the MedLink AWS environment to stop paying for EKS, nodes and Vault EC2.
#
# 1. Deletes the Argo CD apps (with their resources) and the PersistentVolumeClaims,
#    so their EBS volumes and any load balancer are removed by Kubernetes.
#    Otherwise they would be orphaned and keep billing after the cluster is gone.
# 2. terraform apply with cluster_enabled=false.
#
# Kept: VPC, Vault data volume + KMS key (same Vault on resume), S3 snapshots,
# Sealed Secrets key (SealedSecrets in Git stay valid).
# Lost: PostgreSQL / Kafka / MinIO data (re-created empty on resume).
#
#   ./scripts/cluster-down.sh            # pause
#   ./scripts/cluster-down.sh --destroy  # then remove everything (terraform destroy)
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

cluster="$(terraform output -raw cluster_name 2>/dev/null || true)"
if [[ -n "$cluster" ]]; then
  eval "$(terraform output -raw kubeconfig_command)"

  if kubectl get namespace argocd >/dev/null 2>&1; then
    echo "==> deleting Argo CD apps (root first, so it does not re-create them)"
    kubectl -n argocd delete application medlink-prod --ignore-not-found --wait=true
    kubectl -n argocd delete applicationsets --all --wait=true --timeout=5m || true
    kubectl -n argocd delete applications --all --wait=true --timeout=10m || true
  fi

  echo "==> deleting LoadBalancer services (if any)"
  kubectl get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' |
    while read -r ns name; do
      if [[ -n "$name" ]]; then kubectl -n "$ns" delete svc "$name" --wait=true; fi
    done

  echo "==> deleting PersistentVolumeClaims (removes their EBS volumes)"
  kubectl delete pvc --all -A --wait=true --timeout=5m || true
  for _ in $(seq 1 60); do
    [[ -z "$(kubectl get pv -o name 2>/dev/null)" ]] && break
    echo "    waiting for PersistentVolumes to be deleted..."
    sleep 5
  done
fi

echo "==> terraform apply -var cluster_enabled=false"
terraform apply -var cluster_enabled=false

if [[ "${1:-}" == "--destroy" ]]; then
  echo "==> terraform destroy (Vault data, KMS key, snapshots and Sealed Secrets key go too)"
  terraform destroy
fi
