#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$ROOT_DIR/.env" ]]; then
  source "$ROOT_DIR/.env"
fi
COMPOSE_FILE="$ROOT_DIR/docker-compose.deploy.yml"
EXTRA_COMPOSE_FILE="$ROOT_DIR/docker-compose.extra.yml"
IMAGE_NAME="${OPENCLAW_IMAGE:-openclaw:local}"
EXTRA_MOUNTS="${OPENCLAW_EXTRA_MOUNTS:-}"
HOME_VOLUME_NAME="${OPENCLAW_HOME_VOLUME:-}"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing dependency: $1" >&2
    exit 1
  fi
}

read_config_gateway_token() {
  local config_path="$OPENCLAW_CONFIG_DIR/openclaw.json"
  if [[ ! -f "$config_path" ]]; then
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$config_path" <<'PY'
import json
import sys

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
except Exception:
    raise SystemExit(0)

gateway = cfg.get("gateway")
if not isinstance(gateway, dict):
    raise SystemExit(0)
auth = gateway.get("auth")
if not isinstance(auth, dict):
    raise SystemExit(0)
token = auth.get("token")
if isinstance(token, str):
    token = token.strip()
    if token:
        print(token)
PY
    return 0
  fi
  if command -v node >/dev/null 2>&1; then
    node - "$config_path" <<'NODE'
const fs = require("node:fs");
const configPath = process.argv[2];
try {
  const cfg = JSON.parse(fs.readFileSync(configPath, "utf8"));
  const token = cfg?.gateway?.auth?.token;
  if (typeof token === "string" && token.trim().length > 0) {
    process.stdout.write(token.trim());
  }
} catch {
  // Keep docker-setup resilient when config parsing fails.
}
NODE
  fi
}

contains_disallowed_chars() {
  local value="$1"
  [[ "$value" == *$'\n'* || "$value" == *$'\r'* || "$value" == *$'\t'* ]]
}

validate_mount_path_value() {
  local label="$1"
  local value="$2"
  if [[ -z "$value" ]]; then
    fail "$label cannot be empty."
  fi
  if contains_disallowed_chars "$value"; then
    fail "$label contains unsupported control characters."
  fi
  if [[ "$value" =~ [[:space:]] ]]; then
    fail "$label cannot contain whitespace."
  fi
}

validate_named_volume() {
  local value="$1"
  if [[ ! "$value" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
    fail "OPENCLAW_HOME_VOLUME must match [A-Za-z0-9][A-Za-z0-9_.-]* when using a named volume."
  fi
}

validate_mount_spec() {
  local mount="$1"
  if contains_disallowed_chars "$mount"; then
    fail "OPENCLAW_EXTRA_MOUNTS entries cannot contain control characters."
  fi
  # Keep mount specs strict to avoid YAML structure injection.
  # Expected format: source:target[:options]
  if [[ ! "$mount" =~ ^[^[:space:],:]+:[^[:space:],:]+(:[^[:space:],:]+)?$ ]]; then
    fail "Invalid mount format '$mount'. Expected source:target[:options] without spaces."
  fi
}

ACTION="start"
for arg in "$@"; do
  case "$arg" in
    --restart) ACTION="restart" ;;
	--stop) ACTION="stop" ;;
	--logs) ACTION="logs" ;;
	--exec) ACTION="exec" ;;
	*) fail "Unknown arg: $arg" ;;
  esac
done

require_cmd docker
if ! docker-compose version >/dev/null 2>&1; then
  echo "Docker Compose not available (try: docker-compose version)" >&2
  exit 1
fi

