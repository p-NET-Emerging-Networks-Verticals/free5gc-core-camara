#!/usr/bin/env bash
# N6: the interface the core's traffic to the internet leaves by (UE data, after the UPF's NAT).
#
# With N6_IF empty in .env, that traffic follows the host's default route. On a VM with several networks
# (several DHCP default routes) the kernel picks one, which may have no internet: UEs then attach but get
# no data. Setting N6_IF sends it out of that interface instead, without changing the host's own routing.
#
#   sudo scripts/n6.sh up          apply N6_IF/N6_GW from .env, then check internet access through N6
#   sudo scripts/n6.sh check       show the N6 routing and check internet access through it
#   sudo scripts/n6.sh down        remove the N6 routing (back to the host's default route)
#   sudo scripts/n6.sh install     apply it at every boot (systemd unit free5gc-n6.service), and now
#   sudo scripts/n6.sh uninstall   remove the unit and the routing
#
# How: connections that containers of the core open towards the outside are marked (iptables mangle,
# CONNMARK). Marked packets use the main routing table except its default routes, and then a table whose
# only route is the default through N6. Connections that come in (the gNB's N2/N3, API clients) aren't
# marked, so their replies leave as before, and so do the host's own connections.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DOCKER_NET=10.100.200.0/24   # the privnet subnet in docker-compose.yaml
DOCKER_BR=br-free5gc         # its bridge, com.docker.network.bridge.name in docker-compose.yaml
MARK=0x560000/0xff0000       # connection/packet mark of the core's outbound connections
TABLE=5006                   # routing table holding the default route through N6
PREF=5005                    # ip rule priorities PREF and PREF+1, before the main table (32766)
CHAIN=FREE5GC-N6
UNIT=free5gc-n6.service

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }

[[ $EUID -eq 0 ]] || die "run as root: sudo $0 ${1:-}"

load_env() {
  [[ -f "$ROOT/.env" ]] || die "no .env: run scripts/configure.sh first"
  set -a
  # shellcheck disable=SC1091
  source "$ROOT/.env"
  set +a
  N6_IF="${N6_IF:-}"
  N6_GW="${N6_GW:-}"
  CHECK_IP="${UE_DNS:-8.8.8.8}"
}

# The gateway of N6_IF: N6_GW, or its default route in the main table, or its DHCP lease (systemd-networkd)
n6_gateway() {
  if [[ -n "$N6_GW" ]]; then echo "$N6_GW"; return; fi
  local gw idx
  gw="$(ip -4 route show default dev "$N6_IF" 2>/dev/null | awk '/ via /{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}')"
  if [[ -z "$gw" ]]; then
    idx="$(cat "/sys/class/net/$N6_IF/ifindex" 2>/dev/null || true)"
    [[ -n "$idx" && -f "/run/systemd/netif/leases/$idx" ]] \
      && gw="$(sed -n -E 's/^ROUTER=([0-9.]+).*/\1/p' "/run/systemd/netif/leases/$idx" | head -1)"
  fi
  echo "$gw"
}

remove_routing() {
  while ip rule del pref "$PREF" 2>/dev/null; do :; done
  while ip rule del pref "$((PREF + 1))" 2>/dev/null; do :; done
  ip route flush table "$TABLE" 2>/dev/null || true
  while iptables -t mangle -D PREROUTING -i "$DOCKER_BR" -j "$CHAIN" 2>/dev/null; do :; done
  iptables -t mangle -F "$CHAIN" 2>/dev/null || true
  iptables -t mangle -X "$CHAIN" 2>/dev/null || true
}

apply_routing() {
  ip link show "$N6_IF" >/dev/null 2>&1 || die "N6_IF=$N6_IF: no such interface (ip -br link)"
  ip -4 -o addr show dev "$N6_IF" | grep -q inet || die "N6_IF=$N6_IF has no IPv4 address"
  local gw
  gw="$(n6_gateway)"
  [[ -n "$gw" ]] || die "no gateway found for N6_IF=$N6_IF: set N6_GW in .env"

  remove_routing
  ip route add default via "$gw" dev "$N6_IF" table "$TABLE"
  ip rule add fwmark "$MARK" lookup main suppress_prefixlength 0 pref "$PREF"
  ip rule add fwmark "$MARK" lookup "$TABLE" pref "$((PREF + 1))"
  iptables -t mangle -N "$CHAIN"
  iptables -t mangle -A "$CHAIN" -m conntrack --ctstate NEW ! -d "$DOCKER_NET" -j CONNMARK --set-xmark "$MARK"
  iptables -t mangle -A "$CHAIN" -j CONNMARK --restore-mark --nfmask "${MARK#*/}" --ctmask "${MARK#*/}"
  iptables -t mangle -I PREROUTING -i "$DOCKER_BR" -j "$CHAIN"
  echo "N6: the core's outbound traffic leaves by $N6_IF via $gw"

  # Replies arrive on N6_IF from addresses the main table may route through another interface:
  # strict reverse-path filtering (1) would drop them.
  local rpf
  rpf="$(( $(sysctl -n net.ipv4.conf.all.rp_filter) > $(sysctl -n "net.ipv4.conf.$N6_IF.rp_filter") \
          ? $(sysctl -n net.ipv4.conf.all.rp_filter) : $(sysctl -n "net.ipv4.conf.$N6_IF.rp_filter") ))"
  [[ "$rpf" != 1 ]] || warn "strict rp_filter on $N6_IF drops the replies: sysctl -w net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.$N6_IF.rp_filter=2"
}

