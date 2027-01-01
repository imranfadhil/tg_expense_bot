#!/usr/bin/env bash
set -euo pipefail

# ===================================================================
#  sync.sh - Push Telegram Expense Bot to DigitalOcean droplet
#  Deploys into $REMOTE_DIR (/opt/tg_expense_bot) as an isolated
#  Docker Compose project without touching existing containers.
#
#  Usage:
#    ./sync.sh                push code + restart bot containers
#    ./sync.sh --restart      force docker rebuild
#    ./sync.sh --from-deploy  called by deploy.sh (first push)
# ===================================================================

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$DEPLOY_DIR/../.." && pwd)"
cd "$DEPLOY_DIR"

if [ ! -f "$DEPLOY_DIR/config.sh" ]; then
    echo "[sync] config.sh not found. Copy config.example.sh to config.sh first."
    exit 1
fi
# shellcheck source=config.sh
source "$DEPLOY_DIR/config.sh"

BOT_TOKEN="${BOT_TOKEN:-}"
BOT_PASSPHRASE="${BOT_PASSPHRASE:-}"
WEBAPP_PORT="${WEBAPP_PORT:-8090}"
WEBAPP_URL="${WEBAPP_URL:-}"

# Fallback: if BOT_TOKEN or BOT_PASSPHRASE is not set in config.sh, try reading from ../../.env
if [ -f "$PROJECT_ROOT/.env" ]; then
    while IFS='=' read -r key value || [ -n "${key:-}" ]; do
        key="${key%$'\r'}"
        value="${value%$'\r'}"
        case "$key" in
            BOT_TOKEN)
                if [ -z "$BOT_TOKEN" ]; then
                    BOT_TOKEN="$value"
                fi
                ;;
            BOT_PASSPHRASE)
                if [ -z "$BOT_PASSPHRASE" ]; then
                    BOT_PASSPHRASE="$value"
                fi
                ;;
        esac
    done < "$PROJECT_ROOT/.env"
fi

if [ -z "$BOT_TOKEN" ]; then
    echo "[ERROR] BOT_TOKEN is not set in deploy/linux/config.sh or .env."
    echo "        Paste your @BotFather token into deploy/linux/config.sh (BOT_TOKEN=...) and re-run."
    exit 1
fi
if [ "$BOT_TOKEN" = "1234567890:AAH_your_telegram_bot_token_here" ]; then
    echo "[ERROR] BOT_TOKEN is still set to the example placeholder."
    echo "        Paste your real @BotFather token into deploy/linux/config.sh and re-run."
    exit 1
fi

BUILD=0
case "${1:-}" in
    --restart|--from-deploy)
        BUILD=1
        ;;
esac

echo
echo "=== SYNC - Telegram Family Expense Bot ($DROPLET_NAME) ==="
echo

# -- Resolve public IP ----------------------------------------------
IP_CACHE_FILE="${TMPDIR:-/tmp}/${PROJECT_NAME}-do-ip.txt"
PUBLIC_IP=""
if [ -f "$IP_CACHE_FILE" ]; then
    PUBLIC_IP="$(tr -d '[:space:]' < "$IP_CACHE_FILE")"
fi
if [ -z "$PUBLIC_IP" ]; then
    PUBLIC_IP="$(doctl compute droplet get "$DROPLET_NAME" --format PublicIPv4 --no-header 2>/dev/null | tr -d '[:space:]' || true)"
fi
if [ -z "$PUBLIC_IP" ]; then
    echo "[ERROR] Could not resolve IP for droplet $DROPLET_NAME."
    echo "        Ensure doctl is authenticated: doctl auth init"
    exit 1
fi
echo "[INFO] Target Droplet: $DROPLET_NAME ($PUBLIC_IP)"
echo "[INFO] Remote Path:    $REMOTE_DIR (isolated from other apps)"

if [ ! -f "$KEY_FILE" ]; then
    echo "[ERROR] SSH key not found: $KEY_FILE"
    exit 1
fi

SSH_OPTS=(
    -o StrictHostKeyChecking=accept-new
    -o ConnectTimeout=15
    -o ServerAliveInterval=5
    -o ServerAliveCountMax=3
    -i "$KEY_FILE"
)
SSH_RETRIES=5

ssh_run() {
    local remote_cmd="$1"
    local attempt=0
    while true; do
        attempt=$((attempt + 1))
        if ssh "${SSH_OPTS[@]}" "root@$PUBLIC_IP" "$remote_cmd" </dev/null; then
            return 0
        fi
        if [ "$attempt" -ge "$SSH_RETRIES" ]; then
            return 1
        fi
        echo "[WARN] SSH attempt $attempt/$SSH_RETRIES failed - retrying..."
        sleep 4
    done
}

