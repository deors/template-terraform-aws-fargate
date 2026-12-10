locals {
  prefix = lower("${var.name}-${var.environment}")

  base_tags = merge(var.tags, {
    environment = var.environment
    managed-by  = "opentofu"
    platform    = "platform-engineering"
  })

  # Whether to create HTTPS listener. Driven by enable_https (a plan-time boolean),
  # not by certificate_arn, because certificate_arn may be a computed value that
  # OpenTofu cannot evaluate at plan time — which would make the count unknowable.
  create_https_listener = var.enable_https

  # CodeDeploy requires two target groups; rolling uses one
  create_green_tg = var.enable_blue_green

  # ALB authentication actions exist only on HTTPS listeners
  create_auth = var.enable_auth && local.create_https_listener

  # Tag from the image reference: after "@" for digest pins; otherwise only the
  # last path segment may carry a tag (a ":" in an earlier segment is a
  # registry port, e.g. "registry:5000/img").
  image_last_segment = element(split("/", var.container_image), length(split("/", var.container_image)) - 1)
  image_tag = strcontains(var.container_image, "@") ? split("@", var.container_image)[1] : (
    strcontains(local.image_last_segment, ":") ? split(":", local.image_last_segment)[1] : "latest"
  )

  # Container environment seeded at creation; caller settings take precedence
  container_env = merge(
    {
      # Container port contract: the port the app must listen on
      PORT = tostring(var.container_port)

      # App identity contract; the pipeline restamps these on each deploy
      APP_NAME  = var.name
      APP_ENV   = var.environment
      IMAGE_TAG = local.image_tag
    },
    var.app_settings,
  )

  # Secrets Manager secret references for the container definition
  container_secrets = [
    for name, arn in var.secrets_manager_arns : {
      name      = name
      valueFrom = arn
    }
  ]
}

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

data "aws_vpc" "this" {
  id = var.vpc_id
}

# ──────────────────────────────────────────────────────────────────────────────
# IAM – Task Execution Role
# Used by ECS to pull images from ECR and write logs to CloudWatch.
# ──────────────────────────────────────────────────────────────────────────────

resource "aws_iam_role" "task_execution" {
  name = "ecs-exec-${local.prefix}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.base_tags
}

resource "aws_iam_role_policy_attachment" "task_execution_managed" {
  role       = aws_iam_role.task_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# Grant task execution role access to Secrets Manager so container secrets
# (var.secrets_manager_arns) can be injected at task launch time.
resource "aws_iam_role_policy" "task_execution_secrets" {
  count = length(var.secrets_manager_arns) > 0 ? 1 : 0
  name  = "secrets-access"
  role  = aws_iam_role.task_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue"]
      Resource = values(var.secrets_manager_arns)
    }]
  })
}

# Registry credentials: ECS fetches the secret at task launch to authenticate
# the image pull (repositoryCredentials on the container definition).
resource "aws_iam_role_policy" "task_execution_registry_credentials" {
  count = var.registry_credentials_secret_arn != "" ? 1 : 0
  name  = "registry-credentials-access"
  role  = aws_iam_role.task_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [{
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = var.registry_credentials_secret_arn
      }],
      # Only when the secret is encrypted with a customer-managed key.
      var.registry_credentials_kms_key_arn != "" ? [{
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = var.registry_credentials_kms_key_arn
      }] : []
    )
  })
}

# ──────────────────────────────────────────────────────────────────────────────
# IAM – Task Role
# Assumed by the running container for AWS SDK calls (Secrets Manager,
# X-Ray, etc.). Follows least-privilege; no admin or wildcard actions.
# ──────────────────────────────────────────────────────────────────────────────

resource "aws_iam_role" "task" {
  name = "ecs-task-${local.prefix}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.base_tags
}

resource "aws_iam_role_policy" "task_secrets_read" {
  name = "secrets-read"
  role = aws_iam_role.task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "secretsmanager:GetSecretValue",
        "secretsmanager:DescribeSecret",
      ]
      Resource = "arn:aws:secretsmanager:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:secret:${local.prefix}/*"
    }]
  })
}

resource "aws_iam_role_policy" "task_xray" {
  count = var.enable_xray ? 1 : 0
  name  = "xray-write"
  role  = aws_iam_role.task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "xray:PutTraceSegments",
        "xray:PutTelemetryRecords",
        "xray:GetSamplingRules",
        "xray:GetSamplingTargets",
        "xray:GetSamplingStatisticSummaries",
      ]
      Resource = "*"
    }]
  })
}

# ──────────────────────────────────────────────────────────────────────────────
# ECS Cluster
# ──────────────────────────────────────────────────────────────────────────────