show_routing() {
  if [[ -z "$N6_IF" ]]; then
    echo "N6_IF not set: the core's traffic follows the host's default route:"
    ip -4 route show default | sed 's/^/  /'
    [[ "$(ip -4 route show default | wc -l)" -le 1 ]] \
      || warn "several default routes: the kernel picks one. Set N6_IF in .env to the interface with internet access"
  elif ip rule show pref "$((PREF + 1))" | grep -q .; then
    echo "N6: $(ip route show table "$TABLE" | head -1)"
  else
    warn "N6_IF=$N6_IF is set, but the N6 routing isn't applied: sudo $0 up"
  fi
}

# Internet access the way UEs get it: from the UPF's network namespace when it runs, otherwise from the host
# with the mark of the core's connections. ping first, then TCP to port 53 where ICMP is blocked.
check_internet() {
  local pid ok=0 how
  pid="$(docker inspect -f '{{if .State.Running}}{{.State.Pid}}{{end}}' upf 2>/dev/null || true)"
  if [[ -n "$pid" && "$pid" != 0 ]]; then
    how="from the UPF container"
    nsenter -t "$pid" -n ping -c 3 -W 2 -q "$CHECK_IP" >/dev/null 2>&1 \
      || nsenter -t "$pid" -n timeout 5 bash -c "</dev/tcp/$CHECK_IP/53" 2>/dev/null \
      || ok=1
  else
    how="from the host (the UPF isn't running)"
    if [[ -n "$N6_IF" ]]; then
      ping -m "$(( ${MARK%/*} ))" -c 3 -W 2 -q "$CHECK_IP" >/dev/null 2>&1 || ok=1
    else
      ping -c 3 -W 2 -q "$CHECK_IP" >/dev/null 2>&1 || ok=1
    fi
  fi
  if [[ $ok == 0 ]]; then
    echo "Internet through N6: OK ($CHECK_IP reachable $how)"
  else
    echo "Internet through N6: FAILED ($CHECK_IP unreachable $how)" >&2
    echo "  Find an interface with access: for i in \$(ls /sys/class/net); do ping -c1 -W2 -I \$i $CHECK_IP >/dev/null 2>&1 && echo \$i; done" >&2
    echo "  then set N6_IF (and N6_GW if needed) in .env and run: sudo $0 up" >&2
    return 1
  fi
}

install_unit() {
  cat > "/etc/systemd/system/$UNIT" <<EOF
# free5gc-core-camara: route the core's traffic to the internet through N6_IF from $ROOT/.env
[Unit]
Description=free5gc-core-camara N6 routing
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$ROOT/scripts/n6.sh up --no-check
ExecStop=$ROOT/scripts/n6.sh down

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$UNIT" >/dev/null
  systemctl restart "$UNIT"
  echo "Installed $UNIT: N6 routing is applied at every boot. After changing N6_IF/N6_GW: sudo systemctl restart $UNIT"
}

cmd="${1:-}"
case "$cmd" in
  up)
    load_env
    if [[ -z "$N6_IF" ]]; then
      remove_routing
      echo "N6_IF not set: the core's traffic follows the host's default route"
    else
      apply_routing
    fi
    [[ "${2:-}" == --no-check ]] && exit 0
    show_routing
    check_internet
    ;;
  check | status)
    load_env
    show_routing
    check_internet
    ;;
  down)
    remove_routing
    echo "N6 routing removed: the core's traffic follows the host's default route"
    ;;
  install)
    load_env
    install_unit
    check_internet || true
    ;;
  uninstall)
    systemctl disable --now "$UNIT" 2>/dev/null || true
    rm -f "/etc/systemd/system/$UNIT"
    systemctl daemon-reload
    remove_routing
    echo "Removed $UNIT and the N6 routing"
    ;;
  *)
    sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"
    exit 2
    ;;
esac
