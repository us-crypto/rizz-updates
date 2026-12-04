#!/usr/bin/env bash
# Rizz test server – step 1 of 2.
# Installs everything into /opt/rizz only (own Node + ngrok, nothing system-wide),
# with hard limits so app builds always come first.
#   curl -fsSL https://raw.githubusercontent.com/us-crypto/rizz-updates/main/server-setup/install.sh | sudo bash
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Please run with sudo."; exit 1; }

R=/opt/rizz
NGROK_DOMAIN=remold-coliseum-handiwork.ngrok-free.dev
PORT=3100
case "$(uname -m)" in
  x86_64) NODE_ARCH=linux-x64; NGROK_ARCH=amd64 ;;
  aarch64|arm64) NODE_ARCH=linux-arm64; NGROK_ARCH=arm64 ;;
  *) echo "Unsupported CPU: $(uname -m)"; exit 1 ;;
esac

echo "== Rizz test server: step 1 of 2 =="
command -v git >/dev/null || { apt-get update -qq && apt-get install -y -qq git >/dev/null; }

id rizz >/dev/null 2>&1 || useradd --system --home-dir "$R" --shell /usr/sbin/nologin rizz
mkdir -p "$R"/{bin,data,uploads,state,.ssh}

# --- Node 22 (private copy, does not touch the system or the builds) ---
if [ ! -x "$R/node/bin/node" ]; then
  echo "Downloading Node 22..."
  FILE=$(curl -fsSL https://nodejs.org/dist/latest-v22.x/SHASUMS256.txt | awk "/${NODE_ARCH}.tar.xz\$/ {print \$2}")
  curl -fsSL "https://nodejs.org/dist/latest-v22.x/$FILE" -o /tmp/rizz-node.tar.xz
  mkdir -p "$R/node" && tar -xJf /tmp/rizz-node.tar.xz -C "$R/node" --strip-components=1 && rm -f /tmp/rizz-node.tar.xz
fi
echo "Node: $("$R/node/bin/node" -v)"

# --- ngrok (private copy) ---
if [ ! -x "$R/bin/ngrok" ]; then
  echo "Downloading ngrok..."
  curl -fsSL "https://bin.equinox.io/c/bNyj1mQVY4c/ngrok-v3-stable-linux-${NGROK_ARCH}.tgz" -o /tmp/rizz-ngrok.tgz
  tar -xzf /tmp/rizz-ngrok.tgz -C "$R/bin" && rm -f /tmp/rizz-ngrok.tgz
fi
if [ ! -s "$R/ngrok.yml" ]; then
  echo
  echo "Paste your ngrok authtoken (from https://dashboard.ngrok.com/get-started/your-authtoken) and press Enter:"
  read -r TOKEN </dev/tty
  "$R/bin/ngrok" config add-authtoken "$TOKEN" --config "$R/ngrok.yml" >/dev/null
fi

# --- read-only key for the private rizz-app repository ---
[ -f "$R/.ssh/id_ed25519" ] || ssh-keygen -q -t ed25519 -N "" -C "rizz-test-server" -f "$R/.ssh/id_ed25519"
ssh-keyscan -t ed25519 github.com 2>/dev/null > "$R/.ssh/known_hosts"

# --- limits: Rizz + ngrok together get at most 128 MB RAM and the lowest CPU/disk priority ---
cat > /etc/systemd/system/rizz.slice <<UNIT
[Unit]
Description=Rizz test server (lowest priority, 128 MB max)
[Slice]
MemoryMax=128M
MemorySwapMax=0
CPUWeight=1
IOWeight=1
UNIT

cat > /etc/systemd/system/rizz.service <<UNIT
[Unit]
Description=Rizz test server
After=network-online.target
[Service]
User=rizz
Slice=rizz.slice
WorkingDirectory=$R/app/server
EnvironmentFile=$R/rizz.env
Environment=NODE_OPTIONS=--max-old-space-size=48
ExecStart=$R/node/bin/node --no-warnings src/index.js
Nice=19
CPUSchedulingPolicy=idle
IOSchedulingClass=idle
OOMScoreAdjust=1000
Restart=on-failure
RestartSec=30
UNIT

cat > /etc/systemd/system/rizz-ngrok.service <<UNIT
[Unit]
Description=Rizz test server address (ngrok)
After=network-online.target
[Service]
User=rizz
Slice=rizz.slice
ExecStart=$R/bin/ngrok http --url=$NGROK_DOMAIN $PORT --config $R/ngrok.yml --log stdout --log-level warn
Nice=19
CPUSchedulingPolicy=idle
IOSchedulingClass=idle
OOMScoreAdjust=1000
Restart=on-failure
RestartSec=60
UNIT

# --- guard: when a build needs the memory, Rizz and ngrok stop completely; they come back after the build ---
cat > "$R/bin/rizz-guard" <<'SH'
#!/usr/bin/env bash
FLAG=/opt/rizz/state/paused
AVAIL=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
# A build is running only while a GitHub runner job is active (idle Gradle helpers left behind don't count).
BUILDING=0; pgrep -f 'Runner.Worker' >/dev/null && BUILDING=1
if [ "$AVAIL" -lt 800 ]; then
  if systemctl is-active -q rizz.service || systemctl is-active -q rizz-ngrok.service; then
    systemctl stop rizz.service rizz-ngrok.service
    touch "$FLAG"; logger -t rizz-guard "Rizz paused: only ${AVAIL} MB RAM free (build has priority)"
  fi
  exit 0
fi
if [ -f "$FLAG" ] && [ "$BUILDING" = 0 ] && [ "$AVAIL" -gt 1000 ]; then
  rm -f "$FLAG"; systemctl start rizz-ngrok.service rizz.service
  logger -t rizz-guard "Rizz started again (${AVAIL} MB RAM free, no build running)"
fi
SH

# --- auto-update: every 15 min, pull new server code from GitHub (never during a build) ---
cat > "$R/bin/rizz-update" <<'SH'
#!/usr/bin/env bash
set -e
R=/opt/rizz
[ -f "$R/state/paused" ] && exit 0
pgrep -f 'Runner.Worker|GradleDaemon|gradlew' >/dev/null && exit 0
[ "$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)" -gt 1200 ] || exit 0
cd "$R/app"
OLD=$(runuser -u rizz -- git rev-parse HEAD)
runuser -u rizz -- git fetch -q --depth 1 origin main
NEW=$(runuser -u rizz -- git rev-parse FETCH_HEAD)
[ "$OLD" = "$NEW" ] && exit 0
LOCK_OLD=$(runuser -u rizz -- git rev-parse HEAD:server/package-lock.json 2>/dev/null || echo none)
runuser -u rizz -- git reset -q --hard FETCH_HEAD
LOCK_NEW=$(runuser -u rizz -- git rev-parse HEAD:server/package-lock.json 2>/dev/null || echo none)
if [ "$LOCK_OLD" != "$LOCK_NEW" ] || [ ! -d "$R/app/server/node_modules" ]; then
  cd "$R/app/server" && runuser -u rizz -- env PATH="$R/node/bin:$PATH" npm ci --omit=dev --no-audit --no-fund --loglevel=error
fi
systemctl restart rizz.service
logger -t rizz-update "Rizz server updated to ${NEW:0:7}"
SH
chmod 755 "$R/bin/rizz-guard" "$R/bin/rizz-update"

for U in guard update; do
cat > /etc/systemd/system/rizz-$U.service <<UNIT
[Unit]
Description=Rizz $U
[Service]
Type=oneshot
ExecStart=$R/bin/rizz-$U
Nice=19
IOSchedulingClass=idle
MemoryMax=512M
UNIT
done
cat > /etc/systemd/system/rizz-guard.timer <<UNIT
[Unit]
Description=Check every 20 s that builds have the memory they need
[Timer]
OnBootSec=60s
OnUnitActiveSec=20s
AccuracySec=5s
[Install]
WantedBy=timers.target
UNIT
cat > /etc/systemd/system/rizz-update.timer <<UNIT
[Unit]
Description=Update the Rizz server from GitHub every 15 minutes
[Timer]
OnBootSec=5min
OnUnitActiveSec=15min
[Install]
WantedBy=timers.target
UNIT

# --- step 2 script ---
curl -fsSL https://raw.githubusercontent.com/us-crypto/rizz-updates/main/server-setup/finish.sh -o "$R/bin/rizz-finish"
chmod 755 "$R/bin/rizz-finish"

chown -R rizz:rizz "$R"
chmod 700 "$R/.ssh"
systemctl daemon-reload

echo
echo "================ STEP 1 DONE ================"
echo "Send this key in the chat (one line, starts with ssh-ed25519):"
echo
cat "$R/.ssh/id_ed25519.pub"
echo
echo "When the key is added, run:   sudo /opt/rizz/bin/rizz-finish"
