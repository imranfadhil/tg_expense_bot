#!/usr/bin/env bash
set -euo pipefail

# ===================================================================
#  backup.sh - Zero-downtime hot backup of remote PostgreSQL database
#  Uses pg_dump inside the running tg_expense_db container to take a
#  consistent MVCC snapshot without locking tables or stopping the bot.
#
#  Usage:
#    ./backup.sh                 Download timestamped SQL dump to ../../backups/
#    ./backup.sh --to-local-db   Also restore dump into local tg_expense_db container
# ===================================================================

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$DEPLOY_DIR/../.." && pwd)"
cd "$DEPLOY_DIR"

if [ ! -f "$DEPLOY_DIR/config.sh" ]; then
    echo "[backup] config.sh not found. Copy config.example.sh to config.sh first."
    exit 1
fi
# shellcheck source=config.sh
source "$DEPLOY_DIR/config.sh"

POSTGRES_USER="${POSTGRES_USER:-expense_user}"
POSTGRES_DB="${POSTGRES_DB:-family_expenses}"

echo
echo "==============================================================="
echo "   TELEGRAM EXPENSE BOT - REMOTE POSTGRESQL BACKUP"
echo "==============================================================="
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

if [ ! -f "$KEY_FILE" ]; then
    echo "[ERROR] SSH key not found: $KEY_FILE"
    exit 1
fi

SSH_OPTS=(
    -o StrictHostKeyChecking=accept-new
    -o ConnectTimeout=15
    -i "$KEY_FILE"
)

# -- Generate local timestamp (YYYYMMDD_HHMMSS) ---------------------
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
BACKUP_DIR="$PROJECT_ROOT/backups"
mkdir -p "$BACKUP_DIR"

BACKUP_FILE="$BACKUP_DIR/expense_${TIMESTAMP}.sql"
LATEST_FILE="$BACKUP_DIR/expense_latest.sql"
REMOTE_TMP="$REMOTE_DIR/expense.backup.tmp.sql"

echo "[1/3] Creating hot PostgreSQL snapshot on $DROPLET_NAME ($PUBLIC_IP)..."
set +e
ssh "${SSH_OPTS[@]}" "root@$PUBLIC_IP" \
    "if docker ps --format '{{.Names}}' | grep -q '^tg_expense_db$'; then docker exec tg_expense_db pg_dump -U $(printf '%q' "$POSTGRES_USER") -d $(printf '%q' "$POSTGRES_DB") --clean --if-exists --no-owner --no-privileges > $(printf '%q' "$REMOTE_TMP") && [ -s $(printf '%q' "$REMOTE_TMP") ]; else exit 2; fi"
DUMP_RC=$?
set -e

if [ "$DUMP_RC" -eq 2 ]; then
    echo "[ERROR] Remote container tg_expense_db is not running on droplet."
    exit 1
fi
if [ "$DUMP_RC" -ne 0 ]; then
    echo "[ERROR] Failed to create remote PostgreSQL dump."
    ssh "${SSH_OPTS[@]}" "root@$PUBLIC_IP" "rm -f $(printf '%q' "$REMOTE_TMP")" >/dev/null 2>&1 || true
    exit 1
fi
echo "[OK] Snapshot created."

echo "[2/3] Downloading snapshot to local backups folder..."
set +e
scp "${SSH_OPTS[@]}" "root@$PUBLIC_IP:$REMOTE_TMP" "$BACKUP_FILE"
SCP_RC=$?
set -e

# Clean up temporary snapshot on droplet
ssh "${SSH_OPTS[@]}" "root@$PUBLIC_IP" "rm -f $(printf '%q' "$REMOTE_TMP")" >/dev/null 2>&1 || true

if [ "$SCP_RC" -ne 0 ]; then
    echo "[ERROR] Failed to download database backup via scp."
    exit 1
fi

cp "$BACKUP_FILE" "$LATEST_FILE"
echo "[OK] Saved timestamped backup: $BACKUP_FILE"
echo "[OK] Updated latest pointer:   $LATEST_FILE"

echo "[3/3] Verifying local PostgreSQL backup integrity..."
FILE_SIZE="$(wc -c < "$BACKUP_FILE" | tr -d '[:space:]') bytes"
echo "[OK] Backup file size: $FILE_SIZE"

ARG="${1:-}"
if [ "${ARG,,}" = "--to-local-db" ] || [ "${ARG,,}" = "--to-local-data" ]; then
    echo
    echo "[INFO] Restoring backup into local tg_expense_db container..."
    if ! docker ps --format "{{.Names}}" | grep -iqx "tg_expense_db"; then
        echo "[WARN] Local container tg_expense_db is not running. Start it with: docker compose up -d db"
    else
        if ! docker exec -i tg_expense_db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" < "$BACKUP_FILE" >/dev/null; then
            echo "[ERROR] Failed to restore backup into local tg_expense_db container."
            exit 1
        fi
        echo "[OK] Restored backup into local tg_expense_db container ($POSTGRES_DB)."
    fi
fi

echo
echo "==============================================================="
echo "   BACKUP COMPLETE"
echo "   File:   $BACKUP_FILE"
echo "   Latest: $LATEST_FILE"
echo "==============================================================="
