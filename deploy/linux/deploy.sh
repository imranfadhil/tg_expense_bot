#!/usr/bin/env bash
set -euo pipefail

# ===================================================================
#  deploy.sh - Deploy Telegram Family Expense Bot to DigitalOcean
#  Reuses existing droplet ($DROPLET_NAME) if present, and deploys
#  the bot into an isolated directory ($REMOTE_DIR) and isolated
#  Docker Compose project (tg_expense_bot).
# ===================================================================

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DEPLOY_DIR"

if [ ! -f "$DEPLOY_DIR/config.sh" ]; then
    echo "[deploy] config.sh not found - copying from config.example.sh"
    cp "$DEPLOY_DIR/config.example.sh" "$DEPLOY_DIR/config.sh"
    echo "[deploy] Please set BOT_TOKEN in deploy/linux/config.sh (or root .env), then re-run deploy.sh."
    exit 1
fi
# shellcheck source=config.sh
source "$DEPLOY_DIR/config.sh"

echo
echo "==============================================================="
echo "   TELEGRAM FAMILY EXPENSE BOT - DIGITALOCEAN DEPLOY"
echo "==============================================================="
echo

# -- Prerequisites --------------------------------------------------
if ! command -v doctl >/dev/null 2>&1; then
    echo "[ERROR] doctl not found. Install: https://docs.digitalocean.com/reference/doctl/how-to/install/"
    exit 1
fi
if ! doctl account get >/dev/null 2>&1; then
    echo "[ERROR] doctl not authenticated. Run: doctl auth init"
    exit 1
fi
echo "[OK] doctl authenticated."

# -- Step 1: Ensure local SSH key + register with DO ----------------
echo
echo "[1/4] Checking SSH key ($KEY_FILE)..."
if [ ! -f "$KEY_FILE" ]; then
    mkdir -p "$(dirname "$KEY_FILE")"
    chmod 700 "$(dirname "$KEY_FILE")"
    if ! ssh-keygen -t ed25519 -N "" -f "$KEY_FILE" -C "$KEY_NAME"; then
        echo "[ERROR] ssh-keygen failed."
        exit 1
    fi
    echo "[OK] Key generated: $KEY_FILE"
else
    echo "[OK] Local key exists: $KEY_FILE"
fi

KEY_FP=""
while read -r name fp; do
    if [ "${name,,}" = "${KEY_NAME,,}" ]; then
        KEY_FP="$fp"
        break
    fi
done < <(doctl compute ssh-key list --format Name,FingerPrint --no-header)

if [ -n "$KEY_FP" ]; then
    echo "[OK] SSH key registered with DO (by name)."
else
    LOCAL_FP="$(ssh-keygen -lf "$PUB_FILE" -E md5 | awk '{print $2}' | sed 's/^MD5://')"
    while read -r _ fp; do
        if [ "${fp,,}" = "${LOCAL_FP,,}" ]; then
            KEY_FP="$fp"
            break
        fi
    done < <(doctl compute ssh-key list --format Name,FingerPrint --no-header)

    if [ -n "$KEY_FP" ]; then
        echo "[OK] SSH key registered with DO (matched by fingerprint)."
    else
        if ! doctl compute ssh-key import "$KEY_NAME" --public-key-file "$PUB_FILE" >/dev/null; then
            echo "[ERROR] Failed to import SSH key to DO."
            exit 1
        fi
        while read -r name fp; do
            if [ "${name,,}" = "${KEY_NAME,,}" ]; then
                KEY_FP="$fp"
                break
            fi
        done < <(doctl compute ssh-key list --format Name,FingerPrint --no-header)
    fi
fi

# -- Step 2: Check existing droplet (or create if new) --------------
echo
echo "[2/4] Checking target droplet ($DROPLET_NAME)..."

EXISTING_DROPLET=0
if doctl compute droplet get "$DROPLET_NAME" >/dev/null 2>&1; then
    EXISTING_DROPLET=1
    echo "[OK] Reusing existing droplet: $DROPLET_NAME (existing containers will NOT be touched)"
else
    echo "[INFO] Droplet $DROPLET_NAME not found - creating new droplet..."
    if ! doctl compute droplet create "$DROPLET_NAME" \
        --region "$REGION" \
        --size "$SIZE" \
        --image "$IMAGE" \
        --ssh-keys "$KEY_FP" \
        --wait; then
        echo "[ERROR] Droplet creation failed."
        exit 1
    fi
    echo "[OK] Droplet created: $DROPLET_NAME"
fi

# -- Step 3: Resolve public IP --------------------------------------
echo
echo "[3/4] Resolving public IP..."
PUBLIC_IP="$(doctl compute droplet get "$DROPLET_NAME" --format PublicIPv4 --no-header | tr -d '[:space:]')"
if [ -z "$PUBLIC_IP" ]; then
    echo "[ERROR] Could not resolve droplet public IP."
    exit 1
fi
echo "[OK] Public IP: $PUBLIC_IP"
IP_CACHE_FILE="${TMPDIR:-/tmp}/${PROJECT_NAME}-do-ip.txt"
printf '%s\n' "$PUBLIC_IP" > "$IP_CACHE_FILE"

if [ "$EXISTING_DROPLET" -eq 0 ]; then
    echo
    echo "[INFO] Waiting 45s for newly created droplet to finish booting..."
    sleep 45
fi

# -- Step 4: Push code and start isolated stack ---------------------
echo
echo "[4/4] Deploying Telegram Expense Bot to $REMOTE_DIR..."
if ! "$DEPLOY_DIR/sync.sh" --from-deploy; then
    echo "[ERROR] Deployment sync failed."
    exit 1
fi

echo
echo "==============================================================="
echo "   TELEGRAM EXPENSE BOT DEPLOY COMPLETE"
echo "==============================================================="
echo "   Droplet:     $DROPLET_NAME ($PUBLIC_IP)"
echo "   Remote Dir:  $REMOTE_DIR"
echo "   Containers:  tg_expense_bot, tg_expense_db"
echo "   SSH:         ssh -i \"$KEY_FILE\" root@$PUBLIC_IP"
echo "   Logs:        ssh -i \"$KEY_FILE\" root@$PUBLIC_IP \"cd $REMOTE_DIR && docker compose logs -f bot\""
echo "==============================================================="
