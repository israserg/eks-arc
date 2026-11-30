# Prerequisites for Jenkins (the Jenkins chart itself is deployed by Argo CD from the eks-gitops repo,
# see eks-gitops/drafts/jenkins.yaml). Terraform builds what Argo CD cannot or should not:
#   1. EBS CSI driver + "gp3" StorageClass   (the Jenkins home volume)
#   2. Namespaces "jenkins" and "jenkins-agents", with quota on the agents one
#   3. The admin login secret                (so the password does not change on every Argo CD sync)
#   4. A Karpenter node pool "jenkins"       (own nodes for build agents)
#   5. An IAM role for agent pods            (push images to ECR through Pod Identity)
# Only created when jenkins_enabled = true.

variable "jenkins_enabled" {
  description = "Create the prerequisites for Jenkins. Set false to skip."
  type        = bool
  default     = true
}

variable "jenkins_admin_password" {
  description = "Password of the Jenkins admin user (min 12 characters). Set via TF_VAR_jenkins_admin_password, never commit it. Stored in the Terraform state and in a Kubernetes Secret: training only."
  type        = string
  default     = ""
  sensitive   = true
}

variable "jenkins_agent_instance_types" {
  description = "Instance types Karpenter may launch for Jenkins agents. Free Tier eligible. Must include at least one arm64 (Graviton) type, because the pipeline builds and tests an arm64 image on a native arm64 node. t4g.small is the only Free Tier arm64 type big enough for a build pod (t4g.micro has 1 GiB)."
  type        = list(string)
  default     = ["c7i-flex.large", "m7i-flex.large", "t4g.small"]
}

locals {
  jenkins = var.jenkins_enabled ? 1 : 0
}

# --- 1. Storage: EBS CSI driver and the gp3 StorageClass --------------------------------------

# The add-on's controller creates and attaches EBS volumes, so it needs an IAM role.
# Pod Identity (same mechanism as the runners in ecr.tf): no access keys anywhere.
# Trust policy shared by every role in this file that pods assume through Pod Identity.
data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ebs_csi" {
  count = local.jenkins

  name               = "${var.cluster_name}-ebs-csi"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  count = local.jenkins

  role       = aws_iam_role.ebs_csi[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_addon" "ebs_csi" {
  count = local.jenkins

  cluster_name = module.eks.cluster_name
  addon_name   = "aws-ebs-csi-driver"

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  pod_identity_association {
    role_arn        = aws_iam_role.ebs_csi[0].arn
    service_account = "ebs-csi-controller-sa"
  }

  # One controller replica instead of the default two: the single system node is already busy.
  # NOT verified against the add-on's schema (AWS session had expired when this was written).
  # If apply rejects it, delete this line; the add-on then runs two replicas.
  configuration_values = jsonencode({
    controller = { replicaCount = 1 }
  })

  # module.eks includes the system node group: the add-on pods need a node to start on.
  depends_on = [module.eks, aws_iam_role_policy_attachment.ebs_csi]
}

# Not marked as the cluster default: only workloads that ask for "gp3" use it.
resource "kubernetes_storage_class_v1" "gp3" {
  count = local.jenkins

  metadata {
    name = "gp3"
  }

  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete" # deleting the PVC deletes the volume (no orphaned, billed volumes)
  allow_volume_expansion = true
  # Create the volume only when a pod is scheduled, so it lands in the same Availability Zone as the node.
  volume_binding_mode = "WaitForFirstConsumer"

  parameters = {
    type      = "gp3"
    encrypted = "true" # Jenkins home holds credentials and build history
  }

  depends_on = [aws_eks_addon.ebs_csi]
}

# --- 2. Namespaces -------------------------------------------------------------------------------

