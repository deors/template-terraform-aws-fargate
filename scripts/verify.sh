#!/usr/bin/env bash
# verify.sh
# Canonical post-apply verification for this infrastructure template.
#
# Asserts that the deployed ECS Fargate stack matches the per-environment
# expectations encoded by this template's terraform/environments/<env>.
# The platform-eng orchestrator checks out the provisioned infrastructure repo
# and invokes this script at its canonical path (scripts/verify.sh) after
# `terraform apply`. Keeping the verification logic here — next to the
# Terraform that defines those expectations — means every infra template owns
# and governs its own assertions, so the orchestrator stays template-agnostic.
#
# Required env:
#   APP_NAME     application name, used as the resource name prefix
#   ENVIRONMENT  one of: dev, staging, prod
#   AWS_REGION   region the stack was applied to. Required by design, with no
#                fallback to AWS_DEFAULT_REGION or the ambient profile region:
#                nearly every AWS API this script calls is regional, so an
#                implicit region silently returns "no such resource" for a stack
#                that is deployed and healthy in another region. The same
#                reasoning makes terraform's own aws_region variable a required
#                input with no default.
#
# Optional env:
#   MAIN_DOMAIN            root domain in Route 53. When set, adds ACM
#                          certificate, Route 53 record and end-to-end HTTPS
#                          checks. The HTTPS reachability check additionally
#                          requires an internet-facing ALB, so it runs for dev
#                          only — staging and prod are internal by design.
#   GITHUB_STEP_SUMMARY    appended with a markdown summary when set
#   VERIFY_SUMMARY_FILE    machine-readable summary path (default /tmp/verify-summary.txt)
#
# Exit codes:
#   0  every check passed
#   1  checks ran, at least one failed
#   2  invalid invocation — a required variable is missing or ENVIRONMENT is not
#      one of dev/staging/prod. No checks ran.
#
# All three exits write the summary file and, when GITHUB_STEP_SUMMARY is set,
# the markdown summary — including exit 2. A caller can therefore always parse
# the summary file and never has to distinguish "failed" from "never started".
#
# Assertions read control-plane state point-in-time. The one exception: values
# that converge in the minutes after apply (task counts, target health) get a
# BOUNDED wait first, and an expired wait still fails the run. Everything else
# stays unretried so a genuine misconfiguration fails immediately.

set -uo pipefail   # no -e: collect all failures, then exit at the end

VALID_ENVIRONMENTS="dev staging prod"

PASSES=()
FAILURES=()

pass()  { PASSES+=("$1"); echo "  ✓ $1"; }
fail()  { FAILURES+=("$1"); echo "  ✗ $1"; }

assert_eq() {
  if [[ "$2" == "$3" ]]; then pass "$1 = $2"
  else fail "$1: expected '$3', got '$2'"; fi
}

assert_ge() {
  # The numeric guard is load-bearing, not cosmetic: under set -u on bash 3.2,
  # a non-numeric actual value — e.g. the literal "None" the AWS CLI prints for
  # null --output text results — is treated as an unset variable name inside
  # [[ -ge ]] and aborts the entire script before emit_summary runs, breaking
  # the "summary is always written" contract. Rejecting it as a check failure
  # keeps the run alive and reports the bad value instead.
  if [[ "$2" =~ ^[0-9]+$ ]] && [[ "$2" -ge "$3" ]]; then pass "$1 = $2 (≥ $3)"
  else fail "$1: expected ≥ $3, got '$2'"; fi
}

assert_not_empty() {
  if [[ -n "$2" && "$2" != "null" && "$2" != "None" && "$2" != "missing" ]]; then pass "$1 = $2"
  else fail "$1: expected non-empty value, got '$2'"; fi
}

assert_one_of() {
  # $1 = label, $2 = actual, $3... = allowed values
  local label="$1" actual="$2"
  shift 2
  local allowed
  for allowed in "$@"; do
    if [[ "$actual" == "$allowed" ]]; then pass "$label = $actual"; return; fi
  done
  fail "$label: '$actual' is not approved (expected one of: $*)"
}

# TLS 1.3-only ALB policies. MUST stay in sync with the ssl_policy validation in
# terraform/modules/webapp/variables.tf — that block stops a weak policy being
# planned, this list catches one that is already deployed (drift, a console edit,
# or a stack applied before the baseline was enforced). Every other policy —
# including the ELBSecurityPolicy-TLS13-1-2-*, -TLS13-1-1-* and -TLS13-1-0-*
# variants, whose TLS13 prefix is misleading — permits TLS 1.2 or older.
APPROVED_SSL_POLICIES=(
  "ELBSecurityPolicy-TLS13-1-3-2021-06"
  "ELBSecurityPolicy-TLS13-1-3-FIPS-2023-04"
  "ELBSecurityPolicy-TLS13-1-3-RFC9151-FIPS-2023-07"
  "ELBSecurityPolicy-TLS13-1-3-PQ-2025-09"
  "ELBSecurityPolicy-TLS13-1-3-FIPS-PQ-2025-09"
)

