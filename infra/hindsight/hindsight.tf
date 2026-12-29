# IRSA role for Hindsight service account (S3 + Bedrock access)
module "hindsight_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.0"

  role_name_prefix = "${var.project_name}-api-"

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["hindsight:hindsight", "hindsight:litellm-proxy"]
    }
  }

  role_policy_arns = {
    s3      = aws_iam_policy.hindsight_s3.arn
    bedrock = aws_iam_policy.hindsight_bedrock.arn
  }

  tags = local.tags
}

# Kubernetes secret for Hindsight (Helm's existingSecret feature)
resource "kubernetes_secret" "hindsight" {
  metadata {
    name      = "hindsight-secret"
    namespace = kubernetes_namespace.hindsight.metadata[0].name
  }

  data = merge(
    {
      "postgres-password" = var.db_password
    },
    var.hindsight_api_key != null ? {
      "HINDSIGHT_API_TENANT_API_KEY"   = var.hindsight_api_key
      "HINDSIGHT_CP_DATAPLANE_API_KEY" = var.hindsight_api_key
      } : {
      # Control Plane still needs a key to talk to the API server
      # Generate a deterministic one from the database password
      "HINDSIGHT_CP_DATAPLANE_API_KEY" = var.db_password
    }
  )

  depends_on = [kubernetes_namespace.hindsight]
}

# ConfigMap containing the Cognito auth extension Python source
resource "kubernetes_config_map" "cognito_extension" {
  metadata {
    name      = "hindsight-cognito-auth"
    namespace = kubernetes_namespace.hindsight.metadata[0].name
  }

  data = {
    "__init__.py" = file("${path.module}/extensions/hindsight_cognito_auth/__init__.py")
    "tenant.py"   = file("${path.module}/extensions/hindsight_cognito_auth/tenant.py")
    "oauth.py"    = file("${path.module}/extensions/hindsight_cognito_auth/oauth.py")
  }

  depends_on = [kubernetes_namespace.hindsight]
}

# Security group for ALB. Access control is Cognito at the ALB (JWT validation
# on the API host, OIDC on the Control Plane); alb_ingress_cidrs only narrows
# who can connect. Set it to [] to take the ALB off the network entirely.
# Attribute syntax so an empty list actually removes existing rules.
resource "aws_security_group" "alb" {
  name_prefix = "${var.project_name}-alb-"
  vpc_id      = module.vpc.vpc_id

  ingress = concat(
    length(var.alb_ingress_cidrs) > 0 ? [{
      description      = "HTTPS"
      from_port        = 443
      to_port          = 443
      protocol         = "tcp"
      cidr_blocks      = var.alb_ingress_cidrs
      ipv6_cidr_blocks = []
      prefix_list_ids  = []
      security_groups  = []
      self             = false
    }] : [],
    # HTTP only performs an HTTP->HTTPS redirect. Scoped to my_ip when
    # provided and omitted otherwise, so port 80 is never open to the world.
    var.my_ip != null && length(var.alb_ingress_cidrs) > 0 ? [{
      description      = "HTTP for redirect (allowlisted)"
      from_port        = 80
      to_port          = 80
      protocol         = "tcp"
      cidr_blocks      = [var.my_ip]
      ipv6_cidr_blocks = []
      prefix_list_ids  = []
      security_groups  = []
      self             = false
    }] : [],
  )

  egress = [{
    description      = "All outbound (ALB to targets)"
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = []
    prefix_list_ids  = []
    security_groups  = []
    self             = false
  }]

  tags = local.tags
}

# Allow ALB to reach Fargate pods (cluster SG) on application ports
resource "aws_security_group_rule" "alb_to_pods" {
  type                     = "ingress"
  from_port                = 8888
  to_port                  = 8888
  protocol                 = "tcp"
  security_group_id        = module.eks.cluster_primary_security_group_id
  source_security_group_id = aws_security_group.alb.id
  description              = "ALB to Hindsight API pods"
}

resource "aws_security_group_rule" "alb_to_control_plane_pods" {
  type                     = "ingress"
  from_port                = 3000
  to_port                  = 3000
  protocol                 = "tcp"
  security_group_id        = module.eks.cluster_primary_security_group_id
  source_security_group_id = aws_security_group.alb.id
  description              = "ALB to Hindsight Control Plane pods"
}

