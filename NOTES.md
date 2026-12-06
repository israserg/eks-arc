# eks-arc: cluster notes

Training project: a Terraform-managed EKS cluster running GitHub Actions runners (ARC), Argo CD, and Jenkins, with Karpenter node scaling. Not for production use.

- Repos: https://github.com/israserg/eks-arc (this), `eks-demo-app` (app, Dockerfile, chart, workflow, Jenkinsfile), `eks-gitops` (Argo CD applications)
- AWS: new AWS experience, FREE plan ($100 credits), default profile, selected Region **eu-north-1**
- Cluster: `arc-training`, Kubernetes 1.37
- Status (2026-11-30): everything applied and tested. GitHub Actions on ARC and Jenkins both build a multi-arch image and push it to ECR. Argo CD runs the demo with 2 pods, one on an amd64 node and one on an arm64 node.
- Demo walkthrough for an interview: `DEMO.md`. One-command setup of the port-forwards: `scripts/demo.sh`.
- The ECR repositories live in the separate `foundation/` stack, so images survive a cluster rebuild.

## How to run Terraform

Build from scratch in **two phases**. A single plan fails with "invalid provider configuration: no configuration has been provided", because the kubernetes, kubectl and helm providers read the cluster endpoint from `module.eks`, which does not exist yet.

```bash
cd ~/work/eks-arc/foundation && terraform apply   # once; ECR repositories (skip if they exist)
cd ~/work/eks-arc
source scripts/run.sh                     # sets AWS_PROFILE=tf, region, logs in if needed, checks the identity
export TF_VAR_github_token='<your PAT>'   # never commit it
export TF_VAR_jenkins_admin_password='<12+ characters>'
# Phase 1: network and cluster. Target the WHOLE vpc module: "-target=module.eks" alone skips the
# NAT gateway and routes, and the node group then fails with "Instances failed to join".
terraform apply -target=module.vpc -target=module.eks
# Phase 2: everything else
terraform plan -no-color -out=tfplan 2>&1 | tee plan.log
terraform apply -no-color tfplan 2>&1 | tee apply.log
```

- Phase 1 takes about 10 to 15 minutes, phase 2 about 10 to 15 more. Run `aws_keepalive &` (defined by `scripts/run.sh`) to get a warning if the login session expires.
- After a rebuild, Argo CD installs everything from `eks-gitops/root/` by itself, including Jenkins. The Jenkins job and UI settings (plugins, theme) live on the Jenkins volume and are lost: recreate the job (Pipeline script from SCM, repo `eks-demo-app`, branch `main`, script path `Jenkinsfile`).
- `aws login` gives 15-minute STS credentials. Terraform reads them through the `[profile tf]` entry in `~/.aws/config`, which uses `credential_process` to call `aws configure export-credentials`. Always use `AWS_PROFILE=tf` and unset exported `AWS_*` variables (`scripts/run.sh` does both).
- If you see `ExpiredToken` or "refreshed credentials are still expired", run `aws login --profile default` again.
- State: S3 bucket `tfstate-eks-34b96d0a`, key `eks-arc/terraform.tfstate`, native locking (`use_lockfile`). State is written during apply, not only at the end.
- If an apply dies with a state upload error, Terraform leaves `errored.tfstate`. Recover it with `terraform state push errored.tfstate`.
- `terraform destroy` when you are done. The NAT gateway, the EKS control plane, and the nodes cost credits while they exist.

## Layout

```
Internet
  |
GitHub  <--long poll--  ARC listener pods (arc-systems)
                                 |
VPC 2 AZs, public + private subnets, one NAT gateway
  |
EKS control plane (managed)
  |
  +-- System node (managed node group "training", 1 x m7i-flex.large, fixed)
  |     CoreDNS, kube-proxy, vpc-cni, pod-identity-agent, EBS CSI,
  |     Karpenter controller, ARC controller and listeners, Argo CD, Jenkins controller
  |
  +-- Karpenter NodePool "runners" (small tier)     tainted dedicated=runners
  |     t3.small / c7i-flex.large / m7i-flex.large, 20 GiB disk (default)
  |     runs pods of scale set "arc-runners"
  |
  +-- Karpenter NodePool "medium" (medium tier)     tainted dedicated=runners
  |     c7i-flex.large / m7i-flex.large, 50 GiB gp3 disk
  |     runs pods of scale set "arc-medium"
  |
  +-- Karpenter NodePool "jenkins"                  tainted dedicated=jenkins
  |     amd64 + arm64, Jenkins agent pods (namespace jenkins-agents)
  |
  +-- Karpenter NodePool "apps"                     tainted dedicated=apps
        amd64 + arm64, the 2 demo pods (namespace demo)
```

