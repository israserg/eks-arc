# AWS Load Balancer Controller: turns Kubernetes Ingress objects into Application Load Balancers.
# The controller itself costs nothing extra. An ALB (and its bill) appears only when an Ingress
# exists, and is removed when that Ingress is deleted.
#
# Delete order matters: remove the Ingress first (set ingress.enabled=false in the eks-gitops repo)
# and wait for the ALB to disappear, THEN remove the controller or destroy the cluster. Without a
# running controller nobody deletes the ALB: it keeps billing and blocks deleting the VPC.

# What the controller may do in AWS. Copied from the controller's own repository, same version as
# the chart below: policies/aws-load-balancer-controller-v3.7.1.json
resource "aws_iam_policy" "lbc" {
  name   = "${var.cluster_name}-aws-load-balancer-controller"
  policy = file("${path.module}/policies/aws-load-balancer-controller-v3.7.1.json")
}

# Role that only EKS Pod Identity can hand to pods.
data "aws_iam_policy_document" "lbc_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lbc" {
  name               = "${var.cluster_name}-aws-load-balancer-controller"
  assume_role_policy = data.aws_iam_policy_document.lbc_assume.json
}

resource "aws_iam_role_policy_attachment" "lbc" {
  role       = aws_iam_role.lbc.name
  policy_arn = aws_iam_policy.lbc.arn
}

# Pod Identity link: the controller's service account gets the role above.
resource "aws_eks_pod_identity_association" "lbc" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.lbc.arn
}

resource "helm_release" "lbc" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = "3.7.1"

  values = [yamlencode({
    clusterName = module.eks.cluster_name
    # Given explicitly so the controller doesn't have to ask the instance metadata service,
    # which pods usually can't reach.
    region = var.region
    vpcId  = module.vpc.vpc_id

    replicaCount = 1 # chart default is 2; one is enough for training

    # We only use Ingress. This webhook would intercept every new Service in the cluster, so with
    # one replica a restarting controller could make unrelated installs fail.
    enableServiceMutatorWebhook = false

    serviceAccount = {
      create = true
      name   = "aws-load-balancer-controller"
    }

    resources = {
      requests = { cpu = "50m", memory = "128Mi" }
      limits   = { memory = "256Mi" }
    }
  })]

  depends_on = [
    module.eks,
    aws_eks_pod_identity_association.lbc,
    aws_iam_role_policy_attachment.lbc,
  ]
}
