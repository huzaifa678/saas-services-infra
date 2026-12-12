terraform {
  required_version = ">= 1.3.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.95.0"
    }
  }
}

# Resolve the IAM role behind whoever is running Terraform. With
# enable_cluster_creator_admin_permissions turned OFF, this role gets cluster
# admin through an explicit access entry instead of the bootstrap shortcut, so
# the cluster is never left without an administrator.
data "aws_caller_identity" "current" {}

data "aws_iam_session_context" "current" {
  arn = data.aws_caller_identity.current.arn
}

locals {
  admin_principal_arns = toset(concat(
    var.include_caller_as_cluster_admin ? [data.aws_iam_session_context.current.issuer_arn] : [],
    var.cluster_admin_principal_arns,
  ))

  # AWS-managed cluster-scoped admin policy, attached via an access entry.
  cluster_admin_policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_entries = {
    for arn in local.admin_principal_arns : arn => {
      principal_arn = arn
      policy_associations = {
        admin = {
          policy_arn = local.cluster_admin_policy_arn
          access_scope = {
            type = "cluster"
          }
        }
      }
    }
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.0"

  cluster_name    = var.cluster_name
  cluster_version = var.kubernetes_version

  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnets

  # Endpoint posture is driven by the platform layer / guardrails. Private access
  # is always on; public access (dev only) is CIDR-scoped, never wide open.
  cluster_endpoint_private_access      = true
  cluster_endpoint_public_access       = var.enable_public_access
  cluster_endpoint_public_access_cidrs = var.endpoint_public_access_cidrs

  # disabled because of accumulating cost and exceeding free-tier usage.
  cluster_enabled_log_types = []

  # Envelope-encrypt secrets with the shared CMK from 00-network (the module does
  # not create its own key).
  create_kms_key = false
  cluster_encryption_config = {
    provider_key_arn = var.kms_key_arn
    resources        = ["secrets"]
  }

  # OIDC provider for IRSA / pod identity consumers in later layers.
  enable_irsa = true

  # ── Access: the API way, no creator-admin shortcut ─────────────────────────
  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = false
  access_entries                           = local.access_entries

  cluster_addons = {
    coredns = {
      resolve_conflicts_on_create = "OVERWRITE"
      resolve_conflicts_on_update = "OVERWRITE"
    }
    vpc-cni = {
      before_compute = true
      # NetworkPolicy enforcement is DISABLED. The aws-network-policy-agent drops
      # cross-node ClusterIP traffic (ArgoCD controller->repo-server and even
      # ->CoreDNS), stalling every GitOps sync. The newest agent available for
      # this k8s version (CNI v1.23.2-eksbuild.3 bundles agent v1.4.3) still
      # exhibits it, so upgrading the agent did not resolve it -- enforcement off
      # is the reliable state. Segmentation, if needed, should be done with a CNI
      # that enforces reliably (e.g. Cilium) rather than the VPC CNI agent here.
      # The version stays pinned so the CNI itself remains current.
      addon_version = "v1.23.2-eksbuild.3"
      configuration_values = jsonencode({
        enableNetworkPolicy = "false"
      })
      resolve_conflicts_on_create = "OVERWRITE"
      resolve_conflicts_on_update = "OVERWRITE"
    }
    eks-pod-identity-agent = {
      resolve_conflicts_on_create = "OVERWRITE"
      resolve_conflicts_on_update = "OVERWRITE"
    }
    aws-ebs-csi-driver = {
      service_account_role_arn    = var.ebs_csi_role_arn
      resolve_conflicts_on_create = "OVERWRITE"
      resolve_conflicts_on_update = "OVERWRITE"
    }
  }

  eks_managed_node_groups = {
    default = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [var.node_instance_type]

      min_size     = var.min_size
      max_size     = var.max_size
      desired_size = var.desired_size

      # SSM Session Manager access to the nodes. The private-only EKS endpoint is
      # reachable only by port-forwarding `kubectl` through a node via SSM. Two
      # things are required: this policy on the node role (so the agent can
      # register), and the agent itself actually running — the AL2023 EKS AMI does
      # NOT start amazon-ssm-agent by default, so cloudinit_pre_nodeadm below
      # installs (if missing) and enables it before the node joins.
      iam_role_additional_policies = {
        AmazonSSMManagedInstanceCore = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
      }

      cloudinit_pre_nodeadm = [
        {
          content_type = "text/x-shellscript; charset=\"us-ascii\""
          content      = <<-EOT
            #!/bin/bash
            systemctl enable --now amazon-ssm-agent 2>/dev/null || {
              dnf install -y amazon-ssm-agent && systemctl enable --now amazon-ssm-agent
            }
          EOT
        }
      ]

      # The module creates the node<->control-plane security group and its rules.
      # We additionally attach the external node SG (from modules/node-security-
      # group) so the data-tier SGs, which allow that SG as their only ingress
      # source, keep working.
      vpc_security_group_ids = [var.eks_nodes_sg_id]

      # IMDSv2 required (blocks SSRF credential theft). Guardrails mandates this.
      # hop_limit 2 (not 1): pods on the VPC CNI reach IMDS over an extra network
      # hop, so controllers that read the region/metadata from IMDS (karpenter,
      # aws-load-balancer-controller) fail with "ec2imds GetRegion deadline" at
      # hop_limit 1. IMDSv2 is still enforced via http_tokens=required.
      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 2
      }
    }
  }

  tags = merge(var.tags, { cluster = var.cluster_name })
}