resource "aws_ecs_cluster" "this" {
  name = local.prefix

  setting {
    name  = "containerInsights"
    value = var.enable_container_insights ? "enabled" : "disabled"
  }

  tags = local.base_tags
}

resource "aws_ecs_cluster_capacity_providers" "this" {
  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = ["FARGATE", "FARGATE_SPOT"]

  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
    base              = 1
  }
}

# ──────────────────────────────────────────────────────────────────────────────
# ECS Task Definition
# ──────────────────────────────────────────────────────────────────────────────

locals {
  # X-Ray daemon sidecar — added to the task when enable_xray is true.
  # The daemon listens on localhost:2000 (UDP) within the awsvpc task network.
  xray_container = var.enable_xray ? [{
    name      = "xray-daemon"
    image     = "public.ecr.aws/xray/aws-xray-daemon:latest"
    essential = false
    cpu       = 32
    memory    = 64
    portMappings = [{
      containerPort = 2000
      protocol      = "udp"
    }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = "${var.log_group_name}/xray"
        "awslogs-region"        = data.aws_region.current.name
        "awslogs-stream-prefix" = "xray"
      }
    }
  }] : []

  # TLS proxy sidecar — the ALB's only target. Terminates the backend hop with
  # a self-signed certificate Traefik generates at startup (the ALB does not
  # validate target certificates) and forwards to the app over localhost.
  # Forwarded headers are trusted from the VPC only, and header names that
  # alias another (e.g. X_Amzn_Oidc_Data) are dropped so they cannot spoof the
  # ALB's identity headers.
  tls_proxy_name   = "tls-proxy"
  tls_proxy_cpu    = 64
  tls_proxy_memory = 128
  tls_proxy_routes = {
    http = {
      routers = {
        app = {
          entryPoints = ["https"]
          rule        = "PathPrefix(`/`)"
          tls         = {}
          service     = "app"
        }
      }
      services = {
        app = {
          loadBalancer = { servers = [{ url = "http://127.0.0.1:${var.container_port}" }] }
        }
      }
    }
  }

  tls_proxy_container = [{
    name       = local.tls_proxy_name
    image      = "public.ecr.aws/docker/library/traefik:latest"
    essential  = true
    cpu        = local.tls_proxy_cpu
    memory     = local.tls_proxy_memory
    entryPoint = ["/bin/sh", "-c"]
    command = [join(" ", [
      "printf '%s' \"$TRAEFIK_ROUTES\" > /tmp/routes.yml &&",
      "exec traefik",
      "--global.checkNewVersion=false",
      "--global.sendAnonymousUsage=false",
      "--log.level=WARN",
      "--entryPoints.https.address=:${var.tls_proxy_port}",
      "--entryPoints.https.forwardedHeaders.trustedIPs=${data.aws_vpc.this.cidr_block}",
      "--entryPoints.https.http.aliasHeadersStrategy=delete",
      "--providers.file.filename=/tmp/routes.yml",
    ])]
    portMappings = [{
      containerPort = var.tls_proxy_port
      protocol      = "tcp"
    }]
    environment = [{ name = "TRAEFIK_ROUTES", value = jsonencode(local.tls_proxy_routes) }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = var.log_group_name
        "awslogs-region"        = data.aws_region.current.name
        "awslogs-stream-prefix" = local.tls_proxy_name
      }
    }
  }]

  # The app container stays first: the deploy pipeline swaps its image by position.
  app_container = [merge({
    name      = var.name
    image     = var.container_image
    essential = true
    cpu       = var.task_cpu - local.tls_proxy_cpu - (var.enable_xray ? 32 : 0)
    memory    = var.task_memory - local.tls_proxy_memory - (var.enable_xray ? 64 : 0)
    portMappings = [{
      containerPort = var.container_port
      protocol      = "tcp"
    }]
    # Base env vars plus, when the X-Ray sidecar is enabled, the daemon
    # address within the task (awsvpc: localhost).
    environment = concat(
      [for k, v in local.container_env : { name = k, value = v }],
      var.enable_xray ? [{ name = "AWS_XRAY_DAEMON_ADDRESS", value = "localhost:2000" }] : [],
    )
    secrets = local.container_secrets
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = var.log_group_name
        "awslogs-region"        = data.aws_region.current.name
        "awslogs-stream-prefix" = "ecs"
      }
    }
    }, var.registry_credentials_secret_arn != "" ? {
    repositoryCredentials = { credentialsParameter = var.registry_credentials_secret_arn }
  } : {})]
}

