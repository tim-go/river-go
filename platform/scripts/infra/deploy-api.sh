#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLATFORM_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPO_DIR="$(cd "$PLATFORM_DIR/.." && pwd)"

# shellcheck source=_helpers.sh
source "$SCRIPT_DIR/_helpers.sh"

ENV="${1:-}"
DRY_RUN=false
TAG="${TAG:-}"

shift || true
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      ;;
    --tag)
      TAG="${2:-}"
      shift
      ;;
    *)
      fail "Unknown argument: $1"
      print_summary "Cloud Run API deploy"
      exit 1
      ;;
  esac
  shift
done

if [[ "$ENV" != "staging" && "$ENV" != "prod" ]]; then
  fail "Usage: deploy-api.sh <staging|prod> [--dry-run] [--tag <tag>]"
  print_summary "Cloud Run API deploy"
  exit 1
fi

CONFIG_PATH="${RIVER_GO_PLATFORM_CONFIG:-$PLATFORM_DIR/.config/river-go-platform.json}"
RUNTIME_CONFIG_PATH="${RIVER_GO_RUNTIME_CONFIG:-$PLATFORM_DIR/.config/river-go-runtime.json}"

json_value() {
  jq -er "$1" "$CONFIG_PATH"
}

runtime_value() {
  jq -er "$1" "$RUNTIME_CONFIG_PATH"
}

validate_inputs() {
  section "Deploy API preflight - $ENV"

  local ok=true
  for command_name in jq gcloud npm curl; do
    require_command "$command_name" || ok=false
  done

  if [[ ! -f "$CONFIG_PATH" ]]; then
    fail "Platform config not found: $CONFIG_PATH"
    ok=false
  fi

  if [[ ! -f "$RUNTIME_CONFIG_PATH" ]]; then
    fail "Runtime config not found: $RUNTIME_CONFIG_PATH"
    ok=false
  fi

  if [[ "$ok" != true ]]; then
    print_summary "Cloud Run API deploy"
    exit 1
  fi
}

prune_secret_versions() {
  local secret_name="$1"
  if ${DRY_RUN:-false}; then
    echo -e "  ${CYAN}[dry-run]${NC} destroy superseded versions of $secret_name"
    return 0
  fi

  local latest_version
  latest_version="$(gcloud secrets versions describe latest --secret="$secret_name" \
    --project="$GCP_PROJECT" --format="value(name.basename())")"

  local version destroyed=0
  for version in $(gcloud secrets versions list "$secret_name" --project="$GCP_PROJECT" \
    --filter="state!=DESTROYED" --format="value(name.basename())"); do
    [[ "$version" == "$latest_version" ]] && continue
    if gcloud secrets versions destroy "$version" --secret="$secret_name" \
      --project="$GCP_PROJECT" --quiet >/dev/null 2>&1; then
      destroyed=$((destroyed + 1))
    else
      warn "Could not destroy $secret_name version $version"
    fi
  done
  [[ "$destroyed" -gt 0 ]] && pass "Destroyed $destroyed superseded version(s) of $secret_name"
  return 0
}

write_secret() {
  local secret_name="$1"
  local secret_value="$2"
  local temp_file
  temp_file="$(mktemp)"
  chmod 600 "$temp_file"
  printf '%s' "$secret_value" >"$temp_file"

  if gcloud secrets describe "$secret_name" --project="$GCP_PROJECT" >/dev/null 2>&1; then
    # Secret Manager bills per stored version, so only add a version when the
    # value actually changed, then destroy the superseded ones. Cloud Run reads
    # `:latest`, so older versions are never used.
    local current_file
    current_file="$(mktemp)"
    chmod 600 "$current_file"
    if gcloud secrets versions access latest --secret="$secret_name" \
      --project="$GCP_PROJECT" --out-file="$current_file" >/dev/null 2>&1 \
      && cmp -s "$temp_file" "$current_file"; then
      pass "Secret Manager secret unchanged: $secret_name"
    else
      run gcloud secrets versions add "$secret_name" \
        --data-file="$temp_file" \
        --project="$GCP_PROJECT" >/dev/null
      pass "Updated Secret Manager secret: $secret_name"
      prune_secret_versions "$secret_name"
    fi
    rm -f "$current_file"
  else
    run gcloud secrets create "$secret_name" \
      --data-file="$temp_file" \
      --replication-policy="automatic" \
      --project="$GCP_PROJECT" >/dev/null
    pass "Created Secret Manager secret: $secret_name"
  fi

  rm -f "$temp_file"
}