resource "helm_release" "hindsight" {
  name       = "hindsight"
  repository = "oci://ghcr.io/vectorize-io/charts"
  chart      = "hindsight"
  version    = "0.5.4"
  namespace  = kubernetes_namespace.hindsight.metadata[0].name

  # Fargate pod scheduling + image pull + Bedrock init can take 5+ minutes
  timeout = 600
  wait    = true

  # With public_endpoint, the ALB rejects any API request without a valid
  # Cognito JWT from the pool (alb.ingress.kubernetes.io/jwt-validation,
  # LBC >= v2.15) and the API ingress is bound to hindsight_domain. Passed as
  # a values document, not `set`: Helm parses `{...}` in --set as a list.
  values = concat(
    [file("${path.module}/values/hindsight.yaml")],
    var.public_endpoint ? [yamlencode({
      ingress = {
        annotations = {
          "alb.ingress.kubernetes.io/jwt-validation" = jsonencode({
            jwksEndpoint = local.cognito_jwks_url
            issuer       = local.cognito_issuer
          })
        }
        hosts = [{
          host  = var.hindsight_domain
          paths = [{ path = "/", pathType = "Prefix", service = "api" }]
        }]
      }
    })] : [],
  )

  # Override values that depend on Terraform resources
  set {
    name  = "existingSecret"
    value = kubernetes_secret.hindsight.metadata[0].name
  }

  set {
    name  = "postgresql.external.host"
    value = aws_rds_cluster.hindsight.endpoint
  }

  set {
    name  = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn"
    value = module.hindsight_irsa.iam_role_arn
  }

  set {
    name  = "api.env.HINDSIGHT_API_FILE_STORAGE_S3_BUCKET"
    value = aws_s3_bucket.hindsight.id
  }

  set {
    name  = "api.env.HINDSIGHT_API_FILE_STORAGE_S3_REGION"
    value = var.aws_region
  }

  set {
    name  = "api.env.HINDSIGHT_API_LLM_MODEL"
    value = var.bedrock_model_id
  }

  set {
    name  = "api.env.AWS_REGION_NAME"
    value = var.aws_region
  }

  set {
    name  = "ingress.annotations.alb\\.ingress\\.kubernetes\\.io/security-groups"
    value = aws_security_group.alb.id
  }

  set {
    name  = "ingress.annotations.alb\\.ingress\\.kubernetes\\.io/group\\.name"
    value = "hindsight"
  }

  set {
    name  = "ingress.annotations.alb\\.ingress\\.kubernetes\\.io/scheme"
    value = var.public_endpoint ? "internet-facing" : "internal"
  }

  set {
    name  = "ingress.annotations.alb\\.ingress\\.kubernetes\\.io/listen-ports"
    value = var.public_endpoint ? "[{\"HTTPS\":443}\\,{\"HTTP\":80}]" : "[{\"HTTP\":80}]"
  }

  # HTTPS certificate + ssl-redirect only when public.
  dynamic "set" {
    for_each = var.public_endpoint ? [1] : []
    content {
      name  = "ingress.annotations.alb\\.ingress\\.kubernetes\\.io/certificate-arn"
      value = aws_acm_certificate_validation.hindsight[0].certificate_arn
    }
  }

  dynamic "set" {
    for_each = var.public_endpoint ? [1] : []
    content {
      name  = "ingress.annotations.alb\\.ingress\\.kubernetes\\.io/ssl-redirect"
      value = "443"
    }
  }

  # Cognito auth extension configuration
  set {
    name  = "api.env.HINDSIGHT_API_TENANT_EXTENSION"
    value = "hindsight_cognito_auth.tenant:CognitoTenantExtension"
  }

  set {
    name  = "api.env.HINDSIGHT_API_HTTP_EXTENSION"
    value = "hindsight_cognito_auth.oauth:CognitoOAuthExtension"
  }

  set {
    name  = "api.env.HINDSIGHT_API_TENANT_COGNITO_ISSUER"
    value = local.cognito_issuer
  }

  set {
    name  = "api.env.HINDSIGHT_API_TENANT_COGNITO_DOMAIN"
    value = local.cognito_domain
  }

  set {
    name  = "api.env.HINDSIGHT_API_TENANT_COGNITO_CLIENT_ID"
    value = aws_cognito_user_pool_client.hindsight_mcp.id
  }

  # Extra Cognito clients (same pool) whose tokens are accepted
  set {
    name  = "api.env.HINDSIGHT_API_TENANT_COGNITO_ALLOWED_CLIENT_IDS"
    value = join("\\,", var.cognito_allowed_client_ids)
  }

  # Advertised in OAuth discovery so MCP clients find Cognito (RFC 9728)
  set {
    name  = "api.env.HINDSIGHT_API_TENANT_PUBLIC_URL"
    value = local.hindsight_public_url
  }

  set {
    name  = "api.env.PYTHONPATH"
    value = "/app"
  }

  # Mount the extension source into the API container
  set {
    name  = "api.extraVolumes[0].name"
    value = "cognito-auth-ext"
  }

  set {
    name  = "api.extraVolumes[0].configMap.name"
    value = kubernetes_config_map.cognito_extension.metadata[0].name
  }

  set {
    name  = "api.extraVolumeMounts[0].name"
    value = "cognito-auth-ext"
  }

  set {
    name  = "api.extraVolumeMounts[0].mountPath"
    value = "/app/hindsight_cognito_auth"
  }

  set {
    name  = "api.extraVolumeMounts[0].readOnly"
    value = "true"
  }

  # Mount the extension source into the worker container
  set {
    name  = "worker.extraVolumes[0].name"
    value = "cognito-auth-ext"
  }

  set {
    name  = "worker.extraVolumes[0].configMap.name"
    value = kubernetes_config_map.cognito_extension.metadata[0].name
  }

  set {
    name  = "worker.extraVolumeMounts[0].name"
    value = "cognito-auth-ext"
  }

  set {
    name  = "worker.extraVolumeMounts[0].mountPath"
    value = "/app/hindsight_cognito_auth"
  }

  set {
    name  = "worker.extraVolumeMounts[0].readOnly"
    value = "true"
  }

  depends_on = [
    helm_release.lb_controller,
    aws_rds_cluster_instance.hindsight,
    kubernetes_secret.hindsight,
    kubernetes_service.litellm_proxy,
    kubernetes_config_map.cognito_extension,
  ]
}

