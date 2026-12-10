locals {
  environment = "dev"

  # Port of the TLS proxy sidecar: the ALB target and the only port the app
  # security group admits from the ALB
  tls_proxy_port = 8443

  common_tags = {
    application = var.app_name
    environment = local.environment
    managed-by  = "opentofu"
    platform    = "platform-engineering"
  }
}

# ──────────────────────────────────────────────────────────────────────────────
# Monitoring (CloudWatch log groups, X-Ray, alarms)
# ──────────────────────────────────────────────────────────────────────────────
module "monitoring" {
  source = "../../modules/monitoring"

  name        = var.app_name
  environment = local.environment
  tags        = local.common_tags

  log_retention_days = 30

  # Dev: capture 100% of traces for full observability during development
  enable_xray        = true
  xray_sampling_rate = 1.0
}

# ──────────────────────────────────────────────────────────────────────────────
# Networking (VPC, subnets, security groups, Route 53)
# ──────────────────────────────────────────────────────────────────────────────
module "networking" {
  source = "../../modules/networking"

  name        = var.app_name
  environment = local.environment
  tags        = local.common_tags

  # Dev CIDR block: 10.10.0.0/16 (non-overlapping with staging/prod)
  vpc_cidr             = "10.10.0.0/16"
  private_subnet_cidrs = ["10.10.1.0/24", "10.10.2.0/24"]
  public_subnet_cidrs  = ["10.10.3.0/24", "10.10.4.0/24"]

  # Single NAT Gateway is sufficient for dev (cost-saving)
  single_nat_gateway = true

  flow_log_retention_days = 30

  app_port = local.tls_proxy_port

  # ACM certificate: issued for <app_name>.dev.<main_domain> via DNS validation
  main_domain = var.main_domain

  # The ALB exchanges authentication tokens with the identity provider
  alb_egress_https = var.main_domain != ""

  # Dev's ALB is internet-facing, so its DNS record belongs in the public zone
  # (created below). Staging and prod set this true and publish in a
  # VPC-private zone instead — their internal ALBs must not appear in public DNS.
  private_app_dns = false
}

# ──────────────────────────────────────────────────────────────────────────────
# Web App (ECS Fargate, ALB, IAM)
# ──────────────────────────────────────────────────────────────────────────────
module "webapp" {
  source = "../../modules/webapp"

  name        = var.app_name
  environment = local.environment
  tags        = local.common_tags

  # Networking: dev uses a public (internet-facing) ALB so GitHub-hosted runners
  # can reach the app for HTTP smoke tests without needing VPN or private runners.
  # Staging and prod use an internal ALB instead.
  vpc_id         = module.networking.vpc_id
  app_subnet_ids = module.networking.private_subnet_ids
  alb_subnet_ids = module.networking.public_subnet_ids
  alb_sg_id      = module.networking.alb_sg_id
  app_sg_id      = module.networking.app_sg_id
  alb_internal   = false

  container_image                  = var.container_image
  registry_credentials_secret_arn  = var.registry_credentials_secret_arn
  registry_credentials_kms_key_arn = var.registry_credentials_kms_key_arn
  container_port                   = var.container_port
  tls_proxy_port                   = local.tls_proxy_port

  # Dev: smallest Fargate size — fast iteration, low cost
  task_cpu    = 256
  task_memory = 512

  # Dev: fixed single task, no autoscaling
  desired_count      = 1
  enable_autoscaling = false

  # TLS 1.3 enforced in all environments per company policy (module validates this).
  # enable_https must be a plan-time value — var.main_domain != "" is always known at plan time.
  enable_https    = var.main_domain != ""
  certificate_arn = module.networking.certificate_arn
  ssl_policy      = "ELBSecurityPolicy-TLS13-1-3-2021-06"

  # Dev: rolling deployment (no CodeDeploy), faster iteration
  enable_blue_green = false

  app_settings = var.app_settings

  # Authentication at the ALB, active whenever HTTPS is (requires main_domain);
  # one non-interactive test user per environment, password in Secrets Manager
  enable_auth       = var.main_domain != ""
  app_fqdn          = module.networking.cert_domain_name
  auth_default_user = "developer"

  # Observability
  log_group_name            = module.monitoring.log_group_name
  enable_xray               = true
  enable_container_insights = true

  health_check_path = var.health_check_path
}

# ──────────────────────────────────────────────────────────────────────────────
# DNS — alias record pointing the app FQDN at the ALB, in the PUBLIC zone.
# Correct for dev only: the ALB is internet-facing, so the record answers with
# public IPs. Created only when main_domain is set; omitted for plain HTTP-only
# deployments.
# ──────────────────────────────────────────────────────────────────────────────
resource "aws_route53_record" "alb" {
  count   = var.main_domain != "" ? 1 : 0
  zone_id = module.networking.public_zone_id
  name    = module.networking.cert_domain_name
  type    = "A"

  alias {
    name                   = module.webapp.alb_dns
    zone_id                = module.webapp.alb_zone_id
    evaluate_target_health = true
  }
}

# ──────────────────────────────────────────────────────────────────────────────
# Resource Group — all resources for this app/environment in one view
# Tag-based query: matches every resource tagged with application + environment
# + platform. All modules apply these tags via their base_tags local.
# ──────────────────────────────────────────────────────────────────────────────
resource "aws_resourcegroups_group" "this" {
  name        = "rg-${var.app_name}-${local.environment}"
  description = "All ${var.app_name} resources deployed to the ${local.environment} environment"

  resource_query {
    query = jsonencode({
      ResourceTypeFilters = ["AWS::AllSupported"]
      TagFilters = [
        { Key = "application", Values = [var.app_name] },
        { Key = "environment", Values = [local.environment] },
        { Key = "platform", Values = ["platform-engineering"] },
      ]
    })
  }

  tags = local.common_tags
}
