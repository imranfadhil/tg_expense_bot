#!/usr/bin/env bash
# ===================================================================
#  DigitalOcean deployment config for Telegram Family Expense Bot
#  Copy this file to  config.sh  and fill in your values.
#  config.sh is gitignored so your secrets stay local.
#
#  Prereq: doctl installed & authenticated  ->  doctl auth init
# ===================================================================

# ---- Project (Isolated from other apps on the same droplet) ----
PROJECT_NAME="tg-expense-bot"
# Isolated directory on the droplet where this bot lives
REMOTE_DIR="/opt/tg_expense_bot"

# ---- Shared Droplet (Existing DigitalOcean Droplet) ----
DROPLET_NAME="pemuda-surau-server"
REGION="sgp1"
SIZE="s-1vcpu-2gb"
IMAGE="docker-20-04"

# ---- SSH Key (Existing key authorized on the droplet) ----
KEY_NAME="pemuda-surau-do-key"
KEY_FILE="$HOME/.ssh/$KEY_NAME"
PUB_FILE="$HOME/.ssh/$KEY_NAME.pub"

# ---- Telegram Expense Bot Config ----
# Create a NEW bot with @BotFather -> /newbot and paste its token here
# (or leave blank here to read BOT_TOKEN from the root .env file)
BOT_TOKEN=""

# Secret Passphrase / PIN required for users to unlock the bot
# (or leave blank here to read BOT_PASSPHRASE from the root .env file)
BOT_PASSPHRASE=""

# Default currency symbol for new households (e.g. $, RM, S$)
DEFAULT_CURRENCY="RM"

# Timezone for monthly boundaries (e.g. Asia/Kuala_Lumpur or Asia/Singapore)
TIMEZONE="Asia/Kuala_Lumpur"

# Internal PostgreSQL database settings (isolated inside tg_expense_db container)
POSTGRES_USER="expense_user"
POSTGRES_DB="family_expenses"

# Telegram Mini App Live Dashboard (FastAPI - uses 8090 to avoid port 8080 collision)
# Leave WEBAPP_URL blank to use the built-in Cloudflare HTTPS Quick Tunnel automatically
WEBAPP_PORT="8090"
WEBAPP_URL=""
