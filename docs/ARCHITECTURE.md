# MedLink infrastructure diagrams

## 1. Module map

```mermaid
flowchart TB
    Root["Root configuration<br/>main.tf • variables.tf • outputs.tf"]
    Root --> VPC["module.vpc"]
    Root --> IAM["module.iam"]
    Root --> S3["module.s3"]
    Root --> EKS["module.eks<br/>count = cluster_enabled ? 1 : 0"]
    Root --> VAULT["module.vault<br/>instance only when cluster_enabled"]
    Root --> SS["Sealed Secrets key<br/>tls_private_key + self-signed cert"]
    Root --> BUD["aws_budgets_budget<br/>(if budget_email set)"]

    VPC -->|subnets, SG| EKS
    IAM -->|cluster + node roles| EKS
    VPC -->|subnet, AZ, CIDR| VAULT
    S3 -->|bucket| VAULT
```

## 2. Network and runtime

```mermaid
flowchart LR
    Dev["You / browser"] -->|"30080 / 30443<br/>(allowed_cidrs)"| Nodes
    Dev -->|"kubectl (allowed_cidrs)"| CP

    subgraph AWS["AWS region (default eu-west-1)"]
      CP["EKS control plane<br/>1.36, standard support"]
      subgraph VPC["VPC 10.0.0.0/16"]
        subgraph PUB["Public subnets (2 AZs) — no NAT gateway"]
          Nodes["Spot node group<br/>2 × 8 GiB, AL2023<br/>Traefik, Argo CD, MedLink services"]
          Vault["Vault EC2 t3.micro<br/>HTTPS 10.0.0.10:8200<br/>Raft + TLS on EBS"]
        end
        PRIV["Private subnets<br/>(control-plane ENIs)"]
      end
      KMS["KMS key<br/>auto-unseal"]
      SSM["SSM Parameter Store<br/>/medlink/vault/*"]
      S3B["S3 bucket<br/>daily Raft snapshots"]
    end

    CP --- PRIV
    Nodes -->|"TLS + Kubernetes auth<br/>audience: vault"| Vault
    Vault --> KMS
    Vault -->|"read dedicated snapshot token"| SSM
    Vault -->|snapshots| S3B
    Nodes -->|"images"| Hub["Docker Hub"]
```

## 3. Pause / resume

```mermaid
sequenceDiagram
    participant U as You
    participant TF as Terraform
    participant K as EKS
    participant V as Vault EC2
    U->>TF: cluster-up.sh (cluster_enabled=true)
    TF->>K: create cluster + Spot nodes
    TF->>V: create instance, attach existing data volume
    V->>V: mount data, start Vault, KMS auto-unseal
    U->>K: install Sealed Secrets key, Argo CD, root app
    K->>V: exact ServiceAccounts authenticate through Kubernetes auth
    Note over U,V: work...
    U->>K: cluster-down.sh: delete apps + PVCs
    U->>TF: cluster_enabled=false
    TF->>K: destroy cluster and nodes
    TF->>V: destroy instance (data volume, KMS key, SSM kept)
```

## 4. What changed from ticketing-infra

| ticketing-infra | medlink-infra | Why |
|---|---|---|
| EKS 1.31 | 1.36 + `upgrade_policy STANDARD` | 1.31 is in extended support ($0.60/h) |
| AL2 AMI + bootstrap.sh user data | AL2023 managed AMI, no user data | no AL2 EKS AMIs since 1.33 |
| `--max-pods=110` without prefix delegation | EKS default max pods | pods above the ENI limit would get no IP |
| 4 × t3.small On-Demand | 2 × 8 GiB Spot | the MedLink stack needs ~8 GiB of requests; Spot is cheaper |
| NAT gateway (unused) | optional, off | ~$35/month for nothing |
| Unused `eks_nodes` SG, NodePorts 30000–32767 open to all | rules on the cluster SG, only 30080/30443, `allowed_cidrs` | least exposure |
| S3 artifacts bucket | S3 Vault snapshot bucket with lifecycle | has a use, near-zero cost |
| — | Vault EC2 module, pause switch, budget alerts, stable Sealed Secrets key | requested + budget |

## 5. Production Vault security boundary

```mermaid
flowchart LR
    Pods["MedLink pods<br/>exact ServiceAccounts<br/>audience: vault"] -->|"HTTPS :8200"| Vault
    Vault -->|"TokenReview"| API["EKS API"]
    Reviewer["medlink/vault-auth<br/>vault-auth-delegator"] --> API
    Vault -->|"KMS auto-unseal"| KMS["existing KMS key"]
    Vault -->|"Raft + TLS key/CA<br/>/opt/vault/data"| EBS["existing persistent EBS"]
    Timer["systemd snapshot timer<br/>dedicated Vault token"] -->|"read sys/storage/raft/snapshot"| Vault
    Timer --> S3["existing snapshot bucket"]
```

Kubernetes auth is reconciled after infrastructure provisioning. This avoids a
Terraform dependency cycle between EKS, Vault, and Kubernetes resources and keeps
Vault credentials and reviewer tokens out of Terraform state.

The local Ubuntu workstation reads the existing Kubernetes reviewer resources and
produces a passphrase-encrypted handoff. The Vault CLI consumes that handoff only on
EC2 through an SSM Session Manager administration session; Vault remains private.