resource "aws_ecs_task_definition" "this" {
  family                   = local.prefix
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = tostring(var.task_cpu)
  memory                   = tostring(var.task_memory)
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode(concat(local.app_container, local.tls_proxy_container, local.xray_container))

  tags = local.base_tags

  lifecycle {
    precondition {
      condition     = var.tls_proxy_port != var.container_port
      error_message = "tls_proxy_port must differ from container_port: the TLS proxy and the app share the task's network namespace."
    }
  }
}

# ──────────────────────────────────────────────────────────────────────────────
# Application Load Balancer
# ──────────────────────────────────────────────────────────────────────────────

resource "aws_lb" "this" {
  # checkov:skip=CKV_AWS_91: ALB access logs require a dedicated S3 bucket; logging is covered by CloudWatch and out of scope for this workshop template.
  # checkov:skip=CKV2_AWS_28: WAF integration is out of scope for this workshop template.
  name               = "alb-${local.prefix}"
  internal           = var.alb_internal
  load_balancer_type = "application"
  security_groups    = [var.alb_sg_id]
  subnets            = var.alb_subnet_ids

  drop_invalid_header_fields = true

  tags = local.base_tags
}

# Target groups point at the TLS proxy sidecar: the ALB re-encrypts to HTTPS.
# Blue target group (primary; always created)
resource "aws_lb_target_group" "blue" {
  name_prefix = "tgb-"
  port        = var.tls_proxy_port
  protocol    = "HTTPS"
  vpc_id      = var.vpc_id
  target_type = "ip"

  health_check {
    enabled             = true
    path                = var.health_check_path
    protocol            = "HTTPS"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
    matcher             = "200-299"
  }

  tags = local.base_tags
}

# Green target group (CodeDeploy blue/green only)
resource "aws_lb_target_group" "green" {
  count = local.create_green_tg ? 1 : 0

  name_prefix = "tgg-"
  port        = var.tls_proxy_port
  protocol    = "HTTPS"
  vpc_id      = var.vpc_id
  target_type = "ip"

  health_check {
    enabled             = true
    path                = var.health_check_path
    protocol            = "HTTPS"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
    matcher             = "200-299"
  }

  tags = local.base_tags
}

# ──────────────────────────────────────────────────────────────────────────────
# Authentication — Cognito user pool used by the ALB authenticate action
# ──────────────────────────────────────────────────────────────────────────────

resource "aws_cognito_user_pool" "this" {
  count = local.create_auth ? 1 : 0

  name                = "auth-${local.prefix}"
  deletion_protection = "INACTIVE"
  mfa_configuration   = "OFF"

  # Users are created by the template or an administrator, never by self sign-up
  admin_create_user_config {
    allow_admin_create_user_only = true
  }

  # Sign in with username or email; invited users receive their temporary
  # password by email
  alias_attributes         = ["email"]
  auto_verified_attributes = ["email"]

  username_configuration {
    case_sensitive = false
  }

  # Optional so the test user (no mailbox) can exist alongside invited users
  schema {
    name                = "email"
    attribute_data_type = "String"
    required            = false
    mutable             = true

    string_attribute_constraints {
      min_length = 0
      max_length = 2048
    }
  }

  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }

  password_policy {
    minimum_length                   = 12
    require_lowercase                = true
    require_uppercase                = true
    require_numbers                  = true
    require_symbols                  = true
    temporary_password_validity_days = 7
  }

  lifecycle {
    precondition {
      condition     = local.create_https_listener && var.app_fqdn != ""
      error_message = "enable_auth requires enable_https = true and a non-empty app_fqdn: the ALB authenticate action exists only on HTTPS listeners and needs the app hostname for the callback URL."
    }
  }

  tags = local.base_tags
}

# Hosted sign-in page; the prefix must be unique per region
resource "aws_cognito_user_pool_domain" "this" {
  count = local.create_auth ? 1 : 0

  domain       = "${local.prefix}-${substr(md5(data.aws_caller_identity.current.account_id), 0, 8)}"
  user_pool_id = aws_cognito_user_pool.this[0].id
}

# App client for the ALB: code grant with a client secret, callback on the
# ALB's fixed /oauth2/idpresponse path
resource "aws_cognito_user_pool_client" "alb" {
  count = local.create_auth ? 1 : 0

  name         = "alb-${local.prefix}"
  user_pool_id = aws_cognito_user_pool.this[0].id

  generate_secret                      = true
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = ["COGNITO"]
  callback_urls                        = ["https://${lower(var.app_fqdn)}/oauth2/idpresponse"]
  logout_urls                          = ["https://${lower(var.app_fqdn)}"]
  prevent_user_existence_errors        = "ENABLED"
}

