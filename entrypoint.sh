#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export DEBCONF_FRONTEND=noninteractive

# 1. Update & install paket yang dibutuhkan (tambahkan tar & unzip untuk installer OpenCode)
apt-get update
apt-get install -y --no-install-recommends \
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
  npm \
  caddy

# 2. Konfigurasi & jalankan SSH server
mkdir -p /run/sshd
echo "root:${ROOT_PASSWORD:-${TTYD_PASS:-root123}}" | chpasswd
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
/usr/sbin/sshd

# 3. Install OpenCode v2 & pastikan tersedia di PATH global (/usr/local/bin)
curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path
ln -sf /root/.opencode/bin/opencode /usr/local/bin/opencode
ln -sf /root/.opencode/bin/opencode2 /usr/local/bin/opencode2

# 4. Jalankan Caddy reverse proxy di background
caddy reverse-proxy --from http://:7681 --to 127.0.0.1:7682 >/tmp/c.log 2>&1 &

# 5. Install & jalankan Tailscale (userspace networking)
curl -fsSL https://tailscale.com/install.sh | sh
tailscaled --tun=userspace-networking --socks5-server=localhost:1055 >/tmp/t.log 2>&1 &

# Tunggu socket tailscaled siap sebelum menjalankan tailscale up
sleep 3

if [ -z "${TS_AUTHKEY:-}" ]; then
  echo "ERROR: Variabel TS_AUTHKEY belum diset!" >&2
  exit 1
fi

tailscale up --hostname="${TS_HOSTNAME:-debian-docker}" --authkey="${TS_AUTHKEY}"

# 6. Pertahankan container tetap berjalan sebagai PID 1
exec tini -- tail -f /dev/null