# "baseline" Pod Security: blocks privileged containers, host paths and host networking.
# Builds that need docker build should use Kaniko or BuildKit (rootless), not a privileged DinD.
resource "kubernetes_namespace" "jenkins" {
  count = local.jenkins

  metadata {
    name = "jenkins"
    labels = {
      "pod-security.kubernetes.io/enforce" = "baseline"
    }
  }

  # Destroy order: this namespace (and the Jenkins volume claim in it) must be deleted BEFORE the
  # EBS CSI driver and the StorageClass, otherwise the EBS volume is left behind and keeps billing.
  depends_on = [kubernetes_storage_class_v1.gp3]
}

resource "kubernetes_namespace" "jenkins_agents" {
  count = local.jenkins

  metadata {
    name = "jenkins-agents"
    labels = {
      "pod-security.kubernetes.io/enforce" = "baseline"
    }
  }

  # Destroy the agents (and their pods) before their NodePool, so the nodes drain cleanly.
  depends_on = [kubectl_manifest.node_pool_jenkins]
}

# Default requests and limits for containers in the agents namespace.
# Karpenter sizes nodes from pod requests (see arc.tf); a container without a memory limit
# could take the whole node.
resource "kubernetes_limit_range_v1" "jenkins_agents" {
  count = local.jenkins

  metadata {
    name      = "default-requests"
    namespace = kubernetes_namespace.jenkins_agents[0].metadata[0].name
  }

  spec {
    limit {
      type = "Container"
      default_request = {
        cpu    = "250m"
        memory = "512Mi"
      }
      default = {
        memory = "1Gi"
      }
    }
  }
}

# Upper bound for everything in the agents namespace, whatever the Jenkinsfiles ask for.
# Below the NodePool cap (6 vCPU of nodes): two parallel build pods need about 1.3 vCPU.
resource "kubernetes_resource_quota_v1" "jenkins_agents" {
  count = local.jenkins

  metadata {
    name      = "agents"
    namespace = kubernetes_namespace.jenkins_agents[0].metadata[0].name
  }

  spec {
    hard = {
      "pods"            = "6"
      "requests.cpu"    = "3"
      "requests.memory" = "6Gi"
    }
  }
}

# --- 3. Admin login ---------------------------------------------------------------------------

# Read by the Jenkins chart (controller.admin.existingSecret: jenkins-admin).
resource "kubernetes_secret" "jenkins_admin" {
  count = local.jenkins

  metadata {
    name      = "jenkins-admin"
    namespace = kubernetes_namespace.jenkins[0].metadata[0].name
  }

  data = {
    "jenkins-admin-user"     = "admin"
    "jenkins-admin-password" = var.jenkins_admin_password
  }

  lifecycle {
    precondition {
      condition     = length(var.jenkins_admin_password) >= 12
      error_message = "Set TF_VAR_jenkins_admin_password to a password of at least 12 characters (or set jenkins_enabled = false)."
    }
  }
}

# --- 4. Karpenter: nodes for Jenkins agents ----------------------------------------------------

# Own pool (not the ARC ones): the ARC pools are capped at 4 vCPU each and shared by runner jobs.
# Same shape as arc-medium.tf. The name "jenkins" and the taint must match agent.nodeSelector and
# the toleration in the Jenkins values.
resource "kubectl_manifest" "node_class_jenkins" {
  count = local.jenkins

  yaml_body = yamlencode({
    apiVersion = "karpenter.k8s.aws/v1"
    kind       = "EC2NodeClass"
    metadata   = { name = "jenkins" }
    spec = {
      role             = module.karpenter.node_iam_role_name
      amiSelectorTerms = [{ alias = "al2023@latest" }]
      subnetSelectorTerms = [
        { tags = { "karpenter.sh/discovery" = var.cluster_name } }
      ]
      securityGroupSelectorTerms = [
        { tags = { "karpenter.sh/discovery" = var.cluster_name } }
      ]
      # Room for the workspace and for pulled build images.
      blockDeviceMappings = [{
        deviceName = "/dev/xvda"
        ebs = {
          volumeSize          = "30Gi"
          volumeType          = "gp3"
          deleteOnTermination = true
        }
      }]
    }
  })

  wait       = true
  depends_on = [helm_release.karpenter]
}