validate_inputs

GCP_PROJECT="$(json_value ".environments.$ENV.gcpProject")"
REGION="$(json_value ".environments.$ENV.region")"
CLOUD_RUN_SERVICE="$(json_value ".environments.$ENV.cloudRunService")"
ARTIFACT_REPOSITORY="$(json_value ".environments.$ENV.artifactRegistryRepository")"
CLOUD_SQL_INSTANCE="$(json_value ".environments.$ENV.database.instance")"
SERVER_SA_NAME="$(jq -r ".environments.$ENV.serviceAccounts.server // \"river-go-server\"" "$CONFIG_PATH")"
SERVER_SA_EMAIL="$SERVER_SA_NAME@$GCP_PROJECT.iam.gserviceaccount.com"
DATABASE_URL="$(runtime_value ".$ENV.database.url")"
ADMIN_EMAILS="$(jq -er ".$ENV.auth.adminEmails // \"\"" "$RUNTIME_CONFIG_PATH" 2>/dev/null || true)"
WHAT3WORDS_API_KEY="$(jq -er ".$ENV.integrations.what3words.apiKey // \"\"" "$RUNTIME_CONFIG_PATH" 2>/dev/null || true)"
METOFFICE_API_KEY="$(jq -er ".$ENV.integrations.metoffice.apiKey // \"\"" "$RUNTIME_CONFIG_PATH" 2>/dev/null || true)"
OBSERVATION_JOB_OIDC_AUDIENCE="$(jq -er ".$ENV.jobs.observationOidcAudience // \"\"" "$RUNTIME_CONFIG_PATH" 2>/dev/null || true)"
OBSERVATION_JOB_SERVICE_ACCOUNT="$(jq -er ".$ENV.jobs.observationServiceAccount // \"\"" "$RUNTIME_CONFIG_PATH" 2>/dev/null || true)"
RESEND_API_KEY="$(jq -er ".$ENV.integrations.email.apiKey // \"\"" "$RUNTIME_CONFIG_PATH" 2>/dev/null || true)"
EMAIL_FROM="$(jq -er ".$ENV.integrations.email.from // \"\"" "$RUNTIME_CONFIG_PATH" 2>/dev/null || true)"
EMAIL_REPLY_TO="$(jq -er ".$ENV.integrations.email.replyTo // \"\"" "$RUNTIME_CONFIG_PATH" 2>/dev/null || true)"
APP_BASE_URL="$(jq -er ".$ENV.urls.app // .$ENV.urls.web // \"\"" "$RUNTIME_CONFIG_PATH" 2>/dev/null || true)"
EMAIL_PROVIDER=""

if [[ -z "$TAG" ]]; then
  GIT_SHA="$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo manual)"
  TAG="$GIT_SHA-$(date -u +%Y%m%d%H%M%S)"
fi

if [[ "$DATABASE_URL" == *"<"* || "$DATABASE_URL" == *">"* ]]; then
  fail "$ENV database.url in $RUNTIME_CONFIG_PATH still contains placeholder values"
  print_summary "Cloud Run API deploy"
  exit 1
fi

CLOUD_SQL_CONNECTION_NAME="$GCP_PROJECT:$REGION:$CLOUD_SQL_INSTANCE"
IMAGE="$REGION-docker.pkg.dev/$GCP_PROJECT/$ARTIFACT_REPOSITORY/$CLOUD_RUN_SERVICE:$TAG"

section "Build checks"
run npm --prefix "$REPO_DIR/api" run build

