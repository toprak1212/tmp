#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export DEBCONF_FRONTEND=noninteractive

# 1. Update & install paket yang dibutuhkan (termasuk nodejs, npm, tar, unzip)
apt-get update
apt-get install -y --no-install-recommends \
  curl \
  wget \
  tar \
  unzip \
  nodejs \
  npm \
  ca-certificates \
  iproute2 \
  iputils-ping \
  net-tools \
  dnsutils \
  procps \
  vim-tiny \
  openssh-server \
  tini \
  caddy

# 2. Konfigurasi & jalankan SSH server
mkdir -p /run/sshd
echo "root:${ROOT_PASSWORD:-${TTYD_PASS:-root123}}" | chpasswd
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
/usr/sbin/sshd

# 3. Install OpenCode v2 & buat symlink ke /usr/local/bin
curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path
ln -sf /root/.opencode/bin/opencode /usr/local/bin/opencode
ln -sf /root/.opencode/bin/opencode2 /usr/local/bin/opencode2

# 4. Konfigurasi & jalankan Caddy reverse proxy (7681 -> 127.0.0.1:3000)
mkdir -p /etc/caddy
cat << 'EOF' > /etc/caddy/Caddyfile
{
    servers {
        trusted_proxies static private_ranges
    }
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
    reverse_proxy 127.0.0.1:3000 {
        header_up X-Real-IP {client_ip}
        header_up X-Forwarded-For {client_ip}
    }
}
EOF
caddy run --config /etc/caddy/Caddyfile >/tmp/caddy-sys.log 2>&1 &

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

# 6. Jalankan tini dengan flag -s (subreaper) agar membersihkan zombie process meski bukan PID 1
exec tini -s -- tail -f /dev/null
