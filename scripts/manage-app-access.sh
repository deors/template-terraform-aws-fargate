#!/usr/bin/env bash
# manage-app-access.sh
# Invite, remove and list the people who may sign in to an environment's app:
# the users of its Cognito user pool auth-<app_name>-<env>. Terraform never
# manages them, except the template's test user, which this script lists but
# never removes.
#
# Usage:
#   AWS_REGION=<region> scripts/manage-app-access.sh <app_name> <env> add    <email>
#   AWS_REGION=<region> scripts/manage-app-access.sh <app_name> <env> remove <email>
#   AWS_REGION=<region> scripts/manage-app-access.sh <app_name> <env> list
#
# `add` creates the user and Cognito emails a temporary password, to be changed
# at first sign-in. The pool signs in by username or email, and a username may
# not look like an email address, so the username is derived from the email
# (alice@example.com → alice_at_example.com); people sign in with their email.
# `add` and `remove` are idempotent: an existing user, or a missing one, is
# reported, not an error.
#
# AWS_REGION is required, with no fallback to the profile or AWS_DEFAULT_REGION:
# in the wrong region the pool silently does not exist. The caller needs
# cognito-idp:ListUserPools, ListUsers, AdminCreateUser and AdminDeleteUser.
#
# Exit codes:
#   0  done (including nothing to change)
#   1  the operation failed: pool not found, or an AWS call was refused
#   2  invalid invocation, or aws / jq missing. Nothing was changed.
#
# Requires: aws (signed in), jq.

set -uo pipefail

VALID_ENVIRONMENTS="dev staging prod"
EMAIL_RE='^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'

usage() {
  echo "Usage: AWS_REGION=<region> $0 <app_name> <env> add|remove <email>" >&2
  echo "       AWS_REGION=<region> $0 <app_name> <env> list" >&2
  exit 2
}

die() { echo "✗ $1" >&2; exit 1; }

# aws_error <stderr text> — explain a refused call, then fail.
aws_error() {
  if grep -qE 'AccessDenied|NotAuthorizedException|UnauthorizedOperation' <<<"$1"; then
    echo "✗ AWS refused the call: the caller needs cognito-idp:ListUserPools, ListUsers, AdminCreateUser and AdminDeleteUser on the pool." >&2
  fi
  die "$(tr '\n' ' ' <<<"$1")"
}

[[ $# -ge 3 ]] || usage
APP_NAME="$1"; ENVIRONMENT="$2"; ACTION="$3"; EMAIL="${4:-}"
[[ " ${VALID_ENVIRONMENTS} " == *" ${ENVIRONMENT} "* ]] || { echo "env must be one of: ${VALID_ENVIRONMENTS}" >&2; usage; }
case "$ACTION" in
  add|remove) [[ -n "$EMAIL" && $# -eq 4 ]] || usage ;;
  list)       [[ $# -eq 3 ]] || usage ;;
  *)          usage ;;
esac
[[ -n "${AWS_REGION:-}" ]] || { echo "AWS_REGION is required: the region the stack was applied to" >&2; usage; }
command -v aws >/dev/null || { echo "aws is required" >&2; exit 2; }
command -v jq  >/dev/null || { echo "jq is required" >&2; exit 2; }
EMAIL=$(tr '[:upper:]' '[:lower:]' <<<"$EMAIL")

ERR_FILE=$(mktemp)
trap 'rm -f "$ERR_FILE"' EXIT

cognito() { aws cognito-idp --region "$AWS_REGION" "$@" 2>"$ERR_FILE"; }

CALLER=$(aws sts get-caller-identity --query '[Account, Arn]' --output text 2>"$ERR_FILE") \
  || die "AWS CLI session is not valid (expired?): $(tr '\n' ' ' <"$ERR_FILE")"
read -r ACCOUNT ARN <<<"$CALLER"
echo "Account ${ACCOUNT} (${AWS_REGION}), caller ${ARN}"

# ── User pool ────────────────────────────────────────────────────────────────
POOL_NAME="auth-$(tr '[:upper:]' '[:lower:]' <<<"${APP_NAME}-${ENVIRONMENT}")"
POOL_IDS=$(cognito list-user-pools --max-results 60 \
             --query "UserPools[?Name=='${POOL_NAME}'].Id" --output text) \
  || aws_error "$(cat "$ERR_FILE")"
case "$(wc -w <<<"$POOL_IDS" | tr -d ' ')" in
  1) POOL_ID="$POOL_IDS" ;;
  0) die "No user pool named ${POOL_NAME} in ${AWS_REGION}. Authentication exists only when the environment was applied with HTTPS (main_domain)." ;;
  *) die "Several user pools are named ${POOL_NAME} in ${AWS_REGION}; resolve the duplicate first" ;;