# Non-interactive test user: generated permanent password, readable only from
# Secrets Manager (outside the prefix the task role can read)
resource "random_password" "default_user" {
  count = local.create_auth && var.auth_default_user != "" ? 1 : 0

  length           = 24
  min_lower        = 1
  min_upper        = 1
  min_numeric      = 1
  min_special      = 1
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "aws_cognito_user" "default" {
  count = local.create_auth && var.auth_default_user != "" ? 1 : 0

  user_pool_id = aws_cognito_user_pool.this[0].id
  username     = var.auth_default_user
  password     = random_password.default_user[0].result
  enabled      = true
}

resource "aws_secretsmanager_secret" "default_user" {
  # checkov:skip=CKV_AWS_149: KMS CMK for secret encryption is out of scope for this workshop template; AWS-managed key is used.
  count = local.create_auth && var.auth_default_user != "" ? 1 : 0

  name                    = "auth/${local.prefix}/${var.auth_default_user}"
  description             = "Sign-in credentials of the ${var.auth_default_user} test user for ${local.prefix}"
  recovery_window_in_days = 0

  tags = local.base_tags
}

resource "aws_secretsmanager_secret_version" "default_user" {
  count = local.create_auth && var.auth_default_user != "" ? 1 : 0

  secret_id = aws_secretsmanager_secret.default_user[0].id
  secret_string = jsonencode({
    username = var.auth_default_user
    password = random_password.default_user[0].result
  })
}

# HTTPS listener (when certificate_arn is provided)
resource "aws_lb_listener" "https" {
  count = local.create_https_listener ? 1 : 0

  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = var.ssl_policy
  certificate_arn   = var.certificate_arn

  dynamic "default_action" {
    for_each = local.create_auth ? [1] : []
    content {
      type  = "authenticate-cognito"
      order = 1

      authenticate_cognito {
        user_pool_arn              = aws_cognito_user_pool.this[0].arn
        user_pool_client_id        = aws_cognito_user_pool_client.alb[0].id
        user_pool_domain           = aws_cognito_user_pool_domain.this[0].domain
        scope                      = "openid"
        session_timeout            = var.auth_session_timeout
        on_unauthenticated_request = "authenticate"
      }
    }
  }

  default_action {
    type             = "forward"
    order            = local.create_auth ? 2 : null
    target_group_arn = aws_lb_target_group.blue.arn
  }

  tags = local.base_tags

  lifecycle {
    # CodeDeploy shifts traffic by modifying listener rules; ignore drift
    ignore_changes = [default_action]
  }

  # CodeDeploy points the listener at the green target group after a
  # deployment; the explicit edge keeps destroy order listener -> target groups
  depends_on = [aws_lb_target_group.blue, aws_lb_target_group.green]
}

# HTTP listener: redirect to HTTPS when cert is present, forward directly otherwise (dev HTTP-only)
resource "aws_lb_listener" "http" {
  # checkov:skip=CKV_AWS_103: HTTP listener is for redirect-to-HTTPS only; TLS cannot apply to an HTTP redirect listener.
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  dynamic "default_action" {
    for_each = local.create_https_listener ? [1] : []
    content {
      type = "redirect"
      redirect {
        port        = "443"
        protocol    = "HTTPS"
        status_code = "HTTP_301"
      }
    }
  }

  dynamic "default_action" {
    for_each = local.create_https_listener ? [] : [1]
    content {
      type             = "forward"
      target_group_arn = aws_lb_target_group.blue.arn
    }
  }

  tags = local.base_tags

  lifecycle {
    ignore_changes = [default_action]
  }

  depends_on = [aws_lb_target_group.blue, aws_lb_target_group.green]
}

# ──────────────────────────────────────────────────────────────────────────────
# ECS Service
# ──────────────────────────────────────────────────────────────────────────────

resource "aws_ecs_service" "this" {
  name            = local.prefix
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.desired_count
  launch_type     = "FARGATE"

  deployment_controller {
    type = var.enable_blue_green ? "CODE_DEPLOY" : "ECS"
  }

  network_configuration {
    subnets          = var.app_subnet_ids
    security_groups  = [var.app_sg_id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.blue.arn
    container_name   = local.tls_proxy_name
    container_port   = var.tls_proxy_port
  }

  health_check_grace_period_seconds = var.health_check_grace_period_seconds

  lifecycle {
    # CodeDeploy owns task_definition and load_balancer after initial deployment
    ignore_changes = [task_definition, load_balancer, desired_count]
  }

  depends_on = [
    aws_lb_listener.https,
    aws_lb_listener.http,
    aws_iam_role_policy_attachment.task_execution_managed,
  ]

  tags = local.base_tags
}

# ──────────────────────────────────────────────────────────────────────────────
# Application Auto Scaling
# ──────────────────────────────────────────────────────────────────────────────

resource "aws_appautoscaling_target" "this" {
  count = var.enable_autoscaling ? 1 : 0

  max_capacity       = var.autoscale_max_count
  min_capacity       = var.autoscale_min_count
  resource_id        = "service/${aws_ecs_cluster.this.name}/${aws_ecs_service.this.name}"
  scalable_dimension = "ecs:service:DesiredCount"
  service_namespace  = "ecs"
}

resource "aws_appautoscaling_policy" "cpu" {
  count = var.enable_autoscaling ? 1 : 0

  name               = "${local.prefix}-cpu-scaling"
  policy_type        = "TargetTrackingScaling"
  resource_id        = aws_appautoscaling_target.this[0].resource_id
  scalable_dimension = aws_appautoscaling_target.this[0].scalable_dimension
  service_namespace  = aws_appautoscaling_target.this[0].service_namespace

  target_tracking_scaling_policy_configuration {
    target_value       = var.autoscale_cpu_target
    scale_in_cooldown  = 300
    scale_out_cooldown = 60

    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }
  }
}

resource "aws_appautoscaling_policy" "memory" {
  count = var.enable_autoscaling ? 1 : 0

  name               = "${local.prefix}-memory-scaling"
  policy_type        = "TargetTrackingScaling"
  resource_id        = aws_appautoscaling_target.this[0].resource_id
  scalable_dimension = aws_appautoscaling_target.this[0].scalable_dimension
  service_namespace  = aws_appautoscaling_target.this[0].service_namespace

  target_tracking_scaling_policy_configuration {
    target_value       = var.autoscale_memory_target
    scale_in_cooldown  = 300
    scale_out_cooldown = 60

    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageMemoryUtilization"
    }
  }
}

