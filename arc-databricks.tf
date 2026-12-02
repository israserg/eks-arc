# Runner scale set for the Databricks training repo (israserg/databriks-training).
#
# A scale set registers to ONE repo, so this repo gets its own scale set:
#   runs-on: arc-databricks
#
# Differences from arc-runners / arc-app (least privilege):
#   - No Docker-in-Docker: Databricks jobs run the CLI / Python, not docker build.
#     No privileged dind sidecar, smaller pod.
#   - No ECR service account: pods use the namespace "default" service account,
#     so they get no AWS permissions at all.
# It shares the controller, the GitHub secret and the small "runners" NodePool.

resource "helm_release" "arc_databricks" {
  count = var.databricks_repo_url != "" ? local.arc_enabled : 0

  name       = "arc-databricks" # this name is the runs-on label
  namespace  = kubernetes_namespace.arc_runners[0].metadata[0].name
  repository = "oci://ghcr.io/actions/actions-runner-controller-charts"
  chart      = "gha-runner-scale-set"
  version    = "0.15.1"

  values = [yamlencode({
    githubConfigUrl    = var.databricks_repo_url
    githubConfigSecret = kubernetes_secret.github_credentials[0].metadata[0].name
    minRunners         = 0
    maxRunners         = 1 # shares the "runners" NodePool 4 vCPU cap with arc-runners and arc-app

    # No containerMode: the chart's default pod is a single runner container.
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
