# Nodes for the demo application (namespace "demo", deployed by Argo CD from the eks-gitops repo).
#
# The demo runs two pods, one on an amd64 node and one on an arm64 (Graviton) node, to show one
# image tag serving both CPU architectures. Karpenter creates those two nodes when the pods are
# pending, and removes them again when the pods are gone.
#
# The EC2NodeClass "default" (karpenter.tf) is reused: no special disk or AMI is needed here, and
# its AMI alias already picks the right AMI for each architecture.

variable "apps_instance_types" {
  description = "Instance types Karpenter may launch for the demo pods. Free Tier eligible, one per architecture: t3.small (amd64) and t4g.small (arm64, Graviton)."
  type        = list(string)
  default     = ["t3.small", "t4g.small"]
}

resource "kubectl_manifest" "node_pool_apps" {
  yaml_body = yamlencode({
    apiVersion = "karpenter.sh/v1"
    kind       = "NodePool"
    metadata   = { name = "apps" }
    spec = {
      template = {
        spec = {
          nodeClassRef = {
            group = "karpenter.k8s.aws"
            kind  = "EC2NodeClass"
            name  = "default"
          }
          requirements = [
            # Both architectures. The demo's topology spread constraint decides which pod goes where.
            { key = "kubernetes.io/arch", operator = "In", values = ["amd64", "arm64"] },
            { key = "karpenter.sh/capacity-type", operator = "In", values = ["on-demand"] },
            # Free Tier eligible types only: other types are rejected by the Free plan.
            { key = "node.kubernetes.io/instance-type", operator = "In", values = var.apps_instance_types },
          ]
          # Only pods that tolerate this taint (the demo app, via its Helm values) can land here, so
          # nothing else keeps these nodes alive and WhenEmpty can remove them.
          taints = [
            { key = "dedicated", value = "apps", effect = "NoSchedule" }
          ]
          expireAfter = "24h"
        }
      }
      # Safety cap: never run more than 4 vCPU of demo nodes in total (two 2 vCPU nodes).
      limits = { cpu = "4" }
      disruption = {
        consolidationPolicy = "WhenEmpty"
        consolidateAfter    = "1m"
      }
    }
  })

  wait       = true
  depends_on = [kubectl_manifest.node_class]
}