section "Secret Manager - $GCP_PROJECT"
write_secret "DATABASE_URL" "$DATABASE_URL"
SET_SECRETS="DATABASE_URL=DATABASE_URL:latest"
if [[ -n "$WHAT3WORDS_API_KEY" && "$WHAT3WORDS_API_KEY" != *"<"* && "$WHAT3WORDS_API_KEY" != *">"* ]]; then
  write_secret "WHAT3WORDS_API_KEY" "$WHAT3WORDS_API_KEY"
  SET_SECRETS="$SET_SECRETS,WHAT3WORDS_API_KEY=WHAT3WORDS_API_KEY:latest"
else
  info "what3words API key not configured; location lookup endpoint will report configured=false"
fi
if [[ -n "$METOFFICE_API_KEY" && "$METOFFICE_API_KEY" != *"<"* && "$METOFFICE_API_KEY" != *">"* ]]; then
  write_secret "METOFFICE_API_KEY" "$METOFFICE_API_KEY"
  SET_SECRETS="$SET_SECRETS,METOFFICE_API_KEY=METOFFICE_API_KEY:latest"
else
  info "Met Office API key not configured; the rain layer will be unavailable"
fi
if [[ -n "$OBSERVATION_JOB_OIDC_AUDIENCE" && -n "$OBSERVATION_JOB_SERVICE_ACCOUNT" ]]; then
  info "Observation ingestion: Cloud Scheduler OIDC enabled for $OBSERVATION_JOB_SERVICE_ACCOUNT"
else
  info "Observation ingestion: OIDC not configured; endpoint requires moderator Firebase auth"
fi
if [[ -n "$RESEND_API_KEY" && "$RESEND_API_KEY" != *"<"* && "$RESEND_API_KEY" != *">"* ]]; then
  write_secret "RESEND_API_KEY" "$RESEND_API_KEY"
  SET_SECRETS="$SET_SECRETS,RESEND_API_KEY=RESEND_API_KEY:latest"
  EMAIL_PROVIDER="resend"
  info "Service emails: Resend enabled (from $EMAIL_FROM)"
else
  info "Service emails: Resend not configured; verification/reset emails will be skipped"
fi

section "Build and publish image"
run gcloud builds submit "$REPO_DIR/api" \
  --tag "$IMAGE" \
  --project="$GCP_PROJECT"

section "Deploy Cloud Run service"
# --timeout=600: the observation-ingestion endpoint runs synchronously for a few
# minutes, so it must not be cut off at Cloud Run's 300s default request timeout.
run gcloud run deploy "$CLOUD_RUN_SERVICE" \
  --image="$IMAGE" \
  --region="$REGION" \
  --project="$GCP_PROJECT" \
  --platform="managed" \
  --no-invoker-iam-check \
  --service-account="$SERVER_SA_EMAIL" \
  --add-cloudsql-instances="$CLOUD_SQL_CONNECTION_NAME" \
  --set-env-vars="^|^CLOUD_SQL_CONNECTION_NAME=$CLOUD_SQL_CONNECTION_NAME|NODE_ENV=production|ADMIN_EMAILS=$ADMIN_EMAILS|OBSERVATION_JOB_OIDC_AUDIENCE=$OBSERVATION_JOB_OIDC_AUDIENCE|OBSERVATION_JOB_SERVICE_ACCOUNT=$OBSERVATION_JOB_SERVICE_ACCOUNT|EMAIL_PROVIDER=$EMAIL_PROVIDER|EMAIL_FROM=$EMAIL_FROM|EMAIL_REPLY_TO=$EMAIL_REPLY_TO|APP_BASE_URL=$APP_BASE_URL" \
  --set-secrets="$SET_SECRETS" \
  --port="8080" \
  --timeout="600" \
  --memory="512Mi" \
  --cpu="1" \
  --min-instances="0" \
  --max-instances="2"

if [[ "$DRY_RUN" != true ]]; then
  SERVICE_URL="$(gcloud run services describe "$CLOUD_RUN_SERVICE" \
    --region="$REGION" \
    --project="$GCP_PROJECT" \
    --format="value(status.url)")"

  info "Cloud Run URL: $SERVICE_URL"
  curl -fsS "$SERVICE_URL/api/health" >/dev/null
  pass "Cloud Run health check passed"
fi

print_summary "Cloud Run API deploy"