# Data source to read the ALB hostname after the ingress is created
data "kubernetes_ingress_v1" "hindsight" {
  metadata {
    name      = "hindsight"
    namespace = kubernetes_namespace.hindsight.metadata[0].name
  }

  depends_on = [helm_release.hindsight]
}

# Secret for ALB OIDC authentication (Cognito ALB client credentials)
resource "kubernetes_secret" "alb_oidc" {
  count = var.public_endpoint ? 1 : 0

  metadata {
    name      = "hindsight-alb-oidc-secret"
    namespace = kubernetes_namespace.hindsight.metadata[0].name
  }

  data = {
    clientId     = aws_cognito_user_pool_client.hindsight_alb[0].id
    clientSecret = aws_cognito_user_pool_client.hindsight_alb[0].client_secret
  }

  depends_on = [kubernetes_namespace.hindsight]
}

# RBAC: Allow the ALB controller to read the OIDC secret in the hindsight namespace
resource "kubernetes_role" "alb_controller_secret_reader" {
  count = var.public_endpoint ? 1 : 0

  metadata {
    name      = "alb-controller-secret-reader"
    namespace = kubernetes_namespace.hindsight.metadata[0].name
  }

  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    verbs          = ["get"]
    resource_names = [kubernetes_secret.alb_oidc[0].metadata[0].name]
  }
}

resource "kubernetes_role_binding" "alb_controller_secret_reader" {
  count = var.public_endpoint ? 1 : 0

  metadata {
    name      = "alb-controller-secret-reader"
    namespace = kubernetes_namespace.hindsight.metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.alb_controller_secret_reader[0].metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "aws-load-balancer-controller"
    namespace = "kube-system"
  }
}

# Control Plane ingress — PUBLIC variant (ALB OIDC via Cognito hosted UI).
resource "kubernetes_ingress_v1" "control_plane_public" {
  count = var.public_endpoint ? 1 : 0

  metadata {
    name      = "hindsight-control-plane"
    namespace = kubernetes_namespace.hindsight.metadata[0].name
    annotations = {
      "kubernetes.io/ingress.class"               = "alb"
      "alb.ingress.kubernetes.io/scheme"          = "internet-facing"
      "alb.ingress.kubernetes.io/target-type"     = "ip"
      "alb.ingress.kubernetes.io/group.name"      = "hindsight"
      "alb.ingress.kubernetes.io/group.order"     = "1"
      "alb.ingress.kubernetes.io/listen-ports"    = jsonencode([{ "HTTPS" = 443 }])
      "alb.ingress.kubernetes.io/certificate-arn" = aws_acm_certificate_validation.hindsight[0].certificate_arn
      "alb.ingress.kubernetes.io/security-groups" = aws_security_group.alb.id
      "alb.ingress.kubernetes.io/auth-type"       = "oidc"
      "alb.ingress.kubernetes.io/auth-idp-oidc" = jsonencode({
        issuer                = local.cognito_issuer
        authorizationEndpoint = "https://${local.cognito_domain}/oauth2/authorize"
        tokenEndpoint         = "https://${local.cognito_domain}/oauth2/token"
        userInfoEndpoint      = "https://${local.cognito_domain}/oauth2/userInfo"
        secretName            = "hindsight-alb-oidc-secret"
      })
      "alb.ingress.kubernetes.io/auth-scope"                      = "openid email profile"
      "alb.ingress.kubernetes.io/auth-session-cookie"             = "AWSELBAuthSessionCookie"
      "alb.ingress.kubernetes.io/auth-session-timeout"            = "3600"
      "alb.ingress.kubernetes.io/auth-on-unauthenticated-request" = "authenticate"
    }
  }

  spec {
    ingress_class_name = "alb"
    rule {
      host = "cp.${var.hindsight_domain}"
      http {
        path {
          path      = "/"
          path_type = "Prefix"
          backend {
            service {
              name = "hindsight-control-plane"
              port {
                number = 3000
              }
            }
          }
        }
      }
    }
  }

  depends_on = [
    helm_release.hindsight,
    kubernetes_secret.alb_oidc,
    aws_acm_certificate_validation.hindsight,
    # Keep the VPC (NAT egress) and the controller's IRSA alive until this ingress
    # is destroyed. Terraform destroys a resource before its dependencies, so this
    # ensures the AWS Load Balancer Controller can still reach the ELB API to
    # process this ingress's group.ingress.k8s.aws/<group> finalizer when Terraform
    # deletes it. Without these, NAT/IAM can be torn down in parallel, severing the
    # controller's egress and hanging the delete (see alb_drain in alb.tf).
    module.vpc,
    module.lb_controller_irsa,
  ]
}