# ──────────────────────────────────────────────────────────────────────────────
# CodeDeploy Blue/Green
# ──────────────────────────────────────────────────────────────────────────────

resource "aws_iam_role" "codedeploy" {
  count = var.enable_blue_green ? 1 : 0
  name  = "role-codedeploy-${local.prefix}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codedeploy.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.base_tags
}

resource "aws_iam_role_policy_attachment" "codedeploy" {
  count      = var.enable_blue_green ? 1 : 0
  role       = aws_iam_role.codedeploy[0].name
  policy_arn = "arn:aws:iam::aws:policy/AWSCodeDeployRoleForECS"
}

# ELB requires this on the principal that modifies a listener carrying an
# authenticate-cognito action; the managed policy above does not include it
resource "aws_iam_role_policy" "codedeploy_auth" {
  count = var.enable_blue_green && local.create_auth ? 1 : 0
  name  = "cognito-listener-auth"
  role  = aws_iam_role.codedeploy[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "cognito-idp:DescribeUserPoolClient"
      Resource = aws_cognito_user_pool.this[0].arn
    }]
  })
}

resource "aws_codedeploy_app" "this" {
  count            = var.enable_blue_green ? 1 : 0
  name             = "cd-${local.prefix}"
  compute_platform = "ECS"

  tags = local.base_tags
}

resource "aws_codedeploy_deployment_group" "this" {
  count                  = var.enable_blue_green ? 1 : 0
  app_name               = aws_codedeploy_app.this[0].name
  deployment_group_name  = "${local.prefix}-dg"
  service_role_arn       = aws_iam_role.codedeploy[0].arn
  deployment_config_name = var.codedeploy_deployment_config

  auto_rollback_configuration {
    enabled = true
    events  = ["DEPLOYMENT_FAILURE"]
  }

  blue_green_deployment_config {
    deployment_ready_option {
      action_on_timeout = "CONTINUE_DEPLOYMENT"
    }
    terminate_blue_instances_on_deployment_success {
      action                           = "TERMINATE"
      termination_wait_time_in_minutes = 5
    }
  }

  deployment_style {
    deployment_option = "WITH_TRAFFIC_CONTROL"
    deployment_type   = "BLUE_GREEN"
  }

  ecs_service {
    cluster_name = aws_ecs_cluster.this.name
    service_name = aws_ecs_service.this.name
  }

  load_balancer_info {
    target_group_pair_info {
      prod_traffic_route {
        listener_arns = local.create_https_listener ? [aws_lb_listener.https[0].arn] : [aws_lb_listener.http.arn]
      }
      target_group {
        name = aws_lb_target_group.blue.name
      }
      target_group {
        name = aws_lb_target_group.green[0].name
      }
    }
  }

  tags = local.base_tags
}
