#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export DEBCONF_FRONTEND=noninteractive
export TINI_SUBREAPER=1

# 1. Buat folder /www & langsung nyalakan Caddy dulu (agar health check platform langsung lolos)
mkdir -p /www /etc/caddy /run/sshd
echo "ok" > /www/index.html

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

# 2. Update & install paket inti dalam 1x apt-get (termasuk nodejs/npm agar tidak perlu apt-get update 3 kali)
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
  caddy \
  nodejs \
  npm

# 3. Nyalakan Caddy & SSH secepat mungkin
caddy run --config /etc/caddy/Caddyfile >/tmp/caddy-sys.log 2>&1 &

echo "root:${ROOT_PASSWORD:-${TTYD_PASS:-root123}}" | chpasswd
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
/usr/sbin/sshd

# 4. Jalankan install OpenCode, download Tailscale static binary, & install 'serve' secara PARALEL
(
  curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path
  ln -sf /root/.opencode/bin/opencode /usr/local/bin/opencode
  ln -sf /root/.opencode/bin/opencode2 /usr/local/bin/opencode2
) >/tmp/opencode-install.log 2>&1 &

(
  npm install -g serve
  serve -l 4567 /www >/tmp/www.log 2>&1 &
) >/tmp/serve-install.log 2>&1 &

(
  ARCH=$(uname -m)
  [ "$ARCH" = "x86_64" ] && TS_ARCH="amd64" || TS_ARCH="arm64"
  TS_VER=$(curl -fsSL "https://pkgs.tailscale.com/stable/?mode=json" | grep -o '"TarballsVersion":"[^"]*"' | head -n1 | cut -d'"' -f4)
  curl -fsSL "https://pkgs.tailscale.com/stable/tailscale_${TS_VER}_${TS_ARCH}.tgz" | tar -xz -C /tmp
  mv /tmp/tailscale_${TS_VER}_${TS_ARCH}/tailscale /usr/local/bin/
  mv /tmp/tailscale_${TS_VER}_${TS_ARCH}/tailscaled /usr/local/bin/
  rm -rf /tmp/tailscale_${TS_VER}_${TS_ARCH}

  tailscaled --tun=userspace-networking --socks5-server=localhost:1055 >/tmp/t.log 2>&1 &
  for i in $(seq 1 20); do
    [ -S /var/run/tailscale/tailscaled.sock ] && break
    sleep 0.2
  done

  if [ -n "${TS_AUTHKEY:-}" ]; then
    tailscale up --hostname="${TS_HOSTNAME:-debian-docker}" --authkey="${TS_AUTHKEY}"
  fi
) >/tmp/ts-install.log 2>&1 &

# 5. Pertahankan container tetap berjalan
exec tini -s -- tail -f /dev/null