## Terraform files

| File | What it builds |
|---|---|
| `versions.tf` | Terraform and provider versions, S3 backend |
| `providers.tf` | aws, kubernetes, kubectl (alekc), helm providers (EKS token via `aws eks get-token`) |
| `variables.tf` | Region, cluster name, instance types, runner limits, GitHub URL and token |
| `vpc.tf` | VPC, subnets, single NAT. Private subnets carry the `karpenter.sh/discovery` tag |
| `eks.tf` | EKS cluster, add-ons, the fixed system node group |
| `karpenter.tf` | Karpenter IAM and queue, Helm release, EC2NodeClass `default`, NodePool `runners` |
| `arc.tf` | ARC controller, `arc-runners` namespace, GitHub secret, scale set `arc-runners`, LimitRange |
| `arc-medium.tf` | EC2NodeClass `medium`, NodePool `medium`, scale set `arc-medium` with explicit pod sizing |
| `arc-app.tf` | Scale set `arc-app` for the `eks-demo-app` repo (a scale set serves one repo only) |
| `arc-databricks.tf` | Scale set `arc-databricks` for the `databriks-training` repo: no Docker, no AWS permissions |
| `arc-azure.tf` | Scale set `arc-azure` for the `azure-training` repo: Docker-in-Docker, no AWS permissions (Azure access via GitHub OIDC → Entra ID) |
| `argocd.tf` | Argo CD Helm release and the `root` Application (syncs `root/` of `eks-gitops`) |
| `ecr.tf` | Looks up the ECR repos of the foundation stack; IAM role for runner pods (push and read layers), service account `arc-runner`, Pod Identity association |
| `jenkins.tf` | Prerequisites for Jenkins (the chart itself comes from Argo CD, see `eks-gitops/root/jenkins.yaml`): EBS CSI driver + `gp3` StorageClass, namespaces `jenkins` and `jenkins-agents` (quota), admin secret, Karpenter pool `jenkins` (amd64 + arm64, tainted `dedicated=jenkins`), IAM role + Pod Identity for agent pods (ECR push) |
| `apps.tf` | Karpenter pool `apps` (amd64 + arm64, tainted `dedicated=apps`) for the multi-arch demo pods |
| `outputs.tf` | Cluster name, endpoint, ECR URL, kubeconfig command |

## Runner tiers

Choose a tier with the `runs-on` label. The label is the Helm release name.

| Label | Pod requests | Node types | Max pods | Disk |
|---|---|---|---|---|
| `arc-runners` | about 0.5 vCPU / 1 GiB (chart default dind, LimitRange 250m/512Mi per container) | t3.small, c7i-flex.large, m7i-flex.large | `runner_max` = 2 | 20 GiB |
| `arc-medium` | about 1.5 vCPU / 3 GiB (dind 1 vCPU / 2 GiB, runner 0.5 vCPU / 1 GiB) | c7i-flex.large, m7i-flex.large | `runner_medium_max` = 2 | 50 GiB |
| `arc-app` (repo `eks-demo-app`) | same as `arc-runners` | same `runners` NodePool | 1 | 20 GiB |
| `arc-databricks` (repo `databriks-training`) | about 0.25 vCPU / 512 MiB (single runner container, LimitRange default) | same `runners` NodePool | 1 | 20 GiB |
| `arc-azure` (repo `azure-training`) | same as `arc-runners` (dind) | same `runners` NodePool | 1 | 20 GiB |

- All scale sets use `minRunners = 0`. A runner pod exists only while a job is queued or running, and each runner takes one job (ephemeral).
- All except `arc-databricks` use Docker-in-Docker, so jobs can run `docker build`, `run`, and `push`. `arc-databricks` has no Docker and uses the chart's no-permission service account, so its jobs get no AWS access.
- `arc-runners` and `arc-medium` register to `eks-arc`. `arc-app`, `arc-databricks` and `arc-azure` each register to their own repo.
- Cold start for a job (new node plus image pulls) is typically about 1.5 to 3 minutes. It was not measured precisely.
- Empty runner nodes are removed about 1 minute after the last pod finishes (`consolidateAfter: 1m`, `WhenEmpty`). Nodes also expire after 24 hours.
- Each NodePool has a safety cap of 4 vCPU in total.

## Isolation: taint and node selector

