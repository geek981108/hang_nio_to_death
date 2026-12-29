#!/usr/bin/env bash
# Quick standalone deployment on the selected Docker daemon. Does not remove
# containers or volumes, run migrations directly, or change systemd services.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
env_file="$root/.env"
project=()
build=true
check_only=false
wait_timeout=180

usage() {
    cat <<'USAGE'
Usage: ./deploy.sh [--env-file FILE] [--project-name NAME] [--wait-timeout SECONDS] [--no-build] [--check]

  --env-file FILE       Runtime/Compose configuration (default: repository .env)
  --project-name NAME   Use a specified Compose project (default: nio; COMPOSE_PROJECT_NAME also works)
  --wait-timeout SEC    Maximum wait for healthy services (default: 180)
  --no-build            Reuse an existing backend image (e.g. after make docker)
  --check               Validate config and credentials only, without building or starting services
USAGE
}

while (($#)); do
    case "$1" in
        --env-file|--project-name|--wait-timeout)
            if (($# < 2)) || [[ -z "$2" || "$2" == --* ]]; then
                printf 'Missing value for %s\n' "$1" >&2; exit 2
            fi
            case "$1" in
                --env-file) env_file="$2" ;;
                --project-name) project=(--project-name "$2") ;;
                --wait-timeout)
                    if [[ ! "$2" =~ ^[1-9][0-9]*$ ]]; then
                        echo '--wait-timeout must be a positive integer' >&2; exit 2
                    fi
                    wait_timeout="$2"
                    ;;
            esac
            shift 2
            ;;
        --no-build) build=false; shift ;;
        --check) check_only=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ ! -f "$env_file" || ! -r "$env_file" ]]; then
    printf 'Missing or unreadable environment file: %s\nCopy .env.example to .env and configure independent secrets.\n' "$env_file" >&2
    exit 2
fi
# Canonicalize the directory, including caller-relative alternate paths, so Compose
# uses this exact same env file both for interpolation and for backend runtime.
env_file="$(cd -- "$(dirname -- "$env_file")" && pwd)/$(basename -- "$env_file")"
export NIO_ENV_FILE="$env_file"

if ! command -v docker >/dev/null 2>&1; then
    echo 'Docker with the Compose v2 plugin is required.' >&2; exit 2
fi
docker compose version >/dev/null

compose=(docker compose --project-directory "$root" --env-file "$env_file" -f "$root/docker-compose.yaml")
if (("${#project[@]}" > 0)); then compose+=("${project[@]}"); fi

# Do not source .env as shell code and do not print rendered config/secrets.
"${compose[@]}" config --quiet
if ! "${compose[@]}" config --environment | awk '
    /^POSTGRES_PASSWORD=/ { p=substr($0,19) }
    /^API_KEY=/ { k=substr($0,9) }
    END {
        if (length(p)<32 || p !~ /^[A-Za-z0-9._~-]+$/) {
            print "POSTGRES_PASSWORD must be at least 32 URI-unreserved characters (e.g. openssl rand -hex 32)." > "/dev/stderr"
            fail=1
        }
        if (length(k)<32) {
            print "API_KEY must be at least 32 characters (e.g. openssl rand -hex 32)." > "/dev/stderr"
            fail=1
        }
        if (p==k && length(p)>0) {
            print "POSTGRES_PASSWORD and API_KEY must be independently generated." > "/dev/stderr"
            fail=1
        }
        exit fail
    }'; then
    exit 2
fi

if [[ "$check_only" == true ]]; then
    echo 'Compose configuration and secret requirements are valid; no services were changed.'
    exit 0
fi

# Build before replacing a running backend. Never down -v, prune, or discard data.
if [[ "$build" == true ]]; then
    "${compose[@]}" build backend
fi
if ! "${compose[@]}" up -d --no-build --wait --wait-timeout "$wait_timeout"; then
    echo 'Deployment did not reach healthy state; the PostgreSQL volume was retained.' >&2
    "${compose[@]}" ps >&2 || true
    echo 'Inspect the backend and pg logs locally; they may contain private data.' >&2
    exit 1
fi
"${compose[@]}" ps
echo 'Backend and PostgreSQL are healthy. Diesel migrations ran during backend startup.'
