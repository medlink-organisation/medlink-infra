# MedLink infrastructure (Terraform)

AWS infrastructure for the MedLink `prod` environment, with the same module
layout as `ticketing-infra` plus a Vault server:

- **EKS** cluster (Kubernetes 1.36, standard support) with a Spot node group
  (2 × 8 GiB nodes, Amazon Linux 2023). It runs every MedLink workload through
  Argo CD and the `medlink-gitops` repo.
- **Vault** on its own EC2 instance (t3.micro), with KMS auto-unseal and Raft data on
  a separate EBS volume. It initialises itself on first boot and backs up to S3 daily.
- **VPC** with public and private subnets in 2 AZs and **no NAT gateway**.
- **Pause switch** (`cluster_enabled = false`): shuts down everything that bills by the
  hour and keeps the data.

```
modules/
  vpc/     VPC, subnets, IGW, optional NAT, control-plane security group
  iam/     EKS cluster role, node role
  eks/     cluster, launch template, Spot node group, OIDC/IRSA, EBS CSI add-on, NodePort rules
  vault/   EC2 + data volume + KMS key + instance role + security group
  s3/      bucket for Vault snapshots (30-day retention)
scripts/
  cluster-up.sh     apply + kubeconfig + Sealed Secrets key + Argo CD + root app
  cluster-down.sh   clean Kubernetes-created AWS resources, then pause (or --destroy)
docs/ARCHITECTURE.md
```

## Cost

You pay for what is running, by the hour. The prices are approximate eu-west-1
figures; check the AWS Pricing Calculator.

| Item | Running | Paused |
|---|---|---|
| EKS control plane | $0.10/h | 0 |
| 2 Spot nodes (t3/m5 large, 8 GiB) | ~$0.06–0.08/h | 0 |
| Vault t3.micro | ~$0.011/h | 0 |
| 3 public IPv4 addresses (2 nodes + Vault) | $0.015/h | 0 |
| EBS (node disks, PVCs, Vault) | ~$0.01/h | ~$0.45/month (Vault data) |
| KMS key | ~$1/month | ~$1/month |
| **Total** | **~$0.20/h ≈ $150/month if never paused** | **~$1.5/month** |

**Run it only while you work.** For example, 4 h a day for 20 days is about 80 h, or about $17.
- Start: `./scripts/cluster-up.sh`. Terraform takes about 15–20 minutes.
- Stop: `./scripts/cluster-down.sh`.

Cost choices made here, compared with `ticketing-infra`:
- **No NAT gateway** saves about $35/month. Nodes and Vault use public subnets, and
  security groups restrict them.
- **Spot nodes** cost 60–70% less than On-Demand. Several instance types make Spot
  capacity easier to find. Set `node_capacity_type = "ON_DEMAND"` if interruptions annoy you.
- **No load balancer:** Traefik listens on NodePorts 30080/30443, saving about $18/month.
- **EKS 1.36 with `upgrade_policy = STANDARD`.** ticketing used 1.31, which is now in
  extended support at **$0.60/h**, six times the price.
- **Budget alerts.** Set `budget_email` to get emails at 50/80/100% of `budget_limit_usd`.

## First run

Prerequisites: Terraform ≥ 1.5, AWS CLI v2 (logged in), kubectl, kubeseal.

```sh
cp terraform.tfvars.example terraform.tfvars   # set allowed_cidrs to your IP, budget_email
GITOPS_DIR=../medlink-gitops GITOPS_REPO_TOKEN=<read-only PAT> ./scripts/cluster-up.sh
```

On first boot the Vault instance initialises itself and stores these in SSM
Parameter Store (SecureString) under `/medlink/vault/`:

| Parameter | Use |
|---|---|
| `root-token` | admin; revoke it once everything works |
| `recovery-keys` | recovery key (KMS does the unsealing) |
| `bootstrap-token` | 1-year token for the `vault-bootstrap` Job in the cluster |
| `snapshot-token` | used by the daily snapshot timer |

**One-time GitOps secrets.** Follow the medlink-gitops README, section "Prod cluster":
1. Copy `bootstrap-token` into `VAULT_BOOTSTRAP_TOKEN`.
2. Seal with `generated/sealed-secrets-cert.pem`.
3. Commit `secrets/prod/*.sealed.yaml`.

Terraform generates this certificate once, and `cluster-up.sh` installs the matching
key before the controller starts. That way the sealed secrets stay valid across every
pause and resume, and you never re-seal.

Check that `values/prod/vault-bootstrap.yaml` → `externalVault.ip` equals
`terraform output vault_private_ip` (default `10.0.0.10`).

## Daily use

```sh
./scripts/cluster-up.sh       # resume: same Vault content, same sealed secrets
./scripts/cluster-down.sh     # pause
./scripts/cluster-down.sh --destroy   # remove everything (Vault data and KMS key included)
```

**Kept across a pause:**
- VPC;
- Vault data, its KMS key and the tokens in SSM;
- snapshots in S3;
- the Sealed Secrets key;
- everything in Git.

**Lost on a pause:**
- PostgreSQL, Kafka and MinIO data, because their volumes are deleted to stop billing.
  Keycloak re-imports its realm on start.
- node public IPs. Update `/etc/hosts` if you use them.

Shell on the Vault instance, with no SSH key or open port:

```sh
aws ssm start-session --target "$(terraform output -raw vault_instance_id)"
sudo cat /var/log/vault-setup.log
```

## AWS Free Tier notes

- New accounts get Free Tier credits that cover EKS, EC2, EBS, KMS and S3.
  The control plane fee is not "always free", so it consumes credits.
- With about $100–200 of credits, running this 24/7 uses them up in roughly one
  month. Paused between sessions, they last the whole semester.
- `terraform destroy` leaves the KMS key in a 7-day "pending deletion" state, and
  the SSM parameters stay behind (standard parameters are free).

## Things to know

- Vault listens on plain HTTP inside the VPC: the security group only allows the
  VPC CIDR. Enable TLS before storing real patient data.
- `allowed_cidrs` defaults to `0.0.0.0/0`. Set it to your IP to lock down the EKS API
  and the NodePorts.
- Terraform state is local (git-ignored) and holds the Sealed Secrets private key.
  Keep it safe, or move it to an S3 backend.