esac

# users_json [<filter>] — the pool's users as [{username, email, status, enabled}].
users_json() {
  local args=(list-users --user-pool-id "$POOL_ID" --output json)
  [[ -n "${1:-}" ]] && args+=(--filter "$1")
  cognito "${args[@]}" | jq -c '[.Users[] | {
      username: .Username,
      email:    ((.Attributes // []) | map(select(.Name == "email")) | .[0].Value // ""),
      status:   .UserStatus,
      enabled:  .Enabled }]'
}

by_email() { users_json "email = \"${EMAIL}\""; }

require_email() {
  if ! grep -qE "$EMAIL_RE" <<<"$EMAIL"; then
    local user
    user=$(cognito admin-get-user --user-pool-id "$POOL_ID" --username "$EMAIL" --output json 2>/dev/null \
             | jq -r 'select(((.UserAttributes // []) | map(select(.Name == "email")) | length) == 0) | .Username')
    [[ -n "$user" ]] && die "${user} is the template's test user, managed by Terraform; it is not removed here"
    echo "Pass the person's email address, not '${EMAIL}'" >&2
    exit 2
  fi
}

case "$ACTION" in
  list)
    ALL=$(users_json) || aws_error "$(cat "$ERR_FILE")"
    echo "Users of ${POOL_NAME}:"
    if [[ "$(jq length <<<"$ALL")" == "0" ]]; then
      echo "  (none)"
    else
      jq -r 'sort_by(.email == "", .email)[]
             | "  \(.username)\t\(if .email == "" then "(test user, managed by Terraform)" else .email end)\t\(.status)\t\(if .enabled then "enabled" else "disabled" end)"' <<<"$ALL" \
        | column -t -s $'\t'
    fi
    ;;
  add)
    require_email
    FOUND=$(by_email) || aws_error "$(cat "$ERR_FILE")"
    if [[ "$(jq length <<<"$FOUND")" != "0" ]]; then
      jq -r --arg e "$EMAIL" --arg p "$POOL_NAME" '.[] | "✓ \($e) already has access to \($p): user \(.username), \(.status), \(if .enabled then "enabled" else "disabled" end)"' <<<"$FOUND"
      exit 0
    fi
    USERNAME=${EMAIL/@/_at_}
    cognito admin-create-user --user-pool-id "$POOL_ID" --username "$USERNAME" \
      --user-attributes Name=email,Value="$EMAIL" Name=email_verified,Value=true \
      --desired-delivery-mediums EMAIL --output text >/dev/null \
      || aws_error "$(cat "$ERR_FILE")"
    echo "✓ ${EMAIL} invited to ${POOL_NAME} as ${USERNAME}; Cognito has emailed a temporary password"
    ;;
  remove)
    require_email
    FOUND=$(by_email) || aws_error "$(cat "$ERR_FILE")"
    if [[ "$(jq length <<<"$FOUND")" == "0" ]]; then
      echo "✓ ${EMAIL} has no user in ${POOL_NAME}; nothing to remove"
      exit 0
    fi
    while IFS= read -r USERNAME; do
      cognito admin-delete-user --user-pool-id "$POOL_ID" --username "$USERNAME" \
        || aws_error "$(cat "$ERR_FILE")"
      echo "✓ ${EMAIL} removed from ${POOL_NAME} (user ${USERNAME}); an open session lasts until the ALB session cookie expires"
    done < <(jq -r '.[].username' <<<"$FOUND")
    ;;
esac
