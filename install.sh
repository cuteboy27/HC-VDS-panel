#!/usr/bin/env bash
# HERO CLOUD V3 — GitHub one-click installer
# Usage:
#   bash <(curl -fsSL https://raw.githubusercontent.com/OWNER/REPO/main/install.sh)
# Optional:
#   HERO_REPO=OWNER/REPO HERO_BRANCH=main bash install.sh
set -Eeuo pipefail

# Change this to your GitHub username/repository if needed.
HERO_REPO="${HERO_REPO:-cuteboy27/HC-VDS-panel}"
HERO_BRANCH="${HERO_BRANCH:-main}"
DEST="${HERO_DEST:-/opt/hero-cloud-v3}"
SERVICE="hero-cloud-v3"
PORT="${HERO_PORT:-8080}"

ok(){ echo -e "\033[0;32m[OK]\033[0m $*"; }
info(){ echo -e "\033[0;36m[INFO]\033[0m $*"; }
warn(){ echo -e "\033[1;33m[WARN]\033[0m $*"; }
die(){ echo -e "\033[0;31m[ERROR]\033[0m $*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "Run as root: sudo bash install.sh"
[[ "$HERO_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "Invalid HERO_REPO. Use OWNER/REPOSITORY."

export DEBIAN_FRONTEND=noninteractive
TMP="$(mktemp -d)"
BACKUP=""
SERVICE_BACKUP=""
cleanup(){ rm -rf "$TMP"; }
trap cleanup EXIT

info "Updating package list..."
apt-get update -y

info "Installing required system packages..."
apt-get install -y ca-certificates curl git unzip build-essential python3 make g++ \
  qemu-system-x86 qemu-utils cloud-image-utils genisoimage \
  lxc lxc-templates lxcfs iproute2 dnsmasq-base iptables

info "Checking Node.js..."
NODE_MAJOR=0
command -v node >/dev/null 2>&1 && NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
if (( NODE_MAJOR < 20 )); then
  curl -fsSL https://deb.nodesource.com/setup_20.x -o "$TMP/nodesource.sh"
  bash "$TMP/nodesource.sh"
  apt-get install -y nodejs
fi
command -v npm >/dev/null 2>&1 || die "NPM installation failed."
ok "Node.js $(node -v), NPM $(npm -v)"

info "Downloading HERO CLOUD V3 from GitHub..."
ARCHIVE="https://codeload.github.com/${HERO_REPO}/zip/refs/heads/${HERO_BRANCH}"
curl -fL --retry 3 --connect-timeout 20 "$ARCHIVE" -o "$TMP/source.zip" \
  || die "GitHub download failed. Check HERO_REPO and HERO_BRANCH."
unzip -q "$TMP/source.zip" -d "$TMP/source"

# The GitHub repository contains the application as a nested ZIP
# (hero-cloud-v3.zip), not as loose files. Extract nested ZIP archives first.
find_project() {
  local pkg candidate
  while IFS= read -r -d '' pkg; do
    candidate="$(dirname "$pkg")"
    if [[ -f "$candidate/app.js" ]]; then
      SRC="$candidate"
      return 0
    fi
  done < <(find "$TMP/source" -type f -name package.json -not -path '*/node_modules/*' -print0)
  return 1
}

SRC=""
if ! find_project; then
  info "No app at repository root; checking bundled ZIP archives..."
  while IFS= read -r -d '' nested_zip; do
    extract_dir="${nested_zip%.zip}-extracted"
    mkdir -p "$extract_dir"
    unzip -oq "$nested_zip" -d "$extract_dir" || die "Failed to extract bundled archive: ${nested_zip##*/}"
    if find_project; then
      break
    fi
  done < <(find "$TMP/source" -type f -name '*.zip' -print0)
fi

[[ -n "$SRC" ]] || {
  echo "[ERROR] Could not find a folder containing both package.json and app.js, including nested ZIP archives." >&2
  echo "[INFO] Project-related files found:" >&2
  find "$TMP/source" -maxdepth 7 -type f \( -name package.json -o -name app.js -o -name server.js -o -name index.js -o -name '*.zip' \) -print >&2 || true
  die "Check the bundled HERO CLOUD project archive."
}
ok "Found Node.js project: ${SRC#"$TMP/source"/}"

# Preserve existing environment, database files and user uploads before replacing code.
if [[ -d "$DEST" ]]; then
  STAMP="$(date +%Y%m%d-%H%M%S)"
  BACKUP="${DEST}.backup-${STAMP}"
  info "Backing up existing installation to $BACKUP"
  cp -a "$DEST" "$BACKUP"
  for f in .env hero-ssh-ports.json registration.disabled; do
    [[ -f "$DEST/$f" ]] && cp -a "$DEST/$f" "$SRC/$f" || true
  done
  for f in "$DEST"/*.db "$DEST"/*.db-* "$DEST"/*.sqlite "$DEST"/*.sqlite3; do
    [[ -f "$f" ]] && cp -a "$f" "$SRC/" || true
  done
  if [[ -d "$DEST/public/uploads" ]]; then
    mkdir -p "$SRC/public/uploads"
    cp -a "$DEST/public/uploads/." "$SRC/public/uploads/"
  fi
fi

[[ -f "$SRC/.env" ]] || {
  if [[ -f "$SRC/.env.example" ]]; then
    cp "$SRC/.env.example" "$SRC/.env"
    warn "Created .env from .env.example. Review secrets and settings before production use."
  fi
}

info "Installing Node.js dependencies..."
cd "$SRC"
npm install --omit=dev --no-audit --no-fund || die "npm install failed."

# Install project into its permanent location.
mkdir -p "$(dirname "$DEST")"
if [[ -d "$DEST" ]]; then rm -rf "$DEST"; fi
mv "$SRC" "$DEST"

# Enable LXC services where available.
systemctl enable --now lxcfs >/dev/null 2>&1 || warn "lxcfs could not be started."
systemctl enable --now lxc-net >/dev/null 2>&1 || warn "lxc-net could not be started."

# Save the previous service file before replacing it.
UNIT="/etc/systemd/system/${SERVICE}.service"
if [[ -f "$UNIT" ]]; then
  SERVICE_BACKUP="${UNIT}.backup-$(date +%Y%m%d-%H%M%S)"
  cp -a "$UNIT" "$SERVICE_BACKUP"
fi

cat > "$UNIT" <<UNITFILE
[Unit]
Description=HERO CLOUD V3 VPS Panel
After=network.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${DEST}
Environment=NODE_ENV=production
Environment=PORT=${PORT}
ExecStart=$(command -v node) ${DEST}/app.js
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
UNITFILE

systemctl daemon-reload
systemctl enable "$SERVICE"
systemctl restart "$SERVICE" || {
  journalctl -u "$SERVICE" -n 50 --no-pager || true
  die "Panel service failed to start. Check the logs above."
}

sleep 3
if ! systemctl is-active --quiet "$SERVICE"; then
  journalctl -u "$SERVICE" -n 50 --no-pager || true
  die "HERO CLOUD V3 service is not active."
fi

IP="$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || echo YOUR_SERVER_IP)"
ok "HERO CLOUD V3 installation completed."
echo
echo "Panel URL : http://${IP}:${PORT}"
echo "Install  : ${DEST}"
echo "Service  : ${SERVICE}"
echo "Status   : systemctl status ${SERVICE}"
echo "Logs     : journalctl -u ${SERVICE} -f"
echo "Restart  : systemctl restart ${SERVICE}"
echo
warn "Open TCP port ${PORT} in your firewall/provider panel if the website is unreachable."
warn "KVM VPS creation requires hardware virtualization (/dev/kvm) on the host."
if [[ -f "$DEST/.env.example" && ! -f "$DEST/.env" ]]; then
  warn "No .env file found. Configure your environment before using the panel."
fi
