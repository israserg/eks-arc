# Interview demo script

Goal: in about 10 minutes, show a GitOps CI/CD platform on EKS that builds one image for two CPU
architectures, publishes it to ECR, and runs it on x86 and Graviton nodes.

## 0. Before you leave home

- [ ] Credits and spend limit are fine (AWS Settings > Billing).
- [ ] `scripts/demo.sh start` printed four "200" lines and no WARNING.
- [ ] The demo is at 2 replicas (`kubectl -n demo get pods -o wide`: one amd64 node, one arm64 node).
- [ ] The last GitHub Actions run and the last Jenkins build are green.
- [ ] Laptop is charged. You have your Jenkins password (the Terraform variable) and the GitHub login.
- [ ] Karpenter nodes expire after 24 hours, so check the demo again an hour before the interview.

## 1. At the interview: connect (about 2 minutes, do this while chatting)

```bash
cd ~/work/eks-arc
source scripts/run.sh                 # login check; opens the browser if the session expired
scripts/demo.sh start                 # kubeconfig, health summary, 4 port-forwards
scripts/demo.sh open                  # opens the 4 pages in your Windows browser
scripts/demo.sh creds                 # Argo CD password: run it in a private moment, not on a shared screen
```

The port-forwards the script starts (each runs in the background, with `&`):

```bash
kubectl -n argocd  port-forward svc/argocd-server 8080:443 &
kubectl -n jenkins port-forward svc/jenkins       8081:8080 &
kubectl -n demo    port-forward pod/<amd64-pod>   8082:80 &
kubectl -n demo    port-forward pod/<arm64-pod>   8083:80 &
```

| Page | URL | Login |
|---|---|---|
| Argo CD | https://localhost:8080 | `admin` and `scripts/demo.sh creds` (accept the certificate warning) |
| Jenkins | http://localhost:8081 | `admin` and your Jenkins password |
| Demo, x86 pod | http://localhost:8082 | none |
| Demo, Graviton pod | http://localhost:8083 | none |

Stop them afterwards with `scripts/demo.sh stop`.

## 2. The story (about 10 minutes)

### 2.1 The platform (1 minute, diagram or terminal)

```bash
kubectl get nodes -L kubernetes.io/arch,karpenter.sh/nodepool
```

Say: one EKS cluster, built with Terraform. One small fixed node for the system pods. Everything
else is created on demand by Karpenter in dedicated pools: GitHub runners, Jenkins agents, and the
demo apps. Pools are tainted, so only the pods meant for them land there, and empty nodes disappear
about a minute after their last pod. There is no always-on build farm.

### 2.2 The app and the page (1 minute)

Open the two demo pages (8082 and 8083). Each shows the CPU architecture, pod and node that served it.

Say: the same image tag runs on an x86 node and on an Arm Graviton node. It is a single image
index, so each node pulls the variant that matches its CPU.

### 2.3 CI on GitHub Actions with self-hosted runners (2 minutes)

Show the workflow file `eks-demo-app/.github/workflows/build-push.yml` and the last run in GitHub.

```bash
kubectl -n arc-runners get pods
```

Say: Actions Runner Controller runs the jobs as pods on my cluster. A runner pod exists only while
a job runs. The job builds the image once per architecture, tests it, pushes
`<tag>-amd64` and `<tag>-arm64`, then creates an index under `<tag>`. Credentials: no access keys.
EKS Pod Identity gives the runner pod a role that can push to one ECR repository.

### 2.4 The same build in Jenkins (3 minutes)

Open Jenkins, then the job `eks-demo-app`, then the last build. Pipeline Graph View shows the stages
(if the plugin is not installed, use Pipeline Steps).

```bash
kubectl -n jenkins-agents get pods     # empty when idle
```

Optional, if you have time (the build takes a few minutes): click Build Now and run, in a second
terminal, `kubectl get nodes -L kubernetes.io/arch,karpenter.sh/nodepool -w` to watch an x86 node and
a Graviton node appear.

Say: the controller runs inside the cluster with zero executors, and every build gets its own agent
pods through the Kubernetes plugin. The Jenkinsfile builds each architecture natively on a node of
that architecture, with Kaniko (no privileged Docker, because the namespace enforces the Pod
Security `baseline` level), then creates the index with manifest-tool and smoke-tests the pushed
image on both architectures.

### 2.5 Delivery with Argo CD (2 minutes)

Open Argo CD, then the `demo` application.

Say: Git is the source of truth. `eks-gitops` holds one Application per app, and a root app
discovers them. To deploy a new version I change the image tag in Git. Argo CD syncs it, and
self-heal reverts manual changes. The demo asks for two replicas with a topology spread on the
architecture label, so Karpenter creates one node of each kind.

Optional live demo: change `replicaCount` to 0 or 3, or the image tag, in `root/demo.yaml`, push,
and watch Argo CD and `kubectl -n demo get pods -o wide`.

### 2.6 Close (1 minute)

```bash
kubectl get nodes
aws ecr describe-images --repository-name eks-arc-demo --region eu-north-1 \
  --query 'sort_by(imageDetails,&imagePushedAt)[-5:].[imageTags[0],imageManifestMediaType]' --output table
```

Say: all infrastructure is Terraform, and the cluster can be recreated from scratch. The ECR
repository lives in a separate stack, so images survive a rebuild.

## 3. Likely questions, short answers

- **Why Karpenter and not node groups?** It launches the instance type that fits the pending pod,
  per architecture, and removes empty nodes. Node groups are fixed per AMI type, so you would need
  one group per architecture.
- **Why Kaniko?** No Docker daemon and no privileged container, which fits Pod Security `baseline`.
  The upstream project is archived, so for real use I would look at BuildKit rootless or a
  maintained fork.
- **Why an image index?** One tag works on both architectures. The per-architecture tags stay for
  debugging.
- **Why build natively, not with emulation?** Native builds are faster and avoid emulation bugs.
  This Dockerfile has no RUN step, so emulation would also work here.
- **Why two CI systems?** Training: it compares ARC (runners as pods, workflow YAML in the repo) with
  Jenkins (controller you run yourself, plugins, Jenkinsfile).
- **What would change for production?** Multi-AZ NAT, private endpoint access, HA Argo CD and
  Jenkins, SSO instead of local admin passwords, a GitHub App instead of a personal access token,
  Ingress with TLS instead of port-forwards, and image signing and scanning gates.
- **Cost?** The control plane, NAT gateway and the system node bill by the hour. Everything else
  scales to zero.

## 4. If something breaks

| Symptom | Fix |
|---|---|
| `Unauthorized` or `ExpiredToken` | `aws login --profile default`, then `source scripts/run.sh` |
| A page does not load | `scripts/demo.sh status`, then `scripts/demo.sh start` |
| Port already in use | `scripts/demo.sh stop`, then close other `kubectl port-forward` windows |
| One demo pod missing or Pending | `kubectl -n demo describe pod <name>`. Nodes may be starting, which takes about 2 minutes. |
| Demo nodes were replaced (24-hour expiry) | Wait 2 to 3 minutes, then `scripts/demo.sh start` again (the pod names changed) |
| Jenkins build stuck | `kubectl -n jenkins-agents get pods` and `kubectl get nodes -w`. A new node takes about 2 minutes. |
| Argo CD shows OutOfSync | Click Refresh, or `kubectl -n argocd annotate application root argocd.argoproj.io/refresh=hard --overwrite` |
| Everything is gone | Say so, then show Git and Terraform. The cluster is rebuilt with `terraform apply` in two phases: `-target=module.vpc -target=module.eks` first, then a full apply. |