resource "kubectl_manifest" "node_pool_jenkins" {
  count = local.jenkins

  yaml_body = yamlencode({
    apiVersion = "karpenter.sh/v1"
    kind       = "NodePool"
    metadata   = { name = "jenkins" }
    spec = {
      template = {
        spec = {
          nodeClassRef = {
            group = "karpenter.k8s.aws"
            kind  = "EC2NodeClass"
            name  = "jenkins"
          }
          requirements = [
            # Both architectures: the pipeline builds one image per architecture, each on a node of that
            # architecture. The EC2NodeClass AMI alias picks the matching AMI automatically.
            { key = "kubernetes.io/arch", operator = "In", values = ["amd64", "arm64"] },
            { key = "karpenter.sh/capacity-type", operator = "In", values = ["on-demand"] },
            # Free Tier eligible types only: other types are rejected by the Free plan.
            { key = "node.kubernetes.io/instance-type", operator = "In", values = var.jenkins_agent_instance_types },
          ]
          # Only pods that tolerate this taint (Jenkins agents) can land here, so nothing else
          # keeps these nodes alive and WhenEmpty can remove them.
          taints = [
            { key = "dedicated", value = "jenkins", effect = "NoSchedule" }
          ]
          expireAfter = "24h"
        }
      }
      # Safety cap: never run more than 6 vCPU of Jenkins agent nodes in total (three 2 vCPU nodes).
      # A normal build needs two: one amd64 and one arm64.
      limits = { cpu = "6" }
      disruption = {
        consolidationPolicy = "WhenEmpty"
        consolidateAfter    = "1m"
      }
    }
  })

  wait       = true
  depends_on = [kubectl_manifest.node_class_jenkins]
}

# --- 5. ECR push for build agents ----------------------------------------------------------------

# Identity for Jenkins agent pods (service account "jenkins-agent", created by the Jenkins chart).
# Same idea as the ARC runners in ecr.tf, but narrower: push to the demo IMAGE repository only,
# not the Helm chart repository (Jenkins does not build charts).
resource "aws_iam_role" "jenkins_agent" {
  count = local.jenkins

  name               = "${var.cluster_name}-jenkins-agent"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

data "aws_iam_policy_document" "jenkins_agent_ecr" {
  # Logging in to ECR is account-wide, so it needs "*".
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchGetImage",
      # Reading layers back: Kaniko and manifest-tool read images they already pushed.
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [data.aws_ecr_repository.demo.arn]
  }
}

resource "aws_iam_role_policy" "jenkins_agent_ecr" {
  count = local.jenkins

  name   = "ecr-push"
  role   = aws_iam_role.jenkins_agent[0].id
  policy = data.aws_iam_policy_document.jenkins_agent_ecr.json
}

# Pods using this service account in jenkins-agents get the role above.
# The service account name must match serviceAccountAgent.name in the Jenkins values,
# and every Jenkinsfile pod must set serviceAccountName (a custom pod YAML does not inherit it).
resource "aws_eks_pod_identity_association" "jenkins_agent" {
  count = local.jenkins

  cluster_name    = module.eks.cluster_name
  namespace       = kubernetes_namespace.jenkins_agents[0].metadata[0].name
  service_account = "jenkins-agent"
  role_arn        = aws_iam_role.jenkins_agent[0].arn
}

output "jenkins_access" {
  description = "How to reach the Jenkins UI once Argo CD has deployed it (port 8081 locally, because Argo CD uses 8080)."
  value       = var.jenkins_enabled ? "kubectl -n jenkins port-forward svc/jenkins 8081:8080  ->  http://localhost:8081  |  user: admin, password: the value of TF_VAR_jenkins_admin_password" : "jenkins_enabled = false"
}
