#!/usr/bin/env bash
# Rizz test server – step 2 of 2: download the code, settings, start.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Please run with sudo."; exit 1; }
R=/opt/rizz
GIT_SSH="ssh -i $R/.ssh/id_ed25519 -o IdentitiesOnly=yes -o UserKnownHostsFile=$R/.ssh/known_hosts"

echo "== Rizz test server: step 2 of 2 =="
if ! runuser -u rizz -- env GIT_SSH_COMMAND="$GIT_SSH" git ls-remote -q git@github.com:us-crypto/rizz-app.git HEAD >/dev/null 2>&1; then
  echo "GitHub does not accept the key yet. Add it as a deploy key, then run this again."; exit 1
fi

if [ ! -d "$R/app/.git" ]; then
  echo "Downloading the Rizz server code..."
  cd "$R"
  runuser -u rizz -- git -c core.sshCommand="$GIT_SSH" clone -q --depth 1 --filter=blob:none --sparse git@github.com:us-crypto/rizz-app.git app
  cd "$R/app"
  runuser -u rizz -- git config core.sshCommand "$GIT_SSH"
  runuser -u rizz -- git sparse-checkout set server
fi
echo "Installing (low priority)..."
cd "$R/app/server"
runuser -u rizz -- env PATH="$R/node/bin:$PATH" nice -n 19 npm ci --omit=dev --no-audit --no-fund --loglevel=error

if [ ! -s "$R/rizz.env" ]; then
  echo
  echo "Your email for the owner account (badge + unlimited). Press Enter to skip:"
  read -r OWNER_EMAIL </dev/tty || OWNER_EMAIL=""
  ADMIN_PW="rizz-$(openssl rand -hex 4)"
  cat > "$R/rizz.env" <<ENV
PORT=3100
PUBLIC_URL=https://remold-coliseum-handiwork.ngrok-free.dev
DATA_DIR=$R/data
UPLOAD_DIR=$R/uploads
JWT_SECRET=$(openssl rand -hex 32)
HASH_PEPPER=$(openssl rand -hex 32)
ADMIN_EMAIL=admin@rizz.app
ADMIN_PASSWORD=$ADMIN_PW
FOUNDER_EMAIL=$OWNER_EMAIL
DEV_SHOW_CODES=true
TEST_PAYMENTS=true
ZARINPAL_SANDBOX=true
UPDATE_MANIFEST_URL=https://raw.githubusercontent.com/us-crypto/rizz-updates/main/latest.json
UPDATE_APK_FROM=github
ENV
  echo "$ADMIN_PW" > "$R/state/admin-password.txt"
fi
chown -R rizz:rizz "$R"; chmod 600 "$R/rizz.env" "$R/state/admin-password.txt"

systemctl enable -q --now rizz-ngrok.service rizz.service rizz-guard.timer rizz-update.timer
echo "Starting..."; sleep 8
if curl -fsS -m 5 http://127.0.0.1:3100/health >/dev/null; then echo "Rizz server: running"; else echo "Rizz server: NOT answering yet – see: journalctl -u rizz -n 30"; fi
if systemctl is-active -q rizz-ngrok.service; then echo "ngrok: running"; else echo "ngrok: NOT running – close ngrok on your laptop, then: sudo systemctl restart rizz-ngrok"; fi
echo
echo "================ DONE ================"
echo "App / health check: https://remold-coliseum-handiwork.ngrok-free.dev/health"
echo "Admin:              https://remold-coliseum-handiwork.ngrok-free.dev/admin"
echo "Admin login:        admin@rizz.app  /  $(cat $R/state/admin-password.txt)"
echo "Memory limit:       128 MB (Rizz + ngrok), pauses itself when a build needs the RAM"