- Runner nodes carry the taint `dedicated=runners:NoSchedule`. Only runner pods, which tolerate it, can land there.
- Without the taint, CoreDNS or the ARC listener could land on a runner node. `WhenEmpty` would then never remove that node.
- System pods stay on the system node. Runner pods are pinned to their own pool by `nodeSelector: karpenter.sh/nodepool=runners` or `=medium`.

## Multi-architecture demo (amd64 + arm64)

- Images are built once per architecture and published as an image index (see `eks-demo-app`: GitHub
  workflow and `Jenkinsfile`). Pools `jenkins` (builds and tests) and `apps` (demo pods) allow both
  architectures; Karpenter launches a Graviton `t4g.small` for arm64 and an Intel `t3.small` or
  `c7i-flex.large` for amd64.
- The demo Application (`eks-gitops/root/demo.yaml`) runs two pods, one per architecture, with a
  topology spread constraint on `kubernetes.io/arch`. It needs a multi-arch image tag (an index,
  for example `1.0.5-54803db`); older single-architecture tags fail on arm64.
- Verified on the running cluster: Karpenter honours the spread constraint. One `t3.small` (amd64)
  and one `t4g.small` (arm64) node were created in the `apps` pool, one pod on each.
- Do not use `kubectl scale` on the demo: Argo CD self-heal reverts it. Change `replicaCount` in Git.
- ECR lifecycle keeps the last 90 images (a build creates 3). Apply `foundation/` once to update it.
- Both runner and Jenkins agent roles need `ecr:GetDownloadUrlForLayer` (reading layers back) in
  addition to the push actions. A multi-arch build failed without it.

## Free plan constraints

- Only Free Tier eligible EC2 types work in eu-north-1: `t3.micro`, `t4g.micro`, `t3.small`, `t4g.small`, `c7i-flex.large` (2 vCPU / 4 GiB), `m7i-flex.large` (2 vCPU / 8 GiB). `t3.medium` is rejected.
- All Regional resources must stay in eu-north-1. No cross-Region resources, no Lambda@Edge.
- If operations suddenly fail with Access Denied, check for a spend limit in AWS Settings > Billing.

## ECR push from runners

- ECR repository: `eks-arc-demo` (immutable tags, scan on push, owned by the `foundation/` stack, `force_delete = false`).
- Runner pods use the service account `arc-runner` in `arc-runners`. EKS Pod Identity links it to the IAM role `arc-training-arc-runner`, which can push to that repo only.
- No access keys are stored anywhere. Pod Identity provides short-lived credentials.

## Workflows

- `.github/workflows/arc-smoke-test.yml`: runs on both labels (matrix) and prints OS, cgroup limits, tools, `df -h`, and filtered environment variables.
- `eks-demo-app/.github/workflows/build-push.yml`: on `arc-app`, builds the image for amd64 and arm64, tests the amd64 one, pushes `1.0.<run>-<sha>-amd64`, `-arm64` and the index `1.0.<run>-<sha>`, then pushes the Helm chart.
- `eks-demo-app/Jenkinsfile`: Jenkins build with Kaniko on a node per architecture, index with manifest-tool, smoke test on both. Tags look like `jenkins-<date>-<time>-b<build>-<sha>`. Image only, no chart.

## Useful commands

```bash
aws eks update-kubeconfig --name arc-training --region eu-north-1   # also in terraform output kubeconfig_command
k9s                                          # then :nodes, :nodeclaims, :pods
kubectl get nodeclaims                       # nodes Karpenter currently owns
kubectl get pods -A
kubectl delete nodeclaim <name>              # force-remove a stuck Karpenter node
```

## Known sharp edges

- Pasting multiline bash with `\` into the WSL terminal can break. Prefer single-line commands.
- `.terraform.lock.hcl` should be committed. It pins provider versions.
- `github_token` is a personal access token with `repo` scope, which is fine for training only. A GitHub App is the better choice for real use.
- The system node (`m7i-flex.large`, 8 GiB) carries Argo CD and the Jenkins controller (requests 1 GiB, limit 2 GiB). Watch `kubectl top nodes` before adding more system workloads.
- Karpenter nodes expire after 24 hours, so the demo pods restart on new nodes (and the pod names change: run `scripts/demo.sh start` again).
- A port-forward to a Service sticks to one pod. `scripts/demo.sh` forwards each demo pod to its own port (8082 amd64, 8083 arm64).
- Argo CD gets a new random admin password on every rebuild: `scripts/demo.sh creds`. Jenkins uses `TF_VAR_jenkins_admin_password`.
- Kaniko upstream is archived (last release v1.24.0); fine for training.
- Not verified: ECR lifecycle behaviour with images that an index still references (raise the count if an old index fails to pull).
