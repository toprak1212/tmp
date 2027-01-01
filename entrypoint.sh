#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export DEBCONF_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true
export TERM=xterm
export TINI_SUBREAPER=1

DATA_DIR="/data/runtime"
FLAG_FILE="$DATA_DIR/.initialized"
FORCE_INIT="${FORCE_INIT:-0}"

mkdir -p /www /etc/caddy /run/sshd "$DATA_DIR/bin" "$DATA_DIR/tailscale" /var/run/tailscale

case "${FORCE_INIT}" in
  1|true|TRUE|yes|YES)
    IS_FORCE=1
    ;;
  *)
    IS_FORCE=0
    ;;
esac

if [ "$IS_FORCE" -eq 1 ] || [ ! -f "$FLAG_FILE" ]; then
  if [ "$IS_FORCE" -eq 1 ]; then
    echo "[MANUAL-INIT] FORCE_INIT=$FORCE_INIT terdeteksi! Membersihkan cache lama & menginstal ulang ke $DATA_DIR..."
    rm -rf "$DATA_DIR/bin" "$DATA_DIR/apt-cache" "$DATA_DIR/npm-global" "$DATA_DIR/node" "$FLAG_FILE"
    mkdir -p "$DATA_DIR/bin"
  else
    echo "[INIT] Boot pertama: menginstal paket & menyimpan cache ke $DATA_DIR..."
  fi

  # Nonaktifkan sementara auto-clean apt bawaan Docker agar file .deb tersimpan di cache
  mv /etc/apt/apt.conf.d/docker-clean /tmp/docker-clean.bak 2>/dev/null || true

  # 1. Install paket dasar (termasuk libterm-readline-gnu-perl agar debconf tidak error)
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends \
    libterm-readline-gnu-perl \
    sudo \
    curl \
    wget \
    tar \
    xz-utils \
    unzip \
    ca-certificates \
    iproute2 \
    iputils-ping \
    net-tools \
    dnsutils \
    procps \
    vim-tiny \
    openssh-server \
    tini

  # Simpan seluruh arsip .deb ke /data/runtime/apt-cache lalu kembalikan docker-clean
  mkdir -p "$DATA_DIR/apt-cache"
  cp -a /var/cache/apt/archives/*.deb "$DATA_DIR/apt-cache/" 2>/dev/null || true
  mv /tmp/docker-clean.bak /etc/apt/apt.conf.d/docker-clean 2>/dev/null || true
  apt-get clean

  # 2. Download & simpan binary resmi Node.js 26 LTS (termasuk npm & npx) ke /data/runtime/node
  ARCH=$(uname -m)
  [ "$ARCH" = "x86_64" ] && N_ARCH="x64" || N_ARCH="arm64"
  NODE_VER=$(curl -fsSL https://nodejs.org/dist/index.tab | awk '$1 ~ /^v26\./ {print $1; exit}')
  [ -z "$NODE_VER" ] && NODE_VER="v26.0.0"
  curl -fsSL "https://nodejs.org/dist/${NODE_VER}/node-${NODE_VER}-linux-${N_ARCH}.tar.xz" -o /tmp/node.tar.xz
  rm -rf "$DATA_DIR/node" && mkdir -p "$DATA_DIR/node"
  tar -xJf /tmp/node.tar.xz -C "$DATA_DIR/node" --strip-components=1
  rm -f /tmp/node.tar.xz

  export PATH="$DATA_DIR/node/bin:$PATH"
  npm install -g serve

  # 3. Download binary statis Caddy & simpan ke /data
  [ "$ARCH" = "x86_64" ] && C_ARCH="amd64" || C_ARCH="arm64"
  curl -fsSL "https://caddyserver.com/api/download?os=linux&arch=${C_ARCH}" -o "$DATA_DIR/bin/caddy"
  chmod 755 "$DATA_DIR/bin/caddy"

  # 4. Install OpenCode v2 & simpan binary ke /data
  curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path
  cp /root/.opencode/bin/opencode "$DATA_DIR/bin/opencode"
  cp /root/.opencode/bin/opencode2 "$DATA_DIR/bin/opencode2"
  chmod 755 "$DATA_DIR/bin/opencode" "$DATA_DIR/bin/opencode2"

  # 5. Install Tailscale & simpan binary-nya ke /data
  curl -fsSL https://tailscale.com/install.sh | sh
  cp /usr/bin/tailscale "$DATA_DIR/bin/tailscale"
  cp /usr/sbin/tailscaled "$DATA_DIR/bin/tailscaled"
  chmod 755 "$DATA_DIR/bin/tailscale" "$DATA_DIR/bin/tailscaled"

  # Buat halaman default /data/www jika belum ada
  if [ ! -d "/data/www" ]; then
    mkdir -p /data/www
    echo "ok" > /data/www/index.html
  fi

  touch "$FLAG_FILE"
  echo "[INIT] Selesai! Seluruh cache (termasuk Node.js $NODE_VER & .deb) tersimpan di $DATA_DIR."
else
  echo "[FAST-BOOT] Cache ditemukan di $DATA_DIR! Memuat layanan secara instan..."

  # Install ulang paket .deb lokal secara offline
  if ls "$DATA_DIR/apt-cache/"*.deb >/dev/null 2>&1; then
    dpkg -i --force-confdef --force-confold "$DATA_DIR/apt-cache/"*.deb >/tmp/dpkg-fast.log 2>&1 || true
  fi

  # Fallback jika openssh-server atau sudo belum terpasang
  if ! command -v sshd >/dev/null 2>&1 || ! command -v sudo >/dev/null 2>&1 || [ ! -f /etc/ssh/sshd_config ]; then
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends libterm-readline-gnu-perl sudo openssh-server tini curl ca-certificates vim-tiny iproute2 iputils-ping net-tools dnsutils procps
  fi
fi

# Link seluruh binary & Node.js 26 (node, npm, npx, serve) dari /data/runtime ke /usr/local/bin
ln -sf "$DATA_DIR/node/bin/"* /usr/local/bin/ 2>/dev/null || true
ln -sf "$DATA_DIR/bin/caddy" /usr/local/bin/caddy
ln -sf "$DATA_DIR/bin/opencode" /usr/local/bin/opencode
ln -sf "$DATA_DIR/bin/opencode2" /usr/local/bin/opencode2
ln -sf "$DATA_DIR/bin/tailscale" /usr/local/bin/tailscale
ln -sf "$DATA_DIR/bin/tailscaled" /usr/local/bin/tailscaled

# Buat helper command reboot untuk merestart container dari terminal
printf '#!/bin/sh\nkill 1 2>/dev/null || pkill -f "tail -f /dev/null"\n' > /usr/local/bin/reboot
chmod 755 /usr/local/bin/reboot

# Pastikan folder /data/www selalu tersedia
mkdir -p /data/www
[ ! -f /data/www/index.html ] && echo "ok" > /data/www/index.html

# Konfigurasi user rx dengan HOME di /data & kepemilikan penuh atas /data
USER_PASS="${TTYD_PASS:-${ROOT_PASSWORD:-root123}}"
if ! id -u rx >/dev/null 2>&1; then
  useradd -M -d /data -s /bin/bash -G sudo rx
else
  usermod -d /data -s /bin/bash -aG sudo rx
fi
echo "rx:${USER_PASS}" | chpasswd
echo "root:${ROOT_PASSWORD:-${TTYD_PASS:-root123}}" | chpasswd

# Salin skeleton .bashrc/.profile ke /data jika belum ada & ubah kepemilikan seluruh /data ke rx:rx
cp -n /etc/skel/.bashrc /etc/skel/.profile /data/ 2>/dev/null || true
chown -R rx:rx /data

mkdir -p /etc/sudoers.d
echo "rx ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/rx
chmod 0440 /etc/sudoers.d/rx

# Jalankan web server lokal di port 4567 sebagai user rx
if command -v serve >/dev/null 2>&1; then
  su -s /bin/bash -c "serve -l 4567 /data/www >/tmp/www.log 2>&1 &" rx
else
  su -s /bin/bash -c "caddy file-server --root /data/www --listen 127.0.0.1:4567 >/tmp/www.log 2>&1 &" rx
fi

# Konfigurasi & jalankan SSH server
mkdir -p /etc/ssh /run/sshd
ssh-keygen -A >/dev/null 2>&1 || true
if [ -f /etc/ssh/sshd_config ]; then
  sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
  sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
else
  printf "Port 22\nPermitRootLogin yes\nPasswordAuthentication yes\n" > /etc/ssh/sshd_config
fi
/usr/sbin/sshd

# Konfigurasi & jalankan Caddy reverse proxy (7681 -> 127.0.0.1:4567)
cat << 'EOF' > /etc/caddy/Caddyfile
{
    admin off
}

:7681 {
    bind 0.0.0.0
    log {
        output file /tmp/c.log {
            roll_size 5MB
            roll_keep 2
        }
        format console
    }
    reverse_proxy 127.0.0.1:4567 {
        trusted_proxies private_ranges
        header_up X-Real-IP {client_ip}
        header_up X-Forwarded-For {client_ip}
    }
}
EOF
caddy run --config /etc/caddy/Caddyfile >/tmp/caddy-sys.log 2>&1 &

# Jalankan Tailscale dengan state persisten di /data/runtime/tailscale
tailscaled --tun=userspace-networking --socks5-server=localhost:1055 --statedir="$DATA_DIR/tailscale" >/tmp/t.log 2>&1 &

for i in $(seq 1 25); do
  [ -S /var/run/tailscale/tailscaled.sock ] && break
  sleep 0.2
done

if [ -z "${TS_AUTHKEY:-}" ]; then
  echo "ERROR: Variabel TS_AUTHKEY belum diset!" >&2
  exit 1
fi

TS_HOST="${TS_HOSTNAME:-debian-docker}"
tailscale up --hostname="$TS_HOST" --authkey="${TS_AUTHKEY}"

# Ambil & tampilkan informasi jaringan (IP Public, IP Tailscale, Hostname)
PUBLIC_IP=$(curl -fsSL --max-time 5 'https://api.ipify.org' 2>/dev/null || echo "N/A")
TS_IP=$(tailscale ip -4 2>/dev/null | head -n1 || echo "N/A")

echo "=========================================="
echo "[INFO] Public IP    : $PUBLIC_IP"
echo "[INFO] Tailscale IP : $TS_IP"
echo "[INFO] Hostname     : $TS_HOST"
echo "[INFO] SSH User     : rx (HOME=/data) & root"
echo "=========================================="
echo "[READY] Semua layanan aktif (Caddy :7681 -> :4567, SSH :22, Node.js, OpenCode, Tailscale)."

# Pertahankan container tetap berjalan
exec tini -s -- tail -f /dev/null