ssh_pipe() {
    local local_file="$1"
    local remote_cmd="$2"
    local attempt=0
    while true; do
        attempt=$((attempt + 1))
        if ssh "${SSH_OPTS[@]}" "root@$PUBLIC_IP" "$remote_cmd" < "$local_file"; then
            return 0
        fi
        if [ "$attempt" -ge "$SSH_RETRIES" ]; then
            return 1
        fi
        echo "[WARN] SSH attempt $attempt/$SSH_RETRIES failed - retrying..."
        sleep 4
    done
}

ARCHIVE_FILE="${TMPDIR:-/tmp}/${PROJECT_NAME}.tar"
ENV_TMP="${TMPDIR:-/tmp}/${PROJECT_NAME}-configure-env.sh"
cleanup() {
    rm -f "$ARCHIVE_FILE" "$ENV_TMP"
}
trap cleanup EXIT

# -- Package code (exclude .venv, .git, tests, deploy, .env) --------
echo "[1/5] Packaging project..."
rm -f "$ARCHIVE_FILE"
if ! tar -C "$PROJECT_ROOT" -cf "$ARCHIVE_FILE" \
    --exclude=".venv" \
    --exclude="venv" \
    --exclude="__pycache__" \
    --exclude=".pytest_cache" \
    --exclude=".git" \
    --exclude=".env" \
    --exclude="deploy" \
    --exclude="tests" \
    --exclude="backups" \
    --exclude="postgres_data" \
    --exclude="*.sql" \
    --exclude="*.pyc" \
    --exclude="*.log" \
    .; then
    echo "[ERROR] tar packaging failed."
    exit 1
fi
echo "[OK] Packaged."

# -- Copy to droplet ------------------------------------------------
echo "[2/5] Ensuring isolated remote directory exists ($REMOTE_DIR)..."
if ! ssh_run "mkdir -p $(printf '%q' "$REMOTE_DIR")"; then
    echo "[ERROR] Could not create remote directory $REMOTE_DIR."
    exit 1
fi
echo "[OK] Remote directory ready."

echo "[3/5] Uploading archive to droplet..."
if ! ssh_pipe "$ARCHIVE_FILE" "cat > $(printf '%q' "$REMOTE_DIR/app.tar")"; then
    echo "[ERROR] Upload failed."
    exit 1
fi
rm -f "$ARCHIVE_FILE"
echo "[OK] Uploaded."

# -- Extract + configure .env ---------------------------------------
echo "[4/5] Extracting and configuring $REMOTE_DIR/.env..."
if ! ssh_run "cd $(printf '%q' "$REMOTE_DIR") && tar -xf app.tar && rm -f app.tar"; then
    echo "[ERROR] Extraction failed."
    exit 1
fi

tr -d '\r' < "$DEPLOY_DIR/../configure-env.sh" > "$ENV_TMP"
if [ ! -s "$ENV_TMP" ]; then
    echo "[ERROR] Could not prepare configure-env.sh."
    exit 1
fi

REMOTE_ENV_CMD="bash -s -- $(printf '%q ' \
    "$REMOTE_DIR" \
    "$BOT_TOKEN" \
    "$DEFAULT_CURRENCY" \
    "$TIMEZONE" \
    "$POSTGRES_USER" \
    "$POSTGRES_DB" \
    "$BOT_PASSPHRASE" \
    "$WEBAPP_PORT" \
    "$WEBAPP_URL")"

if ! ssh_pipe "$ENV_TMP" "$REMOTE_ENV_CMD"; then
    echo "[ERROR] Failed to configure remote .env."
    exit 1
fi
rm -f "$ENV_TMP"
echo "[OK] Environment configured."

# -- Start ONLY tg_expense_bot containers ---------------------------
echo "[5/5] Starting tg_expense_bot containers..."
REMOTE_CMD="cd $(printf '%q' "$REMOTE_DIR") && docker compose -p tg_expense_bot up -d"
if [ "$BUILD" -eq 1 ]; then
    REMOTE_CMD="$REMOTE_CMD --build"
fi

if ! ssh_run "$REMOTE_CMD"; then
    echo "[ERROR] Remote docker compose up failed. Check the droplet:"
    echo "        ssh -i \"$KEY_FILE\" root@$PUBLIC_IP"
    exit 1
fi

echo
echo "[OK] Sync complete!"
if [ "$BUILD" -eq 1 ]; then
    echo "[OK] Bot image built and started."
fi

echo
echo "[INFO] Expense Bot stack status ($REMOTE_DIR):"
ssh_run "cd $(printf '%q' "$REMOTE_DIR") && docker compose -p tg_expense_bot ps"

echo
echo "[INFO] All running containers on droplet $DROPLET_NAME (verifying existing apps are untouched):"
ssh_run "docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'"

echo
echo "[INFO] Recent bot logs:"
ssh_run "cd $(printf '%q' "$REMOTE_DIR") && docker compose -p tg_expense_bot logs --tail=15 bot"
