#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLATFORM_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPO_DIR="$(cd "$PLATFORM_DIR/.." && pwd)"

# shellcheck source=_helpers.sh
source "$SCRIPT_DIR/_helpers.sh"

ENV="${1:-}"
DRY_RUN=false

shift || true
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      ;;
    *)
      fail "Unknown argument: $1"
      print_summary "Cloud SQL migration"
      exit 1
      ;;
  esac
  shift
done

if [[ "$ENV" != "staging" && "$ENV" != "prod" ]]; then
  fail "Usage: migrate-api-db.sh <staging|prod> [--dry-run]"
  print_summary "Cloud SQL migration"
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

section "Migration preflight - $ENV"
ok=true
for command_name in jq gcloud cloud-sql-proxy npm node; do
  require_command "$command_name" || ok=false
done

if [[ "$ok" != true ]]; then
  print_summary "Cloud SQL migration"
  exit 1
fi

GCP_PROJECT="$(json_value ".environments.$ENV.gcpProject")"
REGION="$(json_value ".environments.$ENV.region")"
CLOUD_SQL_INSTANCE="$(json_value ".environments.$ENV.database.instance")"
MIGRATIONS_URL="$(runtime_value ".$ENV.database.migrationsUrl")"

if [[ "$MIGRATIONS_URL" == *"<"* || "$MIGRATIONS_URL" == *">"* ]]; then
  fail "$ENV database.migrationsUrl in $RUNTIME_CONFIG_PATH still contains placeholder values"
  print_summary "Cloud SQL migration"
  exit 1
fi

MIGRATION_PORT="$(node -e "const u = new URL(process.argv[1]); console.log(u.port || '5432')" "$MIGRATIONS_URL")"
CLOUD_SQL_CONNECTION_NAME="$GCP_PROJECT:$REGION:$CLOUD_SQL_INSTANCE"
PROXY_PID=""

cleanup() {
  if [[ -n "$PROXY_PID" ]]; then
    kill "$PROXY_PID" >/dev/null 2>&1 || true
    wait "$PROXY_PID" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

section "Cloud SQL Auth Proxy"
if [[ "$DRY_RUN" == true ]]; then
  info "Would start cloud-sql-proxy $CLOUD_SQL_CONNECTION_NAME --address 127.0.0.1 --port $MIGRATION_PORT"
else
  # CI exports a service-account key via GOOGLE_APPLICATION_CREDENTIALS; use it
  # directly. Locally, fall back to the developer's gcloud login.
  if [[ -n "${GOOGLE_APPLICATION_CREDENTIALS:-}" && -f "$GOOGLE_APPLICATION_CREDENTIALS" ]]; then
    PROXY_AUTH=(--credentials-file "$GOOGLE_APPLICATION_CREDENTIALS")
  else
    PROXY_AUTH=(--gcloud-auth)
  fi
  cloud-sql-proxy "$CLOUD_SQL_CONNECTION_NAME" \
    "${PROXY_AUTH[@]}" \
    --address 127.0.0.1 \
    --port "$MIGRATION_PORT" >/tmp/river-go-cloud-sql-proxy.log 2>&1 &
  PROXY_PID="$!"
  sleep 3

  if ! kill -0 "$PROXY_PID" >/dev/null 2>&1; then
    fail "Cloud SQL Auth Proxy did not start; log follows"
    sed 's/^/    /' /tmp/river-go-cloud-sql-proxy.log >&2 || true
    print_summary "Cloud SQL migration"
    exit 1
  fi

  pass "Cloud SQL Auth Proxy listening on 127.0.0.1:$MIGRATION_PORT"
fi

section "Run API migrations"
if [[ "$DRY_RUN" == true ]]; then
  info "Would run npm run api:migrate with DATABASE_URL from runtime config"
else
  DATABASE_URL="$MIGRATIONS_URL" npm --prefix "$REPO_DIR/api" run db:migrate
  pass "API migrations applied"
fi

print_summary "Cloud SQL migration"
