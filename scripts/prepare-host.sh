#!/usr/bin/env bash
# Prepares an Ubuntu 20.04/22.04/24.04 VM to run this core:
#   - Docker Engine and the compose plugin, from Docker's apt repository
#   - the gtp5g kernel module the UPF needs, built with DKMS so kernel upgrades rebuild it
#   - the sctp and gtp5g modules loaded at boot, IPv4 forwarding on
#
#   sudo scripts/prepare-host.sh
#
# Safe to run again: each step is skipped when already done. Environment:
#   GTP5G_VERSION   gtp5g release tag (default v0.10.2: the UPF v4.3.0 needs gtp5g < 0.10.3)
#   SKIP_DOCKER=1   don't install Docker (e.g. it's managed some other way)
set -euo pipefail

GTP5G_VERSION="${GTP5G_VERSION:-v0.10.2}"
GTP5G_REPO="https://github.com/free5gc/gtp5g.git"

log()  { echo -e "\n==> $*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }

[[ $EUID -eq 0 ]] || die "run as root: sudo $0"

# ---- OS ----
# shellcheck disable=SC1091
. /etc/os-release
case "${ID}:${VERSION_ID}" in
  ubuntu:20.04 | ubuntu:22.04 | ubuntu:24.04) ;;
  *) die "supported: Ubuntu 20.04, 22.04, 24.04 (this is ${PRETTY_NAME:-unknown})" ;;
esac
KVER="$(uname -r)"
echo "Ubuntu ${VERSION_ID}, kernel ${KVER}"

export DEBIAN_FRONTEND=noninteractive

# ---- Packages ----
log "Installing build tools and kernel headers"
apt-get update -q
if ! apt-get install -y -q --no-install-recommends "linux-headers-${KVER}"; then
  die "no headers for the running kernel ${KVER}: after a kernel upgrade, reboot into it and run this again"
fi
apt-get install -y -q --no-install-recommends \
  ca-certificates curl gnupg git build-essential dkms gettext-base iproute2 iptables kmod

# ---- Docker ----
if [[ "${SKIP_DOCKER:-0}" == 1 ]]; then
  log "Docker: skipped (SKIP_DOCKER=1)"
elif command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
  log "Docker: already installed ($(docker --version | cut -d, -f1), $(docker compose version --short 2>/dev/null || echo compose))"
else
  log "Installing Docker Engine and the compose plugin"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -q
  apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
fi
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != root ]] && getent group docker >/dev/null \
   && ! id -nG "$SUDO_USER" | grep -qw docker; then
  usermod -aG docker "$SUDO_USER"
  echo "Added ${SUDO_USER} to the docker group: log out and in again to use docker without sudo"
fi

# ---- gtp5g ----
WANT="${GTP5G_VERSION#v}"
LOADED="$(cat /sys/module/gtp5g/version 2>/dev/null || true)"
if [[ "$LOADED" == "$WANT" ]]; then
  log "gtp5g ${WANT}: already loaded"
  dkms status gtp5g 2>/dev/null | grep -q "${WANT}" \
    || echo "(not installed through DKMS: rebuild it after kernel upgrades, or unload it and run this again)"
else
  if [[ -n "$LOADED" ]]; then
    log "gtp5g ${LOADED} is loaded, replacing it with ${WANT}"
    rmmod gtp5g 2>/dev/null || die "can't unload gtp5g ${LOADED}: stop the UPF first (docker compose stop free5gc-upf)"
  fi
  log "Building gtp5g ${WANT} with DKMS"
  SRC="/usr/src/gtp5g-${WANT}"
  if [[ ! -f "${SRC}/dkms.conf" ]]; then
    rm -rf "$SRC"
    git clone -q --depth 1 --branch "$GTP5G_VERSION" "$GTP5G_REPO" "$SRC"
  fi
  # Other gtp5g versions registered with DKMS would compete for the same module
  for other in $(dkms status gtp5g 2>/dev/null | sed -E 's|^gtp5g[/,] *([^,:]+).*|\1|' | sort -u); do
    [[ "$other" == "$WANT" ]] || dkms remove "gtp5g/${other}" --all || true
  done
  dkms status "gtp5g/${WANT}" 2>/dev/null | grep -q added || dkms add "gtp5g/${WANT}" || true
  dkms install "gtp5g/${WANT}" -k "$KVER" --force
  modprobe udp_tunnel
  modprobe gtp5g
  LOADED="$(cat /sys/module/gtp5g/version)"
  [[ "$LOADED" == "$WANT" ]] || die "gtp5g ${LOADED} loaded instead of ${WANT}: an older module is installed outside DKMS; remove it (find /lib/modules -name 'gtp5g.ko*') and run this again"
  echo "gtp5g ${LOADED} loaded"
fi

# ---- Modules at boot, forwarding ----
log "Loading sctp, udp_tunnel and gtp5g at boot; enabling IPv4 forwarding"
modprobe sctp || die "the kernel has no sctp module (needed for N2): install linux-modules-extra-${KVER}"
cat > /etc/modules-load.d/free5gc.conf <<'EOF'
# free5gc-core-camara: N2 (NGAP over SCTP) and the UPF's GTP-U datapath
sctp
udp_tunnel
gtp5g
EOF
cat > /etc/sysctl.d/99-free5gc.conf <<'EOF'
# free5gc-core-camara: route UE traffic out of the UPF
net.ipv4.ip_forward = 1
EOF
sysctl -q -p /etc/sysctl.d/99-free5gc.conf

# ---- Summary ----
log "Done"
cat <<EOF
  Docker:   $(docker --version 2>/dev/null | cut -d, -f1 || echo "not installed")
  gtp5g:    $(cat /sys/module/gtp5g/version 2>/dev/null || echo "not loaded")
  sctp:     $(lsmod | grep -q '^sctp' && echo loaded || echo "not loaded")
  forward:  net.ipv4.ip_forward=$(sysctl -n net.ipv4.ip_forward)

Next, from the repository: edit .env (cp .env.example .env), then
  scripts/configure.sh
  docker compose up -d
If a host firewall is on, open: 38412/sctp (N2) and 2152/udp (N3) from the gNB;
5000, 8080 and 9090-9093/tcp from where the WebUI and APIs are used.
EOF