# ── Summary emission ──────────────────────────────────────────────────────────
# Every exit path routes through here, so a caller can parse the same two
# artefacts (the step summary and the summary file) regardless of whether the run
# passed, failed its checks, or was invoked incorrectly. Array expansions are
# guarded by a length test because bash 3.2 — still the default on macOS — treats
# "${empty[@]}" as an unbound variable under `set -u`.
emit_summary() {
  local app="${APP_NAME:-(unset)}"
  local env="${ENVIRONMENT:-(unset)}"

  {
    echo "## Verify · \`$app\` / \`$env\`"
    echo ""
    echo "**Passed:** ${#PASSES[@]} · **Failed:** ${#FAILURES[@]}"
    echo ""
    if [[ ${#FAILURES[@]} -gt 0 ]]; then
      echo "### Failures"
      printf -- '- %s\n' "${FAILURES[@]}"
      echo ""
    fi
    echo "<details><summary>All checks</summary>"
    echo ""
    [[ ${#PASSES[@]}   -gt 0 ]] && printf -- '- ✓ %s\n' "${PASSES[@]}"
    [[ ${#FAILURES[@]} -gt 0 ]] && printf -- '- ✗ %s\n' "${FAILURES[@]}"
    echo ""
    echo "</details>"
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

  {
    echo "environment=${env}"
    echo "passed=${#PASSES[@]}"
    echo "failed=${#FAILURES[@]}"
  } > "${VERIFY_SUMMARY_FILE:-/tmp/verify-summary.txt}"
}

# ── Input validation ──────────────────────────────────────────────────────────
# All four inputs are validated here, before the first AWS call. Every problem is
# collected and reported together rather than aborting on the first one, and the
# failure path is the same one check failures take — summary always written, so
# the caller never has to special-case "the script died before producing output".
require_env() {
  # $1 = variable name, $2 = what it is, for the error message
  if [[ -z "${!1:-}" ]]; then
    FAILURES+=("$1 is required — $2")
    echo "  ✗ $1 is required — $2" >&2
  fi
}

require_env APP_NAME    "application name, used as the resource name prefix"
require_env ENVIRONMENT "one of: ${VALID_ENVIRONMENTS// /, }"
require_env AWS_REGION  "region the stack was applied to; must match the region used for tofu apply"

# MAIN_DOMAIN is the one optional input: absent means the certificate, DNS and
# HTTPS reachability groups are skipped, which is a valid HTTP-only deployment.
MAIN_DOMAIN="${MAIN_DOMAIN:-}"

if [[ -n "${ENVIRONMENT:-}" && " ${VALID_ENVIRONMENTS} " != *" ${ENVIRONMENT} "* ]]; then
  FAILURES+=("ENVIRONMENT must be one of: ${VALID_ENVIRONMENTS// /, } — got '${ENVIRONMENT}'")
  echo "  ✗ ENVIRONMENT must be one of: ${VALID_ENVIRONMENTS// /, } — got '${ENVIRONMENT}'" >&2
fi

if [[ ${#FAILURES[@]} -gt 0 ]]; then
  emit_summary
  echo >&2
  echo "INVALID INVOCATION: ${#FAILURES[@]} problem(s); no checks were run." >&2
  exit 2
fi

PREFIX="${APP_NAME}-${ENVIRONMENT}"
CLUSTER="${PREFIX}"
SERVICE="${PREFIX}"
ALB_NAME="alb-${PREFIX}"
LOG_GROUP="/ecs/${PREFIX}"

# Backend TLS: the ALB targets this sidecar over HTTPS, never the app directly.
# MUST match tls_proxy_name / tls_proxy_port in terraform.
TLS_PROXY_CONTAINER="tls-proxy"
TLS_PROXY_PORT=8443

# ── Per-environment expectations ──────────────────────────────────────────────
case "$ENVIRONMENT" in
  dev)
    EXPECTED_CPU=256; EXPECTED_MEMORY=512
    EXPECTED_MIN_TASKS=1; EXPECTED_DESIRED=1
    EXPECTED_AUTOSCALING=false; EXPECTED_BLUE_GREEN=false
    EXPECTED_LOG_RETENTION=30; EXPECTED_ALB_SCHEME="internet-facing"
    EXPECTED_XRAY_RATE=1.0; EXPECTED_AUTH_USER="developer" ;;
  staging)
    EXPECTED_CPU=512; EXPECTED_MEMORY=1024
    EXPECTED_MIN_TASKS=1; EXPECTED_DESIRED=1
    EXPECTED_AUTOSCALING=true; EXPECTED_BLUE_GREEN=true
    EXPECTED_LOG_RETENTION=60; EXPECTED_ALB_SCHEME="internal"
    EXPECTED_XRAY_RATE=0.10; EXPECTED_AUTH_USER="reviewer" ;;
  prod)
    EXPECTED_CPU=1024; EXPECTED_MEMORY=2048
    EXPECTED_MIN_TASKS=3; EXPECTED_DESIRED=3
    EXPECTED_AUTOSCALING=true; EXPECTED_BLUE_GREEN=true
    EXPECTED_LOG_RETENTION=90; EXPECTED_ALB_SCHEME="internal"
    EXPECTED_XRAY_RATE=0.01; EXPECTED_AUTH_USER="demo" ;;
  *)
    # Unreachable — ENVIRONMENT is validated above. Kept so that adding a value
    # to VALID_ENVIRONMENTS without adding its expectations here fails loudly,
    # and through the same reporting path as every other exit.
    FAILURES+=("ENVIRONMENT '$ENVIRONMENT' is accepted but has no expectation set")
    emit_summary
    echo "INVALID INVOCATION: no expectation set for '$ENVIRONMENT'." >&2
    exit 2 ;;
esac

echo "Verifying $APP_NAME / $ENVIRONMENT"
echo "  Cluster: $CLUSTER  Service: $SERVICE  ALB: $ALB_NAME"

# ── ECS Cluster ───────────────────────────────────────────────────────────────
echo "::group::ECS Cluster"
CLUSTER_JSON=$(aws ecs describe-clusters --region "$AWS_REGION" --clusters "$CLUSTER" --include SETTINGS --query 'clusters[0]' --output json 2>/dev/null || echo '{}')
CLUSTER_STATUS=$(echo "$CLUSTER_JSON" | jq -r '.status // "missing"')
assert_eq "Cluster status" "$CLUSTER_STATUS" "ACTIVE"
# ECS soft-deletes clusters: a destroyed cluster is still returned, with status
# INACTIVE and its settings intact. Without this gate, Container Insights passes
# against a stack that no longer exists.
if [[ "$CLUSTER_STATUS" == "ACTIVE" ]]; then
  INSIGHTS=$(echo "$CLUSTER_JSON" | jq -r '(.settings // [] | map(select(.name=="containerInsights")) | .[0].value) // "disabled"' 2>/dev/null || echo "disabled")
  assert_eq "Container Insights" "$INSIGHTS" "enabled"
fi
echo "::endgroup::"

# ── ECS Service ───────────────────────────────────────────────────────────────
echo "::group::ECS Service"
SVC_JSON=$(aws ecs describe-services --region "$AWS_REGION" --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0]' --output json 2>/dev/null || echo '{}')
SVC_STATUS=$(echo "$SVC_JSON" | jq -r '.status // "missing"')
assert_eq "Service status" "$SVC_STATUS" "ACTIVE"
# Same soft-delete behaviour as the cluster: a destroyed service is returned with
# status INACTIVE but still reports launchType FARGATE, so that assertion would
# pass on a torn-down stack.
if [[ "$SVC_STATUS" == "ACTIVE" ]]; then
  # Task counts converge after the first apply (ENI provisioning, image pull,
  # ALB health checks, grace period). Bounded wait: 15s × 40 attempts, max 10
  # minutes. On timeout, fall through — the assertions below then report the
  # actual counts and the rest of the script still runs.
  CONTROLLER=$(echo "$SVC_JSON" | jq -r '.deploymentController.type // "ECS"')
  if [[ "$CONTROLLER" == "CODE_DEPLOY" ]]; then
    # CodeDeploy-controlled services report task sets, not deployments, and
    # the services-stable waiter evaluates length(deployments) — a JMESPath
    # type error on null, so it exits at once instead of polling. Poll the
    # primary task set instead.
    echo "  … waiting for first-deploy convergence (primary task set STEADY_STATE, max 10m)"
    STABLE=false
    for ((ATTEMPT = 1; ATTEMPT <= 40; ATTEMPT++)); do
      SVC_JSON=$(aws ecs describe-services --region "$AWS_REGION" --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0]' --output json 2>/dev/null || echo '{}')
      STABILITY=$(echo "$SVC_JSON" | jq -r '[.taskSets[]? | select(.status=="PRIMARY")][0].stabilityStatus // "missing"')
      RUNNING=$(echo "$SVC_JSON" | jq -r '.runningCount // 0')
      DESIRED=$(echo "$SVC_JSON" | jq -r '.desiredCount // 0')
      if [[ "$STABILITY" == "STEADY_STATE" && "$RUNNING" =~ ^[0-9]+$ && "$RUNNING" -ge "$DESIRED" ]]; then
        STABLE=true; break
      fi
      [[ "$ATTEMPT" -lt 40 ]] && sleep 15
    done
    if [[ "$STABLE" != true ]]; then
      echo "  ! primary task set not steady after 10m (stability=$STABILITY, running=$RUNNING/$DESIRED) — asserting on current counts"
    fi
  else
    echo "  … waiting for first-deploy convergence (ecs wait services-stable, max 10m)"
    if ! WAIT_ERR=$(aws ecs wait services-stable --region "$AWS_REGION" \
        --cluster "$CLUSTER" --services "$SERVICE" 2>&1 >/dev/null); then
      echo "  ! services-stable wait exited: ${WAIT_ERR:-no reason given} — asserting on current counts"
    fi
  fi
  SVC_JSON=$(aws ecs describe-services --region "$AWS_REGION" --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0]' --output json 2>/dev/null || echo '{}')
  RUNNING=$(echo "$SVC_JSON" | jq -r '.runningCount // 0')
  assert_ge "Running tasks" "$RUNNING" "$EXPECTED_MIN_TASKS"
  DESIRED=$(echo "$SVC_JSON" | jq -r '.desiredCount // 0')
  assert_ge "Desired tasks" "$DESIRED" "$EXPECTED_DESIRED"
  LAUNCH_TYPE=$(echo "$SVC_JSON" | jq -r '.launchType // "missing"')
  assert_eq "Launch type" "$LAUNCH_TYPE" "FARGATE"
  assert_eq "Load-balanced container" \
    "$(echo "$SVC_JSON" | jq -r '.loadBalancers[0] | if . == null then "missing" else "\(.containerName):\(.containerPort)" end')" \
    "${TLS_PROXY_CONTAINER}:${TLS_PROXY_PORT}"
fi
echo "::endgroup::"

# ── Task Definition ───────────────────────────────────────────────────────────
echo "::group::Task Definition"
# Gated on the service being live, not merely on a task-definition ARN being
# present. A deregistered revision stays readable indefinitely and keeps every
# attribute, so a destroyed stack would pass all five assertions below.
#
# The two role assertions check the ARNs recorded in the task definition, which
# is not evidence those roles still exist — the IAM group asserts that separately.
TASK_DEF_ARN=$(echo "$SVC_JSON" | jq -r '.taskDefinition // "missing"')
if [[ "$SVC_STATUS" == "ACTIVE" && "$TASK_DEF_ARN" != "missing" ]]; then
  TASK_JSON=$(aws ecs describe-task-definition --region "$AWS_REGION" --task-definition "$TASK_DEF_ARN" --query 'taskDefinition' --output json 2>/dev/null || echo '{}')
  TASK_CPU=$(echo "$TASK_JSON" | jq -r '.cpu // "0"')
  assert_eq "Task CPU" "$TASK_CPU" "$EXPECTED_CPU"
  TASK_MEM=$(echo "$TASK_JSON" | jq -r '.memory // "0"')
  assert_eq "Task memory" "$TASK_MEM" "$EXPECTED_MEMORY"
  NETWORK_MODE=$(echo "$TASK_JSON" | jq -r '.networkMode // "missing"')
  assert_eq "Network mode" "$NETWORK_MODE" "awsvpc"
  TASK_ROLE=$(echo "$TASK_JSON" | jq -r '.taskRoleArn // ""')
  assert_not_empty "Task role ARN" "$TASK_ROLE"
  EXEC_ROLE=$(echo "$TASK_JSON" | jq -r '.executionRoleArn // ""')
  assert_not_empty "Execution role ARN" "$EXEC_ROLE"
  # The deploy pipeline replaces the first container's image: it must be the app.
  assert_eq "First container" "$(echo "$TASK_JSON" | jq -r '.containerDefinitions[0].name // "missing"')" "$APP_NAME"
  assert_eq "TLS proxy container" \
    "$(echo "$TASK_JSON" | jq -r --arg n "$TLS_PROXY_CONTAINER" '[.containerDefinitions[]? | select(.name == $n)][0] | if . == null then "missing" else "essential=\(.essential) port=\(.portMappings[0].containerPort)" end')" \
    "essential=true port=${TLS_PROXY_PORT}"
fi
echo "::endgroup::"

# ── Application Load Balancer ─────────────────────────────────────────────────
echo "::group::ALB"
ALB_JSON=$(aws elbv2 describe-load-balancers --region "$AWS_REGION" --names "$ALB_NAME" --query 'LoadBalancers[0]' --output json 2>/dev/null || echo '{}')
ALB_STATE=$(echo "$ALB_JSON" | jq -r '.State.Code // "missing"')
assert_eq "ALB state" "$ALB_STATE" "active"
ALB_SCHEME=$(echo "$ALB_JSON" | jq -r '.Scheme // "missing"')
assert_eq "ALB scheme" "$ALB_SCHEME" "$EXPECTED_ALB_SCHEME"
ALB_TYPE=$(echo "$ALB_JSON" | jq -r '.Type // "missing"')
assert_eq "ALB type" "$ALB_TYPE" "application"
echo "::endgroup::"

# ── ALB TLS policy ────────────────────────────────────────────────────────────
# The HTTPS listener is only created when a certificate was issued, which the
# webapp module gates on main_domain — so this is skipped for a valid HTTP-only
# deployment, matching how the certificate and DNS groups behave.
if [[ -n "$MAIN_DOMAIN" ]]; then
  echo "::group::ALB TLS Policy"
  ALB_ARN_FOR_TLS=$(echo "$ALB_JSON" | jq -r '.LoadBalancerArn // ""')
  if [[ -z "$ALB_ARN_FOR_TLS" || "$ALB_ARN_FOR_TLS" == "null" ]]; then
    fail "HTTPS listener TLS policy: ALB not found"
  else
    HTTPS_SSL_POLICY=$(aws elbv2 describe-listeners \
      --region "$AWS_REGION" \
      --load-balancer-arn "$ALB_ARN_FOR_TLS" \
      --query 'Listeners[?Port==`443`].SslPolicy | [0]' \
      --output text 2>/dev/null || echo "missing")
    assert_one_of "HTTPS listener TLS policy" "${HTTPS_SSL_POLICY:-missing}" "${APPROVED_SSL_POLICIES[@]}"
  fi
  echo "::endgroup::"
fi

# ── Authentication ────────────────────────────────────────────────────────────
# The authenticate action lives on the HTTPS listener, so an HTTP-only
# deployment skips this group like the TLS one.
if [[ -n "$MAIN_DOMAIN" ]]; then
  echo "::group::Authentication"
  ALB_ARN_FOR_AUTH=$(echo "$ALB_JSON" | jq -r '.LoadBalancerArn // ""')
  AUTH_JSON=$(aws elbv2 describe-listeners --region "$AWS_REGION" \
    --load-balancer-arn "$ALB_ARN_FOR_AUTH" \
    --query 'Listeners[?Port==`443`] | [0].DefaultActions[?Type==`authenticate-cognito`] | [0].AuthenticateCognitoConfig' \
    --output json 2>/dev/null || echo 'null')
  AUTH_ACTION="missing"
  [[ -n "$AUTH_JSON" && "$AUTH_JSON" != "null" ]] && AUTH_ACTION="authenticate-cognito"
  assert_eq "HTTPS listener authentication" "$AUTH_ACTION" "authenticate-cognito"
  if [[ "$AUTH_ACTION" == "authenticate-cognito" ]]; then
    ON_UNAUTH=$(echo "$AUTH_JSON" | jq -r '.OnUnauthenticatedRequest // "missing"')
    assert_eq "Unauthenticated requests" "$ON_UNAUTH" "authenticate"
    POOL_ID=$(echo "$AUTH_JSON" | jq -r '.UserPoolArn // ""' | awk -F/ '{print $NF}')
    SELF_SIGNUP_OFF=$(aws cognito-idp describe-user-pool --region "$AWS_REGION" --user-pool-id "$POOL_ID" \
      --query 'UserPool.AdminCreateUserConfig.AllowAdminCreateUserOnly' --output text 2>/dev/null || echo "missing")
    assert_eq "Self sign-up disabled" "$SELF_SIGNUP_OFF" "True"
    USER_STATUS=$(aws cognito-idp admin-get-user --region "$AWS_REGION" --user-pool-id "$POOL_ID" \
      --username "$EXPECTED_AUTH_USER" --query 'UserStatus' --output text 2>/dev/null || echo "missing")
    assert_eq "Default user ${EXPECTED_AUTH_USER}" "$USER_STATUS" "CONFIRMED"
    SECRET_NAME=$(aws secretsmanager describe-secret --region "$AWS_REGION" \
      --secret-id "auth/${PREFIX}/${EXPECTED_AUTH_USER}" --query 'Name' --output text 2>/dev/null || echo "missing")
    assert_eq "Test user credentials secret" "$SECRET_NAME" "auth/${PREFIX}/${EXPECTED_AUTH_USER}"
  fi
  echo "::endgroup::"
fi

# ── ALB Target Group health ────────────────────────────────────────────────────
echo "::group::ALB Target Group"
ALB_ARN=$(echo "$ALB_JSON" | jq -r '.LoadBalancerArn // ""')
if [[ -n "$ALB_ARN" && "$ALB_ARN" != "null" ]]; then
  # The live target group is the one the listeners forward to (blue/green
  # swaps the two on every release); fall back to the ALB's first group only
  # when no listener forwards yet.
  LISTENERS_JSON=$(aws elbv2 describe-listeners --region "$AWS_REGION" --load-balancer-arn "$ALB_ARN" --query 'Listeners' --output json 2>/dev/null || echo '[]')
  TG_ARN=$(echo "$LISTENERS_JSON" | jq -r '
    [ sort_by(if .Port == 443 then 0 else 1 end)[]
      | .DefaultActions[] | select(.Type == "forward")
      | (.ForwardConfig.TargetGroups // [{TargetGroupArn: .TargetGroupArn, Weight: 1}])[]
      | select((.Weight // 1) > 0) ]
    | sort_by(-(.Weight // 1)) | .[0].TargetGroupArn // ""')
  if [[ -z "$TG_ARN" || "$TG_ARN" == "null" ]]; then
    TG_ARN=$(aws elbv2 describe-target-groups --region "$AWS_REGION" --load-balancer-arn "$ALB_ARN" --query 'TargetGroups[0].TargetGroupArn' --output json 2>/dev/null || echo null)
    TG_ARN=$(echo "$TG_ARN" | jq -r '. // ""')
  fi
  if [[ -n "$TG_ARN" && "$TG_ARN" != "null" ]]; then
    TG_JSON=$(aws elbv2 describe-target-groups --region "$AWS_REGION" --target-group-arns "$TG_ARN" --query 'TargetGroups[0]' --output json 2>/dev/null || echo '{}')
    assert_eq "Target group protocol" "$(echo "$TG_JSON" | jq -r '"\(.Protocol // "missing"):\(.Port // "missing")"')" "HTTPS:${TLS_PROXY_PORT}"
    assert_eq "Target group health check protocol" "$(echo "$TG_JSON" | jq -r '.HealthCheckProtocol // "missing"')" "HTTPS"
    # Target registration can lag service stability; bounded retry, then
    # assert on the final value.
    HEALTHY=0
    for ATTEMPT in 1 2 3 4 5 6 7 8; do
      HEALTH_JSON=$(aws elbv2 describe-target-health --region "$AWS_REGION" --target-group-arn "$TG_ARN" --query 'TargetHealthDescriptions' --output json 2>/dev/null || echo '[]')
      HEALTHY=$(echo "$HEALTH_JSON" | jq '[.[] | select(.TargetHealth.State=="healthy")] | length')
      [[ "$HEALTHY" =~ ^[0-9]+$ ]] && [[ "$HEALTHY" -ge "$EXPECTED_MIN_TASKS" ]] && break
      [[ "$ATTEMPT" -lt 8 ]] && sleep 15
    done
    assert_ge "Healthy targets" "$HEALTHY" "$EXPECTED_MIN_TASKS"
  else
    fail "ALB target group ARN: not found"
  fi
fi
echo "::endgroup::"

# ── Auto Scaling ──────────────────────────────────────────────────────────────
echo "::group::Auto Scaling"
if [[ "$EXPECTED_AUTOSCALING" == "true" ]]; then
  SCALING_JSON=$(aws application-autoscaling describe-scalable-targets \
    --region "$AWS_REGION" \
    --service-namespace ecs \
    --query "ScalableTargets[?ResourceId=='service/${CLUSTER}/${SERVICE}'] | [0]" \
    --output json 2>/dev/null || echo '{}')
  SCALING_RESOURCE=$(echo "$SCALING_JSON" | jq -r '.ResourceId // "missing"')
  assert_not_empty "Autoscaling target" "$SCALING_RESOURCE"
  MIN_CAP=$(echo "$SCALING_JSON" | jq -r '.MinCapacity // 0')
  assert_ge "Autoscaling min capacity" "$MIN_CAP" "$EXPECTED_MIN_TASKS"
  POLICY_COUNT=$(aws application-autoscaling describe-scaling-policies \
    --region "$AWS_REGION" \
    --service-namespace ecs \
    --query "ScalingPolicies[?ResourceId=='service/${CLUSTER}/${SERVICE}'] | length(@)" \
    --output text 2>/dev/null || echo 0)
  assert_ge "Autoscaling policies" "$POLICY_COUNT" 2
else
  pass "Auto scaling disabled (not expected for $ENVIRONMENT)"
fi
echo "::endgroup::"

# ── CloudWatch Logs ────────────────────────────────────────────────────────────
echo "::group::CloudWatch Logs"
LOG_JSON=$(aws logs describe-log-groups --region "$AWS_REGION" --log-group-name-prefix "$LOG_GROUP" --query 'logGroups[0]' --output json 2>/dev/null || echo '{}')
LOG_NAME=$(echo "$LOG_JSON" | jq -r '.logGroupName // "missing"')
assert_not_empty "Log group" "$LOG_NAME"
LOG_RETENTION=$(echo "$LOG_JSON" | jq -r '.retentionInDays // 0')
assert_eq "Log retention days" "$LOG_RETENTION" "$EXPECTED_LOG_RETENTION"
echo "::endgroup::"

# ── CloudWatch Alarms ─────────────────────────────────────────────────────────
# Existence only, not state: minutes after an apply the alarms legitimately sit
# in INSUFFICIENT_DATA until enough datapoints arrive, so asserting OK would
# flake on every fresh deployment. Unlike ECS clusters and services, alarms are
# hard-deleted on destroy, so no soft-delete gate is needed — a torn-down stack
# fails these checks correctly.
echo "::group::CloudWatch Alarms"
EXPECTED_ALARMS=("${PREFIX}-ecs-cpu-high" "${PREFIX}-ecs-memory-high" "${PREFIX}-ecs-task-count-low")
ALARMS_JSON=$(aws cloudwatch describe-alarms --region "$AWS_REGION" \
  --alarm-names "${EXPECTED_ALARMS[@]}" \
  --query 'MetricAlarms[].AlarmName' --output json 2>/dev/null || echo '[]')
for ALARM in "${EXPECTED_ALARMS[@]}"; do
  if echo "$ALARMS_JSON" | jq -e --arg a "$ALARM" 'index($a)' >/dev/null 2>&1; then
    pass "Alarm $ALARM exists"
  else
    fail "Alarm $ALARM: not found"
  fi
done
echo "::endgroup::"

# ── X-Ray ─────────────────────────────────────────────────────────────────────
# The sampling rate is compared numerically inside jq (--argjson), not as a
# string: the CLI serialises 1.0 as "1.0" but jq versions differ on whether
# they re-print it as "1.0" or "1", so a string comparison would depend on the
# runner's jq build.
echo "::group::X-Ray"
XRAY_RULE_JSON=$(aws xray get-sampling-rules --region "$AWS_REGION" \
  --query "SamplingRuleRecords[?SamplingRule.RuleName=='${PREFIX}-sampling'].SamplingRule | [0]" \
  --output json 2>/dev/null || echo '{}')
assert_not_empty "X-Ray sampling rule" "$(echo "$XRAY_RULE_JSON" | jq -r '.RuleName // ""')"
XRAY_RATE=$(echo "$XRAY_RULE_JSON" | jq -r '.FixedRate // "missing"')
if echo "$XRAY_RULE_JSON" | jq -e --argjson want "$EXPECTED_XRAY_RATE" '(.FixedRate // -1) == $want' >/dev/null 2>&1; then
  pass "X-Ray sampling rate = $XRAY_RATE"
else
  fail "X-Ray sampling rate: expected $EXPECTED_XRAY_RATE, got '$XRAY_RATE'"
fi
XRAY_LOG=$(aws logs describe-log-groups --region "$AWS_REGION" \
  --log-group-name-prefix "${LOG_GROUP}/xray" \
  --query 'logGroups[0].logGroupName' --output text 2>/dev/null || echo "missing")
assert_not_empty "X-Ray daemon log group" "$XRAY_LOG"
echo "::endgroup::"

# ── IAM Roles ─────────────────────────────────────────────────────────────────
echo "::group::IAM"
EXEC_ROLE_NAME="ecs-exec-${PREFIX}"
TASK_ROLE_NAME="ecs-task-${PREFIX}"
EXEC_ROLE_JSON=$(aws iam get-role --region "$AWS_REGION" --role-name "$EXEC_ROLE_NAME" --query 'Role' --output json 2>/dev/null || echo '{}')
assert_not_empty "Task execution role" "$(echo "$EXEC_ROLE_JSON" | jq -r '.RoleId // ""')"
TASK_ROLE_JSON=$(aws iam get-role --region "$AWS_REGION" --role-name "$TASK_ROLE_NAME" --query 'Role' --output json 2>/dev/null || echo '{}')
assert_not_empty "Task role" "$(echo "$TASK_ROLE_JSON" | jq -r '.RoleId // ""')"
echo "::endgroup::"

# ── CodeDeploy (staging + prod only) ─────────────────────────────────────────
if [[ "$EXPECTED_BLUE_GREEN" == "true" ]]; then
  echo "::group::CodeDeploy"
  CD_APP="cd-${PREFIX}"
  CD_APP_JSON=$(aws deploy get-application --region "$AWS_REGION" --application-name "$CD_APP" --query 'application' --output json 2>/dev/null || echo '{}')
  assert_not_empty "CodeDeploy app" "$(echo "$CD_APP_JSON" | jq -r '.applicationId // ""')"
  CD_DG_JSON=$(aws deploy get-deployment-group \
    --region "$AWS_REGION" \
    --application-name "$CD_APP" \
    --deployment-group-name "${PREFIX}-dg" \
    --query 'deploymentGroupInfo' \
    --output json 2>/dev/null || echo '{}')
  DG_STATUS=$(echo "$CD_DG_JSON" | jq -r '.deploymentGroupId // ""')
  assert_not_empty "CodeDeploy deployment group" "$DG_STATUS"
  echo "::endgroup::"
fi

# ── VPC and Networking ────────────────────────────────────────────────────────
echo "::group::Networking"
# Fetch every match rather than indexing [0]: taking the first of an unknown number
# would assert against an arbitrary VPC. Exactly one is the only correct outcome —
# zero means the stack is absent or mis-tagged, more than one means the tags no
# longer identify a single stack (a half-destroyed deployment, a duplicate) and
# picking either would make the remaining assertions meaningless.
VPCS_JSON=$(aws ec2 describe-vpcs \
  --region "$AWS_REGION" \
  --filters "Name=tag:application,Values=${APP_NAME}" \
            "Name=tag:environment,Values=${ENVIRONMENT}" \
            "Name=tag:platform,Values=platform-engineering" \
  --query 'Vpcs' --output json 2>/dev/null || echo '[]')
VPC_COUNT=$(echo "$VPCS_JSON" | jq 'length' 2>/dev/null || echo 0)

if [[ "${VPC_COUNT:-0}" -eq 1 ]] 2>/dev/null; then
  pass "VPC uniquely identified by application+environment+platform tags"
  VPC_JSON=$(echo "$VPCS_JSON" | jq -r '.[0]')
  VPC_STATE=$(echo "$VPC_JSON" | jq -r '.State // "missing"')
  assert_eq "VPC state" "$VPC_STATE" "available"
  FLOW_LOG_COUNT=$(aws ec2 describe-flow-logs \
    --region "$AWS_REGION" \
    --filter "Name=resource-id,Values=$(echo "$VPC_JSON" | jq -r '.VpcId // ""')" \
    --query 'FlowLogs | length(@)' --output text 2>/dev/null || echo 0)
  assert_ge "VPC flow logs" "${FLOW_LOG_COUNT:-0}" 1
  # Only the TLS proxy port, only from the ALB: the app's own port stays closed.
  SG_JSON=$(aws ec2 describe-security-groups --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=$(echo "$VPC_JSON" | jq -r '.VpcId // ""')" \
              "Name=group-name,Values=app-sg-${PREFIX},alb-sg-${PREFIX}" \
    --query 'SecurityGroups' --output json 2>/dev/null || echo '[]')
  ALB_SG_ID=$(echo "$SG_JSON" | jq -r --arg n "alb-sg-${PREFIX}" '[.[] | select(.GroupName == $n)][0].GroupId // "missing"')
  assert_eq "App security group ingress" \
    "$(echo "$SG_JSON" | jq -r --arg n "app-sg-${PREFIX}" --arg alb "$ALB_SG_ID" '
      [.[] | select(.GroupName == $n)][0] | if . == null then "missing" else
        [.IpPermissions[] | "\(.IpProtocol) \(.FromPort)-\(.ToPort) from " +
          (if ([.UserIdGroupPairs[].GroupId] == [$alb]) and (.IpRanges == []) and (.Ipv6Ranges == []) then "ALB" else "other" end)]
        | sort | join(", ") end')" \
    "tcp ${TLS_PROXY_PORT}-${TLS_PROXY_PORT} from ALB"
else
  # Downstream VPC assertions are deliberately skipped: with no unambiguous VPC
  # they would either repeat this failure or test the wrong resource.
  VPC_IDS=$(echo "$VPCS_JSON" | jq -r '[.[].VpcId] | join(", ")' 2>/dev/null || echo "")
  fail "VPC lookup: expected exactly 1 VPC tagged application=${APP_NAME} environment=${ENVIRONMENT} platform=platform-engineering, found ${VPC_COUNT:-0}${VPC_IDS:+ ($VPC_IDS)}"
fi
echo "::endgroup::"

# ── ACM Certificate ───────────────────────────────────────────────────────────
if [[ -n "$MAIN_DOMAIN" ]]; then
  echo "::group::ACM Certificate"
  EXPECTED_FQDN="${APP_NAME}.${ENVIRONMENT}.${MAIN_DOMAIN}"
  CERT_ARN=$(aws acm list-certificates --region "$AWS_REGION" \
    --query "CertificateSummaryList[?DomainName=='${EXPECTED_FQDN}'].CertificateArn | [0]" \
    --output text 2>/dev/null || echo "")
  if [[ -z "$CERT_ARN" || "$CERT_ARN" == "None" ]]; then
    fail "Certificate for ${EXPECTED_FQDN}: not found"
  else
    pass "Certificate ARN = $CERT_ARN"
    CERT_JSON=$(aws acm describe-certificate --region "$AWS_REGION" \
      --certificate-arn "$CERT_ARN" --query 'Certificate' --output json 2>/dev/null || echo '{}')
    CERT_STATUS=$(echo "$CERT_JSON" | jq -r '.Status // "missing"')
    assert_eq "Certificate status" "$CERT_STATUS" "ISSUED"
    CERT_DOMAIN=$(echo "$CERT_JSON" | jq -r '.DomainName // "missing"')
    assert_eq "Certificate domain" "$CERT_DOMAIN" "$EXPECTED_FQDN"
  fi
  echo "::endgroup::"
fi

# ── Route 53 DNS Records ──────────────────────────────────────────────────────
# Split-horizon: dev (internet-facing ALB) publishes its A record in the public
# zone; staging and prod (internal ALB) publish it at the apex of a VPC-private
# hosted zone named after the FQDN, and the public zone must NOT carry it — a
# public record answering with private IPs leaks internal topology and is
# dropped by resolvers with DNS-rebinding protection. The ACM validation CNAMEs
# stay public in every environment: ACM validates from the public internet.
if [[ -n "$MAIN_DOMAIN" ]]; then
  echo "::group::Route 53 DNS"
  EXPECTED_FQDN="${APP_NAME}.${ENVIRONMENT}.${MAIN_DOMAIN}"
  # Explicit boolean literal, not "!Config.PrivateZone" — the AWS CLI's
  # JMESPath does not evaluate the bare not-expression here and returns no
  # match even for public zones.
  ZONE_ID=$(aws route53 list-hosted-zones \
    --query "HostedZones[?Name=='${MAIN_DOMAIN}.' && Config.PrivateZone == \`false\`].Id | [0]" \
    --output text 2>/dev/null | sed 's|/hostedzone/||')
  if [[ -z "$ZONE_ID" || "$ZONE_ID" == "None" ]]; then
    fail "Public hosted zone for ${MAIN_DOMAIN}: not found"
  else
    pass "Public hosted zone = $ZONE_ID"
    PUBLIC_A_JSON=$(aws route53 list-resource-record-sets \
      --hosted-zone-id "$ZONE_ID" \
      --query "ResourceRecordSets[?Name=='${EXPECTED_FQDN}.' && Type=='A'] | [0]" \
      --output json 2>/dev/null || echo '{}')
    VALIDATE_CNAME_COUNT=$(aws route53 list-resource-record-sets \
      --hosted-zone-id "$ZONE_ID" \
      --query "ResourceRecordSets[?Type=='CNAME' && contains(Name, '${EXPECTED_FQDN}')] | length(@)" \
      --output text 2>/dev/null || echo 0)
    assert_ge "ACM validation CNAME" "${VALIDATE_CNAME_COUNT:-0}" 1

    if [[ "$EXPECTED_ALB_SCHEME" == "internet-facing" ]]; then
      assert_eq "Public DNS record type" "$(echo "$PUBLIC_A_JSON" | jq -r '.Type // "missing"')" "A"
      assert_not_empty "Public DNS alias target" "$(echo "$PUBLIC_A_JSON" | jq -r '.AliasTarget.DNSName // "missing"')"
    else
      # The absence check is the security property this design exists for.
      if [[ "$(echo "$PUBLIC_A_JSON" | jq -r '.Type // "absent"')" == "absent" ]]; then
        pass "No public A record for ${EXPECTED_FQDN} (internal environment)"
      else
        fail "Public zone carries an A record for ${EXPECTED_FQDN} — internal environments must publish only in the private zone"
      fi
      PRIVATE_ZONE_ID=$(aws route53 list-hosted-zones \
        --query "HostedZones[?Name=='${EXPECTED_FQDN}.' && Config.PrivateZone == \`true\`].Id | [0]" \
        --output text 2>/dev/null | sed 's|/hostedzone/||')
      if [[ -z "$PRIVATE_ZONE_ID" || "$PRIVATE_ZONE_ID" == "None" ]]; then
        fail "Private hosted zone ${EXPECTED_FQDN}: not found"
      else
        pass "Private hosted zone = $PRIVATE_ZONE_ID"
        PRIV_JSON=$(aws route53 list-resource-record-sets \
          --hosted-zone-id "$PRIVATE_ZONE_ID" \
          --query "ResourceRecordSets[?Name=='${EXPECTED_FQDN}.' && Type=='A'] | [0]" \
          --output json 2>/dev/null || echo '{}')
        assert_eq "Private DNS record type" "$(echo "$PRIV_JSON" | jq -r '.Type // "missing"')" "A"
        assert_not_empty "Private DNS alias target" "$(echo "$PRIV_JSON" | jq -r '.AliasTarget.DNSName // "missing"')"
      fi
    fi
  fi
  echo "::endgroup::"
fi

# ── Public DNS reachability (internet-facing environments only) ───────────────
# Staging and prod use an internal ALB — no public DNS check.
if [[ "$EXPECTED_ALB_SCHEME" == "internet-facing" && -n "$MAIN_DOMAIN" ]]; then
  echo "::group::Public DNS"
  PUBLIC_FQDN="${APP_NAME}.${ENVIRONMENT}.${MAIN_DOMAIN}"
  # Every request is authenticated at the ALB: an anonymous probe must be
  # redirected to the sign-in page, not served.
  PROBE=$(curl -s --max-time 10 -o /dev/null -w "%{http_code} %{redirect_url}" "https://${PUBLIC_FQDN}/" 2>/dev/null)
  HTTP_CODE=${PROBE%% *}
  REDIRECT_HOST=$(echo "${PROBE#* }" | awk -F/ '{print $3}')
  assert_eq "HTTPS ${PUBLIC_FQDN}" "${HTTP_CODE:-000}" "302"
  case "$REDIRECT_HOST" in
    *.amazoncognito.com) pass "Redirect to sign-in page = ${REDIRECT_HOST}" ;;
    *) fail "Redirect to sign-in page: expected *.amazoncognito.com, got '${REDIRECT_HOST:-none}'" ;;
  esac
  echo "::endgroup::"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
emit_summary

if [[ ${#FAILURES[@]} -gt 0 ]]; then
  echo
  echo "FAILED: ${#FAILURES[@]} of $((${#PASSES[@]} + ${#FAILURES[@]})) checks"
  exit 1
fi

echo
echo "OK: all ${#PASSES[@]} checks passed."
