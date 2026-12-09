terraform {
  required_version = ">= 1.3.0"

  required_providers {
    kubectl = {
      source  = "gavinbunney/kubectl"
      version = ">= 1.7.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.1.1"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.35.0"
    }
  }
}

# This module deliberately does NOT configure the kubectl/kubernetes/helm
# providers. It inherits the default (unaliased) provider configurations from
# the calling root (layers/50-addons-helm), which set the cluster endpoint, CA,
# and the `aws eks get-token` exec auth -- and, critically, `load_config_file =
# false` on the gavinbunney/kubectl provider. Re-declaring the providers here
# would shadow the root's config for this module's resources; without
# load_config_file=false the kubectl provider falls back to a local kubeconfig
# and every kubectl_manifest read fails with a 401 ("the server has asked for
# the client to provide credentials"). Keep provider config in the root only.