# Unauthenticated OAuth discovery documents (RFC 9728 / RFC 8414), PUBLIC only.
# MCP clients read these before they have a token, so they are evaluated ahead
# of the JWT-validated API ingress (group.order 10). Everything else on the API
# host requires a valid Cognito JWT at the ALB.
resource "kubernetes_ingress_v1" "oauth_discovery" {
  count = var.public_endpoint ? 1 : 0

  metadata {
    name      = "hindsight-oauth-discovery"
    namespace = kubernetes_namespace.hindsight.metadata[0].name
    annotations = {
      "alb.ingress.kubernetes.io/scheme"           = "internet-facing"
      "alb.ingress.kubernetes.io/target-type"      = "ip"
      "alb.ingress.kubernetes.io/group.name"       = "hindsight"
      "alb.ingress.kubernetes.io/group.order"      = "5"
      "alb.ingress.kubernetes.io/listen-ports"     = jsonencode([{ "HTTPS" = 443 }])
      "alb.ingress.kubernetes.io/certificate-arn"  = aws_acm_certificate_validation.hindsight[0].certificate_arn
      "alb.ingress.kubernetes.io/security-groups"  = aws_security_group.alb.id
      "alb.ingress.kubernetes.io/healthcheck-path" = "/health"
    }
  }

  spec {
    ingress_class_name = "alb"

    rule {
      host = var.hindsight_domain
      http {
        dynamic "path" {
          for_each = [
            "/.well-known/oauth-protected-resource",
            "/.well-known/oauth-protected-resource/*",
            "/.well-known/oauth-authorization-server",
          ]
          content {
            path      = path.value
            path_type = endswith(path.value, "/*") ? "ImplementationSpecific" : "Exact"
            backend {
              service {
                name = "hindsight-api"
                port {
                  number = 8888
                }
              }
            }
          }
        }
      }
    }
  }

  depends_on = [
    helm_release.hindsight,
    aws_acm_certificate_validation.hindsight,
    module.vpc,
    module.lb_controller_irsa,
  ]
}

# Control Plane ingress — INTERNAL variant (no OIDC; reached via port-forward).
resource "kubernetes_ingress_v1" "control_plane_internal" {
  count = var.public_endpoint ? 0 : 1

  metadata {
    name      = "hindsight-control-plane"
    namespace = kubernetes_namespace.hindsight.metadata[0].name
    annotations = {
      "kubernetes.io/ingress.class"            = "alb"
      "alb.ingress.kubernetes.io/scheme"       = "internal"
      "alb.ingress.kubernetes.io/target-type"  = "ip"
      "alb.ingress.kubernetes.io/group.name"   = "hindsight"
      "alb.ingress.kubernetes.io/group.order"  = "1"
      "alb.ingress.kubernetes.io/listen-ports" = jsonencode([{ "HTTP" = 80 }])
    }
  }

  spec {
    ingress_class_name = "alb"
    rule {
      http {
        path {
          path      = "/"
          path_type = "Prefix"
          backend {
            service {
              name = "hindsight-control-plane"
              port {
                number = 3000
              }
            }
          }
        }
      }
    }
  }

  depends_on = [
    helm_release.hindsight,
    # Keep VPC (NAT egress) + controller IRSA alive until this ingress is
    # destroyed, so the controller can process its finalizer on delete. See the
    # matching note on control_plane_public and alb_drain in alb.tf.
    module.vpc,
    module.lb_controller_irsa,
  ]
}