compose_cmd() {
  local compose_args=()
  if [[ ${#COMPOSE_ARGS[@]} -gt 0 ]] 2>/dev/null; then
    compose_args=("${COMPOSE_ARGS[@]}")
  fi
  echo "Receive args: ${compose_args[*]}"
  if [[ -f "$ROOT_DIR/.env" ]]; then
    docker-compose --env-file "$ROOT_DIR/.env" "${compose_args[@]}" "$@"
  else
    OPENCLAW_IMAGE="${OPENCLAW_IMAGE:-openclaw:local}" \
	OPENCLAW_GATEWAY_TOKEN="${OPENCLAW_GATEWAY_TOKEN:-x}" \
	OPENCLAW_GATEWAY_PORT="${OPENCLAW_GATEWAY_PORT:-18789}" \
	OPENCLAW_CONFIG_DIR="${OPENCLAW_CONFIG_DIR:-/tmp}" \
	OPENCLAW_WORKSPACE_DIR="${OPENCLAW_WORKSPACE_DIR:-/tmp}" \
	docker-compose -f "$COMPOSE_FILE" "$@"
  fi
}

if [[ "$ACTION" == "logs" ]]; then
  if [[ -f "$ROOT_DIR/.env" ]]; then
    docker-compose --env-file "$ROOT_DIR/.env" -f "$COMPOSE_FILE" logs -f
  else
    docker-compose -f "$COMPOSE_FILE" logs -f
  fi
  exit 0
fi

OPENCLAW_CONFIG_DIR="${OPENCLAW_CONFIG_DIR:-$HOME/.openclaw}"
OPENCLAW_WORKSPACE_DIR="${OPENCLAW_WORKSPACE_DIR:-$HOME/.openclaw/workspace}"

validate_mount_path_value "OPENCLAW_CONFIG_DIR" "$OPENCLAW_CONFIG_DIR"
validate_mount_path_value "OPENCLAW_WORKSPACE_DIR" "$OPENCLAW_WORKSPACE_DIR"
if [[ -n "$HOME_VOLUME_NAME" ]]; then
  if [[ "$HOME_VOLUME_NAME" == *"/"* ]]; then
    validate_mount_path_value "OPENCLAW_HOME_VOLUME" "$HOME_VOLUME_NAME"
  else
    validate_named_volume "$HOME_VOLUME_NAME"
  fi
fi
if contains_disallowed_chars "$EXTRA_MOUNTS"; then
  fail "OPENCLAW_EXTRA_MOUNTS cannot contain control characters."
fi

mkdir -p "$OPENCLAW_CONFIG_DIR"
mkdir -p "$OPENCLAW_WORKSPACE_DIR"
mkdir -p "$OPENCLAW_CONFIG_DIR/npm"
mkdir -p "$OPENCLAW_CONFIG_DIR/clawhub"
mkdir -p "$OPENCLAW_CONFIG_DIR/config"
mkdir -p "$OPENCLAW_CONFIG_DIR/identity"

export ROOT_DIR
export OPENCLAW_CONFIG_DIR
export OPENCLAW_WORKSPACE_DIR
export OPENCLAW_GATEWAY_PORT="${OPENCLAW_GATEWAY_PORT:-18789}"
export OPENCLAW_BRIDGE_PORT="${OPENCLAW_BRIDGE_PORT:-18790}"
export OPENCLAW_GATEWAY_BIND="${OPENCLAW_GATEWAY_BIND:-lan}"
export OPENCLAW_IMAGE="$IMAGE_NAME"
export OPENCLAW_DOCKER_APT_PACKAGES="${OPENCLAW_DOCKER_APT_PACKAGES:-}"
export OPENCLAW_EXTRA_MOUNTS="$EXTRA_MOUNTS"
export OPENCLAW_HOME_VOLUME="$HOME_VOLUME_NAME"

if [[ -z "${OPENCLAW_GATEWAY_TOKEN:-}" ]]; then
  EXISTING_CONFIG_TOKEN="$(read_config_gateway_token || true)"
  if [[ -n "$EXISTING_CONFIG_TOKEN" ]]; then
    OPENCLAW_GATEWAY_TOKEN="$EXISTING_CONFIG_TOKEN"
    echo "Reusing gateway token from $OPENCLAW_CONFIG_DIR/openclaw.json"
  elif command -v openssl >/dev/null 2>&1; then
    OPENCLAW_GATEWAY_TOKEN="$(openssl rand -hex 32)"
  else
    OPENCLAW_GATEWAY_TOKEN="$(python3 - <<'PY'
import secrets
print(secrets.token_hex(32))
PY
)"
  fi
fi
export OPENCLAW_GATEWAY_TOKEN

COMPOSE_FILES=("$COMPOSE_FILE")
COMPOSE_ARGS=()

write_extra_compose() {
  local home_volume="$1"
  shift
  
  cat >"$EXTRA_COMPOSE_FILE" <<YAML
services:
  openclaw-gateway:
    image: \${OPENCLAW_IMAGE:-openclaw:local}
    environment:
      HOME: /home/node
      TERM: xterm-256color
      OPENCLAW_GATEWAY_TOKEN: \${OPENCLAW_GATEWAY_TOKEN}
      OPENROUTER_API_KEY: \${OPENROUTER_API_KEY:-}
      ZAI_API_KEY: \${ZAI_API_KEY:-}
      HA_URL: \${HA_URL:-}
      HA_TOKEN: \${HA_TOKEN:-}
      CLAUDE_AI_SESSION_KEY: \${CLAUDE_AI_SESSION_KEY}
      CLAUDE_WEB_SESSION_KEY: \${CLAUDE_WEB_SESSION_KEY}
      CLAUDE_WEB_COOKIE: \${CLAUDE_WEB_COOKIE}
    volumes:
      - ${home_volume}:/home/node
YAML

  for mount in "$@"; do
    validate_mount_spec "$mount"
    printf '      - %s\n' "$mount" >>"$EXTRA_COMPOSE_FILE"
  done

  cat >>"$EXTRA_COMPOSE_FILE" <<YAML
    ports:
      - "\${OPENCLAW_GATEWAY_PORT:-18789}:18789"
      - "\${OPENCLAW_BRIDGE_PORT:-18790}:18790"
    init: true
    restart: unless-stopped
    user: "0:0"
    command:
      [
        "node",
        "dist/index.js",
        "gateway",
        "--bind",
        "\${OPENCLAW_GATEWAY_BIND:-lan}",
        "--allow-unconfigured",
        "--port",
        "18789",
      ]

  openclaw-cli:
    image: \${OPENCLAW_IMAGE:-openclaw:local}
    user: "0:0"
    environment:
      HOME: /home/node
      TERM: xterm-256color
      OPENCLAW_GATEWAY_TOKEN: \${OPENCLAW_GATEWAY_TOKEN}
      OPENROUTER_API_KEY: \${OPENROUTER_API_KEY:-}
      ZAI_API_KEY: \${ZAI_API_KEY:-}
      HA_URL: \${HA_URL:-}
      HA_TOKEN: \${HA_TOKEN:-}
      BROWSER: echo
      CLAUDE_AI_SESSION_KEY: \${CLAUDE_AI_SESSION_KEY}
      CLAUDE_WEB_SESSION_KEY: \${CLAUDE_WEB_SESSION_KEY}
      CLAUDE_WEB_COOKIE: \${CLAUDE_WEB_COOKIE}
    volumes:
      - ${home_volume}:/home/node
YAML

  for mount in "$@"; do
    validate_mount_spec "$mount"
    printf '      - %s\n' "$mount" >>"$EXTRA_COMPOSE_FILE"
  done

  cat >>"$EXTRA_COMPOSE_FILE" <<'YAML'
    stdin_open: true
    user: "0:0"
    tty: true
    init: true
    entrypoint: ["node", "dist/index.js"]
    profiles:
      - cli
YAML

  # 如果是命名卷（不是路径），则需要声明 volumes
  if [[ -n "$home_volume" && "$home_volume" != *"/"* ]]; then
    validate_named_volume "$home_volume"
    cat >>"$EXTRA_COMPOSE_FILE" <<YAML
volumes:
  ${home_volume}:
YAML
  fi
}

VALID_MOUNTS=()
if [[ -n "$EXTRA_MOUNTS" ]]; then
  IFS=',' read -r -a mounts <<<"$EXTRA_MOUNTS"
  for mount in "${mounts[@]}"; do
    mount="${mount#"${mount%%[![:space:]]*}"}"
    mount="${mount%"${mount##*[![:space:]]}"}"
    if [[ -n "$mount" ]]; then
      VALID_MOUNTS+=("$mount")
    fi
  done
fi

if [[ -n "$HOME_VOLUME_NAME" || ${#VALID_MOUNTS[@]} -gt 0 ]]; then
  # Bash 3.2 + nounset treats "${array[@]}" on an empty array as unbound.
  if [[ ${#VALID_MOUNTS[@]} -gt 0 ]]; then
    write_extra_compose "$HOME_VOLUME_NAME" "${VALID_MOUNTS[@]}"
  else
    write_extra_compose "$HOME_VOLUME_NAME"
  fi
  COMPOSE_FILES+=("$EXTRA_COMPOSE_FILE")
fi
for compose_file in "${COMPOSE_FILES[@]}"; do
  COMPOSE_ARGS+=("-f" "$compose_file")
done

ENV_FILE="$ROOT_DIR/.env"
upsert_env() {
  local file="$1"
  shift
  local -a keys=("$@")
  local tmp
  tmp="$(mktemp)"
  # Use a delimited string instead of an associative array so the script
  # works with Bash 3.2 (macOS default) which lacks `declare -A`.
  local seen=" "

  if [[ -f "$file" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      local key="${line%%=*}"
      if [[ -z "$key" ]]; then
        printf '%s\n' "$line" >>"$tmp"
        continue
      fi
      local replaced=false
      for k in "${keys[@]}"; do
        if [[ "$key" == "$k" ]]; then
          if [[ -n "${!k:-}" ]]; then
            printf '%s=%s\n' "$k" "${!k}" >>"$tmp"
          else
            printf '%s\n' "$line" >>"$tmp"
          fi
          seen="$seen$k "
          replaced=true
          break
        fi
      done
      if [[ "$replaced" == false ]]; then
        printf '%s\n' "$line" >>"$tmp"
      fi
    done <"$file"
  fi

  for k in "${keys[@]}"; do
    if [[ "$seen" != *" $k "* && -n "${!k:-}" ]]; then
      printf '%s=%s\n' "$k" "${!k}" >>"$tmp"
    fi
  done

  mv "$tmp" "$file"
}

upsert_env "$ENV_FILE" \
  OPENCLAW_CONFIG_DIR \
  OPENCLAW_WORKSPACE_DIR \
  OPENCLAW_GATEWAY_PORT \
  OPENCLAW_GATEWAY_BIND \
  OPENCLAW_GATEWAY_TOKEN \
  OPENCLAW_IMAGE \
  OPENCLAW_EXTRA_MOUNTS \
  OPENCLAW_HOME_VOLUME \
  OPENCLAW_DOCKER_APT_PACKAGES \
  OPENROUTER_API_KEY \
  ZAI_API_KEY \
  HA_URL \
  HA_TOKEN

if [[ "$ACTION" == "stop" ]]; then
  echo "==> Stopping services"
  docker-compose "${COMPOSE_ARGS[@]}" down
  exit 0
fi

if [[ "$ACTION" == "restart" ]]; then
  echo "==> Restarting services"
  docker-compose "${COMPOSE_ARGS[@]}" down
  docker-compose "${COMPOSE_ARGS[@]}" up -d
  exit 0
fi

if [[ "$ACTION" == "exec" ]]; then
  echo "==> Executing bash in gateway container"
  docker exec -it openclaw_openclaw-gateway_1 bash
  exit 0
fi

#if [[ "$IMAGE_NAME" == "openclaw:local" ]]; then
#  echo "==> Building Docker image: $IMAGE_NAME"
#  docker build \
#    --build-arg "OPENCLAW_DOCKER_APT_PACKAGES=${OPENCLAW_DOCKER_APT_PACKAGES}" \
#    -t "$IMAGE_NAME" \
#    -f "$ROOT_DIR/Dockerfile" \
#    "$ROOT_DIR"
#else
#  echo "==> Pulling Docker image: $IMAGE_NAME"
#  if ! docker pull "$IMAGE_NAME"; then
#    echo "ERROR: Failed to pull image $IMAGE_NAME. Please check the image name and your access permissions." >&2
#    exit 1
#  fi
#fi
#"auth": {"mode": "token", "token": token},
echo ""
OPENCLAW_CONFIG_JSON="$OPENCLAW_CONFIG_DIR/openclaw.json"
if [[ ! -f "$OPENCLAW_CONFIG_JSON" ]]; then
  python3 - "$OPENCLAW_CONFIG_JSON" "$OPENCLAW_GATEWAY_TOKEN" <<'PY'
import json, sys

path = sys.argv[1]
token = sys.argv[2]

cfg = {
  "gateway": {
    "auth": {"mode": "none"},
	"bind": "lan",
	"controlUi": {
	  "allowInsecureAuth": True,
	  "dangerouslyDisableDeviceAuth": True,
	  "dangerouslyAllowHostHeaderOriginFallback":True,
	},
	"trustedProxies": ["172.0.0.0/8", "192.168.31.0/24"],
  },
  "agents": {
    "defaults": {
      "model": {"primary": "openrouter/openrouter/free"}
    }
  }
}
with open(path, "w") as f:
  json.dump(cfg, f, indent=2)
print(f"Wrote {path}")
PY
else
  echo "==> Reusing existing $OPENCLAW_CONFIG_JSON"
fi

echo ""
echo "==> Starting"
docker-compose "${COMPOSE_ARGS[@]}" up -d openclaw-gateway

COMPOSE_HINT="docker-compose"
for compose_file in "${COMPOSE_FILES[@]}"; do
  COMPOSE_HINT+=" -f ${compose_file}"
done

echo ""
echo "Gateway running with host port mapping."
echo "Config: $OPENCLAW_CONFIG_DIR"
echo "Workspace: $OPENCLAW_WORKSPACE_DIR"
echo "Token: $OPENCLAW_GATEWAY_TOKEN"
echo ""
echo "Commands:"
echo "  ./deploy.sh --logs     tail all logs"
echo "  ./deploy.sh --stop     stop all containers"
echo "  ./deploy.sh --restart  rebuild & restart"
echo "  ./deploy.sh --exec     exec bash into gateway container"
echo "  ${COMPOSE_HINT} --profile cli run --rm openclaw-cli channels add --channel telegram --token <token>"
