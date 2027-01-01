#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export DEBCONF_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true
export TERM=xterm
export TINI_SUBREAPER=1

DATA_DIR="/data/runtime"
APP_DIR="/data/app"
WWW_DIR="/data/www"
FLAG_FILE="$DATA_DIR/.initialized"
FORCE_INIT="${FORCE_INIT:-0}"

mkdir -p /etc/caddy /run/sshd "$DATA_DIR/bin" "$DATA_DIR/tailscale" "$APP_DIR" "$WWW_DIR" /var/run/tailscale

case "${FORCE_INIT}" in
  1|true|TRUE|yes|YES)
    IS_FORCE=1
    ;;
  *)
    IS_FORCE=0
    ;;
esac

# Bersihkan sisa cache besar lama dari /data jika masih ada
rm -rf "$DATA_DIR/apt-cache" "$DATA_DIR/npm-global" "$DATA_DIR/node" 2>/dev/null || true

# 1. Install paket sistem + nodejs & npm langsung di rootfs container (hemat ruang /data)
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  libterm-readline-gnu-perl \
  sudo \
  curl \
  wget \
  tar \
  gzip \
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
apt-get clean
rm -rf /var/lib/apt/lists/*

if [ "$IS_FORCE" -eq 1 ] || [ ! -f "$FLAG_FILE" ]; then
  if [ "$IS_FORCE" -eq 1 ]; then
    echo "[MANUAL-INIT] FORCE_INIT=$FORCE_INIT terdeteksi! Membersihkan binary lama & mengunduh ulang ke $DATA_DIR..."
    rm -rf "$DATA_DIR/bin" "$FLAG_FILE"
    mkdir -p "$DATA_DIR/bin"
  else
    echo "[INIT] Boot pertama: menyimpan binary ringan ke $DATA_DIR..."
  fi

  ARCH=$(uname -m)

  # 2. Download binary statis Caddy & simpan ke /data
  [ "$ARCH" = "x86_64" ] && C_ARCH="amd64" || C_ARCH="arm64"
  curl -fsSL "https://caddyserver.com/api/download?os=linux&arch=${C_ARCH}" -o "$DATA_DIR/bin/caddy"
  chmod 755 "$DATA_DIR/bin/caddy"

  # 3. Install OpenCode v2 & simpan binary ke /data
  curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path
  cp /root/.opencode/bin/opencode "$DATA_DIR/bin/opencode"
  cp /root/.opencode/bin/opencode2 "$DATA_DIR/bin/opencode2"
  chmod 755 "$DATA_DIR/bin/opencode" "$DATA_DIR/bin/opencode2"
  rm -rf /root/.opencode

  # 4. Install Tailscale & simpan binary-nya ke /data
  curl -fsSL https://tailscale.com/install.sh | sh
  cp /usr/bin/tailscale "$DATA_DIR/bin/tailscale"
  cp /usr/sbin/tailscaled "$DATA_DIR/bin/tailscaled"
  chmod 755 "$DATA_DIR/bin/tailscale" "$DATA_DIR/bin/tailscaled"

  touch "$FLAG_FILE"
  echo "[INIT] Selesai! Binary ringan tersimpan di $DATA_DIR."
else
  echo "[FAST-BOOT] Cache ditemukan di $DATA_DIR! Memuat binary secara instan..."
fi

# Pastikan izin baca & eksekusi global untuk seluruh binary di /data/runtime/bin
chmod -R a+rX "$DATA_DIR/bin" 2>/dev/null || true

# Link seluruh binary dari /data/runtime/bin ke /usr/local/bin
ln -sf "$DATA_DIR/bin/caddy" /usr/local/bin/caddy
ln -sf "$DATA_DIR/bin/opencode" /usr/local/bin/opencode
ln -sf "$DATA_DIR/bin/opencode2" /usr/local/bin/opencode2
ln -sf "$DATA_DIR/bin/tailscale" /usr/local/bin/tailscale
ln -sf "$DATA_DIR/bin/tailscaled" /usr/local/bin/tailscaled

# Pastikan PATH global mencakup /data/runtime/bin dan /usr/local/bin untuk semua user
cat << 'EOF' > /etc/profile.d/custom-path.sh
export PATH="/data/runtime/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
EOF
chmod 644 /etc/profile.d/custom-path.sh

# Buat helper command reboot untuk merestart container dari terminal
printf '#!/bin/sh\nkill 1 2>/dev/null || pkill -f "tail -f /dev/null"\n' > /usr/local/bin/reboot
chmod 755 /usr/local/bin/reboot

# Pastikan halaman fallback /data/www/index.html tersedia
[ ! -f "$WWW_DIR/index.html" ] && echo "ok" > "$WWW_DIR/index.html"

# Konfigurasi user rx dengan HOME di /data & kepemilikan penuh atas /data
USER_PASS="${TTYD_PASS:-${ROOT_PASSWORD:-root123}}"
if ! id -u rx >/dev/null 2>&1; then
  useradd -M -d /data -s /bin/bash -G sudo rx
else
  usermod -d /data -s /bin/bash -aG sudo rx
fi
echo "rx:${USER_PASS}" | chpasswd
echo "root:${ROOT_PASSWORD:-${TTYD_PASS:-root123}}" | chpasswd

# Salin skeleton .bashrc/.profile ke /data & tambahkan PATH ke .bashrc
cp -n /etc/skel/.bashrc /etc/skel/.profile /data/ 2>/dev/null || true
if ! grep -q "/data/runtime/bin" /data/.bashrc 2>/dev/null; then
  echo 'export PATH="/data/runtime/bin:/usr/local/bin:/usr/bin:/bin:$PATH"' >> /data/.bashrc
fi

# Ubah kepemilikan /data ke rx:rx (kecuali folder state tailscale yang butuh akses root)
chown -R rx:rx /data
chown -R root:root "$DATA_DIR/tailscale"

mkdir -p /etc/sudoers.d
echo "rx ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/rx
chmod 0440 /etc/sudoers.d/rx

# Otomatis jalankan project Node.js di /data/app (port 4567) jika sudah ada, atau fallback ke /data/www
if [ -f "$APP_DIR/package.json" ]; then
  echo "[APP] Project Node.js terdeteksi di $APP_DIR! Menjalankan npm start di port 4567 sebagai rx..."
  su -s /bin/bash -c "cd $APP_DIR && [ ! -d node_modules ] && npm install --omit=dev; PORT=4567 npm start >/tmp/app.log 2>&1 &" rx
elif [ -f "$APP_DIR/index.js" ]; then
  echo "[APP] File $APP_DIR/index.js terdeteksi! Menjalankan node index.js di port 4567 sebagai rx..."
  su -s /bin/bash -c "cd $APP_DIR && PORT=4567 node index.js >/tmp/app.log 2>&1 &" rx
elif [ -f "$APP_DIR/server.js" ]; then
  echo "[APP] File $APP_DIR/server.js terdeteksi! Menjalankan node server.js di port 4567 sebagai rx..."
  su -s /bin/bash -c "cd $APP_DIR && PORT=4567 node server.js >/tmp/app.log 2>&1 &" rx
else
  echo "[APP] Belum ada project di $APP_DIR. Menjalankan fallback static /data/www di port 4567..."
  su -s /bin/bash -c "PATH=/data/runtime/bin:/usr/local/bin:/usr/bin:/bin:\$PATH caddy file-server --root $WWW_DIR --listen 127.0.0.1:4567 >/tmp/app.log 2>&1 &" rx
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
echo "[INFO] Folder App   : /data/app (Port 4567 -> Caddy :7681)"
echo "=========================================="
echo "[READY] Semua layanan aktif."

# Pertahankan container tetap berjalan
exec tini -s -- tail -f /dev/null
