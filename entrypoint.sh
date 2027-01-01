#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export DEBCONF_FRONTEND=noninteractive
export TINI_SUBREAPER=1

DATA_DIR="/data/runtime"
FLAG_FILE="$DATA_DIR/.initialized"
FORCE_INIT="${FORCE_INIT:-0}"

mkdir -p /www /etc/caddy /run/sshd "$DATA_DIR/bin" "$DATA_DIR/tailscale" /var/run/tailscale

# Cek apakah FORCE_INIT aktif (true/1/yes) atau /data belum pernah di-init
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
    rm -rf "$DATA_DIR/bin" "$DATA_DIR/apt-cache" "$DATA_DIR/npm-global" "$FLAG_FILE"
    mkdir -p "$DATA_DIR/bin"
  else
    echo "[INIT] Boot pertama: menginstal paket & menyimpan cache ke $DATA_DIR..."
  fi

  # 1. Install paket dasar (termasuk openssh-server, tini, nodejs, npm, & serve global)
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends \
    curl \
    wget \
    tar \
    unzip \
    ca-certificates \
    iproute2 \
    iputils-ping \
    net-tools \
    dnsutils \
    procps \
    vim-tiny \
    openssh-server \
    tini \
    nodejs \
    npm

  npm install -g serve

  # 2. Download binary statis Caddy & simpan ke /data
  ARCH=$(uname -m)
  [ "$ARCH" = "x86_64" ] && C_ARCH="amd64" || C_ARCH="arm64"
  curl -fsSL "https://caddyserver.com/api/download?os=linux&arch=${C_ARCH}" -o "$DATA_DIR/bin/caddy"
  chmod 755 "$DATA_DIR/bin/caddy"

  # 3. Install OpenCode v2 & simpan binary ke /data
  curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path
  cp /root/.opencode/bin/opencode "$DATA_DIR/bin/opencode"
  cp /root/.opencode/bin/opencode2 "$DATA_DIR/bin/opencode2"
  chmod 755 "$DATA_DIR/bin/opencode" "$DATA_DIR/bin/opencode2"

  # 4. Install Tailscale & simpan binary-nya ke /data
  curl -fsSL https://tailscale.com/install.sh | sh
  cp /usr/bin/tailscale "$DATA_DIR/bin/tailscale"
  cp /usr/sbin/tailscaled "$DATA_DIR/bin/tailscaled"
  chmod 755 "$DATA_DIR/bin/tailscale" "$DATA_DIR/bin/tailscaled"

  # 5. Backup file .deb cache apt & paket npm global ke /data untuk boot instan berikutnya
  mkdir -p "$DATA_DIR/apt-cache" "$DATA_DIR/npm-global"
  cp -a /var/cache/apt/archives/*.deb "$DATA_DIR/apt-cache/" 2>/dev/null || true
  cp -a /usr/local/lib/node_modules "$DATA_DIR/npm-global/" 2>/dev/null || true

  # Buat halaman default /data/www jika belum ada
  if [ ! -d "/data/www" ]; then
    mkdir -p /data/www
    echo "ok" > /data/www/index.html
  fi

  touch "$FLAG_FILE"
  echo "[INIT] Selesai! Cache tersimpan permanen di $DATA_DIR."
else
  echo "[FAST-BOOT] Cache ditemukan di $DATA_DIR! Memuat layanan secara instan..."

  # Install ulang paket .deb lokal secara non-interaktif
  if ls "$DATA_DIR/apt-cache/"*.deb >/dev/null 2>&1; then
    dpkg -i --force-confdef --force-confold "$DATA_DIR/apt-cache/"*.deb >/tmp/dpkg-fast.log 2>&1 || {
      apt-get update -qq
      apt-get install -y -qq --no-install-recommends openssh-server tini nodejs npm curl ca-certificates vim-tiny iproute2 iputils-ping net-tools dnsutils procps
    }
  fi

  # Restore paket npm global (serve)
  mkdir -p /usr/local/lib
  cp -a "$DATA_DIR/npm-global/node_modules" /usr/local/lib/ 2>/dev/null || true
  ln -sf /usr/local/lib/node_modules/serve/build/main.js /usr/local/bin/serve 2>/dev/null || true
  chmod +x /usr/local/bin/serve 2>/dev/null || true
fi

# Link semua binary mandiri dari /data/runtime/bin ke /usr/local/bin
ln -sf "$DATA_DIR/bin/caddy" /usr/local/bin/caddy
ln -sf "$DATA_DIR/bin/opencode" /usr/local/bin/opencode
ln -sf "$DATA_DIR/bin/opencode2" /usr/local/bin/opencode2
ln -sf "$DATA_DIR/bin/tailscale" /usr/local/bin/tailscale
ln -sf "$DATA_DIR/bin/tailscaled" /usr/local/bin/tailscaled

# Pastikan folder /data/www selalu tersedia
mkdir -p /data/www
[ ! -f /data/www/index.html ] && echo "ok" > /data/www/index.html

# Jalankan web server lokal di port 4567 (fallback ke caddy file-server jika serve gagal)
if command -v serve >/dev/null 2>&1 && [ -f /usr/local/lib/node_modules/serve/build/main.js ]; then
  serve -l 4567 /data/www >/tmp/www.log 2>&1 &
else
  caddy file-server --root /data/www --listen 127.0.0.1:4567 >/tmp/www.log 2>&1 &
fi

# Konfigurasi & jalankan SSH server
echo "root:${ROOT_PASSWORD:-${TTYD_PASS:-root123}}" | chpasswd
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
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

tailscale up --hostname="${TS_HOSTNAME:-debian-docker}" --authkey="${TS_AUTHKEY}"

echo "[READY] Semua layanan aktif (Caddy :7681 -> :4567, SSH :22, Tailscale)."

# Pertahankan container tetap berjalan
exec tini -s -- tail -f /dev/null
