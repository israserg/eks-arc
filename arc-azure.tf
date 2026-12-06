# Runner scale set for the Azure training repo (israserg/azure-training).
#
# A scale set registers to ONE repo, so this repo gets its own scale set:
#   runs-on: arc-azure
#
# Jobs build an image, push it to Azure Container Registry and deploy to AKS. Azure access comes
# from GitHub OIDC → Entra ID federated credential (configured on the Azure side), NOT from AWS.
#
# Differences from the other scale sets (least privilege):
#   - Docker-in-Docker like arc-app (needs docker build / run / push).
#   - No ECR service account: pods use the namespace "default" service account, like
#     arc-databricks, so they get no AWS permissions at all.
# It shares the controller, the GitHub secret and the small "runners" NodePool.

resource "helm_release" "arc_azure" {
  count = var.azure_repo_url != "" ? local.arc_enabled : 0

  name       = "arc-azure" # this name is the runs-on label
  namespace  = kubernetes_namespace.arc_runners[0].metadata[0].name
  repository = "oci://ghcr.io/actions/actions-runner-controller-charts"
  chart      = "gha-runner-scale-set"
  version    = "0.15.1"

  values = [yamlencode({
    githubConfigUrl    = var.azure_repo_url
    githubConfigSecret = kubernetes_secret.github_credentials[0].metadata[0].name
    minRunners         = 0
    maxRunners         = 1 # shares the "runners" NodePool 4 vCPU cap with the other small scale sets

    containerMode = {
      type = "dind"
    }

    template = {
      spec = {
        nodeSelector = { "karpenter.sh/nodepool" = "runners" }
        tolerations = [
          { key = "dedicated", operator = "Equal", value = "runners", effect = "NoSchedule" }
        ]
      }
    }
  })]

  depends_on = [
    helm_release.arc_controller,
    kubectl_manifest.node_pool,
    kubernetes_limit_range_v1.arc_runners,
  ]
}
