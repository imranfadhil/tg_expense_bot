#!/usr/bin/env bash
set -euo pipefail

# ===================================================================
#  destroy.sh - Tear down ONLY the Telegram Expense Bot stack
#  SAFE FOR SHARED DROPLETS: This script NEVER deletes the droplet
#  or SSH key. It only stops and removes the tg_expense_bot containers,
#  volumes, and $REMOTE_DIR (/opt/tg_expense_bot), leaving all other
#  running containers on $DROPLET_NAME completely untouched.
# ===================================================================

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DEPLOY_DIR"

if [ ! -f "$DEPLOY_DIR/config.sh" ]; then
    echo "[destroy] config.sh not found."
    exit 1
fi
# shellcheck source=config.sh
source "$DEPLOY_DIR/config.sh"

echo
echo "==============================================================="
echo "   REMOVE TELEGRAM EXPENSE BOT FROM $DROPLET_NAME"
echo "   Target Directory: $REMOTE_DIR"
echo "   NOTE: The droplet itself and other apps (/opt/pemuda_surau)"
echo "         will NOT be touched."
echo "==============================================================="
echo

read -r -p "Type REMOVE to stop and delete $REMOTE_DIR (and its DB volume): " CONFIRM
if [ "$CONFIRM" != "REMOVE" ]; then
    echo "Aborted."
    exit 0
fi

IP_CACHE_FILE="${TMPDIR:-/tmp}/${PROJECT_NAME}-do-ip.txt"
PUBLIC_IP=""
if [ -f "$IP_CACHE_FILE" ]; then
    PUBLIC_IP="$(tr -d '[:space:]' < "$IP_CACHE_FILE")"
fi
if [ -z "$PUBLIC_IP" ]; then
    PUBLIC_IP="$(doctl compute droplet get "$DROPLET_NAME" --format PublicIPv4 --no-header 2>/dev/null | tr -d '[:space:]' || true)"
fi
if [ -z "$PUBLIC_IP" ]; then
    echo "[ERROR] Could not resolve droplet IP for $DROPLET_NAME."
    exit 1
fi

if [ ! -f "$KEY_FILE" ]; then
    echo "[ERROR] SSH key not found: $KEY_FILE"
    exit 1
fi

SSH_OPTS=(
    -o StrictHostKeyChecking=accept-new
    -o ConnectTimeout=15
    -i "$KEY_FILE"
)

echo "[1/2] Stopping and removing tg_expense_bot containers and volume..."
if ! ssh "${SSH_OPTS[@]}" "root@$PUBLIC_IP" \
    "if [ -d $(printf '%q' "$REMOTE_DIR") ]; then cd $(printf '%q' "$REMOTE_DIR") && docker compose -p tg_expense_bot down -v --rmi local && cd / && rm -rf $(printf '%q' "$REMOTE_DIR"); fi"; then
    echo "[WARN] Failed to cleanly remove remote stack. Check via SSH."
    exit 1
fi
echo "[OK] Removed $REMOTE_DIR and tg_expense_bot containers/volumes."

echo
echo "[2/2] Remaining containers still running on $DROPLET_NAME:"
ssh "${SSH_OPTS[@]}" "root@$PUBLIC_IP" "docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'"

rm -f "$IP_CACHE_FILE"

echo
echo "==============================================================="
echo "   TEARDOWN COMPLETE (Shared droplet & other apps preserved)"
echo "==============================================================="
