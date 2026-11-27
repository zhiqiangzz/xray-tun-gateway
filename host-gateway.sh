#!/usr/bin/env bash
# host-gateway.sh — selectively route some (or all) users' host-originated
# traffic through the tun gateway container, without touching the host's
# own default route and without looping when the gateway's own return
# traffic transits back through the host.
#
# Mechanism (verified live against this host before being written here --
# see README.md for the walkthrough):
#
#   pref $LOOP_FIX_PREF (default 50): from $GW_IP lookup main
#       Loop fix. The gateway container's own relay/return traffic re-enters
#       the host as plain forwarded (no-UID) traffic. Without this rule it
#       would be caught by the same catch-all redirect below and bounce
#       forever between host and gateway, instead of ever reaching the real
#       internet.
#
#   pref $BASE_PREF-$MAX_PREF (default 100-199, reserved for this script,
#   ~50 users' worth): one pair per enabled user (or a single unconditional
#   pair for "all"):
#         pref N:   [uidrange U-U] lookup main suppress_prefixlength 0
#         pref N+1: [uidrange U-U] lookup $TABLE
#       "Stay local if main already has a specific route, otherwise redirect
#       to the gateway" -- the same longest-prefix-match principle used
#       everywhere else in this project; gated by uidrange only in
#       "specific users" mode.
#
#   table $TABLE (default 200): a single `default via $GW_IP` route, nothing else.
#
#   pref $TAILNET_PREF..+3 (default 90-93, only with TAILNET_BYPASS=1, the
#   default) -- Tailscale bypass, ahead of the redirect pairs:
#         pref P:   fwmark $TAILNET_FWMARK lookup main
#         pref P+1: fwmark $TAILNET_FWMARK lookup default
#         pref P+2: fwmark $TAILNET_FWMARK unreachable
#         pref P+3: to $TAILNET_CIDR lookup $TAILNET_TABLE
#       tailscaled (kernel/TUN mode) keeps its 100.x peer routes in table 52
#       at pref 5270 -- long after the redirect pairs, so without P+3 the
#       enabled users' tailnet traffic (including the replies of services
#       they run, reached over the tailnet) would be sent into the gateway.
#       P..P+2 copy tailscaled's own 5210/5230/5250 rules: its own (marked)
#       traffic must never be routed into tailscale0 -- P+3 would otherwise
#       loop it whenever a peer endpoint is itself a CGNAT 100.x address --
#       and in "all" mode must not be redirected into the gateway either.
#       With tailscaled not running nothing carries the mark and table 52 is
#       empty, so all four rules fall through.
#
#   Optional DNS-leak protection (--dns, or HIJACK_DNS=1), nft table
#   `inet $NFT_TABLE`:
#       nat/output: the same users' DNS queries (udp+tcp dport 53, to ANY
#       address -- the 127.0.0.53 stub, or a hardcoded server) are DNAT'ed
#       to $DNS_TARGET:53, where the gateway container's xray "dns-in"
#       inbound is published (`-p $DNS_TARGET:53:53/udp` + tcp). Without
#       this, glibc hands the query to systemd-resolved on 127.0.0.53, and
#       resolved re-sends it upstream under ITS OWN uid -- out eth0,
#       untouched by the uidrange rules above.
#       filter/output: the same users' IPv6 to global unicast (2000::/3) is
#       rejected -- table $TABLE is IPv4-only, so any IPv6 path would bypass
#       the gateway entirely -- and so is their IPv6 DNS to anything but ::1
#       (a router's fd00::1 / fe80::1 resolver isn't global unicast, but the
#       IPv4-only DNAT above can't catch it either). glibc then moves on to
#       the next, IPv4, nameserver.
#
# $LOOP_FIX_PREF/$BASE_PREF/$MAX_PREF/$TABLE are this script's defaults, not
# guarantees -- if any of them collide with something else already on a
# given machine, override them in /etc/default/xray-tun-gateway (see
# xray-tun-gateway.conf.example) instead of editing this file.
#
# Usage (once installed -- see README's "Installing" section; running this
# straight from a git checkout works for testing, but a root-run, boot-time
# systemd unit should never trust a path a non-root user can write to):
#   sudo /opt/xray-tun-gateway/host-gateway.sh [-g GW_IP] enable all
#   sudo /opt/xray-tun-gateway/host-gateway.sh [-g GW_IP] enable <user1> [user2 ...]
#   sudo /opt/xray-tun-gateway/host-gateway.sh --dns enable <user1> ...  # + DNS-leak protection
#   sudo /opt/xray-tun-gateway/host-gateway.sh disable
#        /opt/xray-tun-gateway/host-gateway.sh status
#   sudo /opt/xray-tun-gateway/host-gateway.sh reapply   # used by the systemd unit at boot
#   sudo /opt/xray-tun-gateway/host-gateway.sh stop      # systemd ExecStop: clear rules, keep state
set -euo pipefail

# ---- built-in defaults ----
# State is runtime data, not code -- it belongs under /var/lib, independent
# of wherever this script itself happens to be installed/run from (FHS).
STATE_DIR=/var/lib/xray-tun-gateway
STATE_FILE="$STATE_DIR/host-gateway.state"
TABLE=200
LOOP_FIX_PREF=50
BASE_PREF=100
MAX_PREF=199
DEFAULT_GW_IP=10.90.0.2
HIJACK_DNS=0
DNS_TARGET=127.0.53.1
NFT_TABLE=xray_tun_gateway
TAILNET_BYPASS=1
TAILNET_PREF=90
TAILNET_TABLE=52
TAILNET_CIDR=100.64.0.0/10
TAILNET_FWMARK=0x80000/0xff0000
TAILNET_MAGICDNS=0
TAILNET_DNS=100.100.100.100

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
err() { printf '\033[1;31m!!\033[0m %s\n' "$*" >&2; }

# ---- per-machine overrides, e.g. if TABLE/the pref range collides with
# something else already on this host (see xray-tun-gateway.conf.example) ----
CONFIG_FILE=/etc/default/xray-tun-gateway
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi
if [ "$BASE_PREF" -ge "$MAX_PREF" ]; then
  err "$CONFIG_FILE: BASE_PREF ($BASE_PREF) must be less than MAX_PREF ($MAX_PREF)"
  exit 1
fi
if [ "$TAILNET_BYPASS" = 1 ]; then
  if [ "$((TAILNET_PREF + 3))" -ge "$BASE_PREF" ] ||
     { [ "$LOOP_FIX_PREF" -ge "$TAILNET_PREF" ] && [ "$LOOP_FIX_PREF" -le "$((TAILNET_PREF + 3))" ]; }; then
    err "$CONFIG_FILE: TAILNET_PREF..+3 ($TAILNET_PREF-$((TAILNET_PREF + 3))) must be below BASE_PREF ($BASE_PREF) and must not include LOOP_FIX_PREF ($LOOP_FIX_PREF)"
    exit 1
  fi
fi

usage() {
  cat >&2 <<EOF
Usage:
  sudo $0 [-g GW_IP] [--dns|--no-dns] enable all
  sudo $0 [-g GW_IP] [--dns|--no-dns] enable <user1> [user2 ...]
  sudo $0 disable
       $0 status
  sudo $0 reapply
  sudo $0 stop
EOF
  exit 1
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    err "requires root; re-run this command with sudo"
    exit 1
  fi
}

# ---- parse -g/--gateway, --dns/--no-dns (can appear anywhere) ----
GW_IP=""
DNS_FLAG=""
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    -g|--gateway) GW_IP="${2:?missing value for -g}"; shift 2 ;;
    --dns)    DNS_FLAG=1; shift ;;
    --no-dns) DNS_FLAG=0; shift ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"

CMD="${1:-}"
[ -n "$CMD" ] || usage
shift

# ---- clear every rule this script manages (idempotent, ignores "doesn't exist" errors) ----
_clear() {
  local line pref rest
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    pref="${line%%:*}"
    rest="${line#*:}"
    rest="${rest#$'\t'}"
    if [ "$pref" != "$LOOP_FIX_PREF" ]; then
      { { [ "$pref" -ge "$BASE_PREF" ] && [ "$pref" -le "$MAX_PREF" ]; } ||
        { [ "$pref" -ge "$TAILNET_PREF" ] && [ "$pref" -le "$((TAILNET_PREF + 3))" ]; }; } 2>/dev/null || continue
    fi
    # shellcheck disable=SC2086
    ip rule del pref "$pref" $rest 2>/dev/null || true
  done < <(ip rule show)
  ip route flush table "$TABLE" >/dev/null 2>&1 || true
  if command -v nft >/dev/null 2>&1; then
    nft delete table inet "$NFT_TABLE" 2>/dev/null || true
  fi
}

_apply_common() {
  ip route add default via "$GW_IP" table "$TABLE"
  ip rule add pref "$LOOP_FIX_PREF" from "$GW_IP" lookup main
  if [ "$TAILNET_BYPASS" = 1 ]; then
    ip rule add pref "$TAILNET_PREF" fwmark "$TAILNET_FWMARK" lookup main
    ip rule add pref "$((TAILNET_PREF + 1))" fwmark "$TAILNET_FWMARK" lookup default
    ip rule add pref "$((TAILNET_PREF + 2))" fwmark "$TAILNET_FWMARK" unreachable
    ip rule add pref "$((TAILNET_PREF + 3))" to "$TAILNET_CIDR" lookup "$TAILNET_TABLE"
  fi
}

_apply_all() {
  ip rule add pref "$BASE_PREF" lookup main suppress_prefixlength 0
  ip rule add pref "$((BASE_PREF + 1))" lookup "$TABLE"
}

_apply_users() {
  local pref=$BASE_PREF uid name
  DNS_UIDS=""
  for name in "$@"; do
    uid="$(id -u "$name" 2>/dev/null)" || { err "user not found: $name"; exit 1; }
    if [ "$pref" -gt "$((MAX_PREF - 1))" ]; then
      err "too many users, exceeds the reserved priority range ($BASE_PREF-$MAX_PREF)"
      exit 1
    fi
    ip rule add pref "$pref" uidrange "$uid-$uid" lookup main suppress_prefixlength 0
    ip rule add pref "$((pref + 1))" uidrange "$uid-$uid" lookup "$TABLE"
    DNS_UIDS="${DNS_UIDS:+$DNS_UIDS, }$uid"
    pref=$((pref + 2))
  done
}

# Shared by enable/reapply: routing rules, then (optionally) DNS protection.
_apply() {
  _apply_common
  if [ "$MODE" = all ]; then
    _apply_all
    if [ "$DNS" = 1 ]; then _apply_dns all; fi
  else
    # shellcheck disable=SC2086
    _apply_users $USERS
    if [ "$DNS" = 1 ]; then _apply_dns "$DNS_UIDS"; fi
  fi
}

# DNS-leak protection for the given uids (comma-separated), or "all".
#
# Exclusions, evaluated first:
#   - daddr $GW_IP / $DNS_TARGET: docker-proxy (root) relays the redirected
#     query on to $GW_IP:53 -- hijacking that again would loop forever in
#     "all" mode. Queries already aimed at the gateway need nothing anyway.
#   - in "all" mode, systemd-resolved's own uid: everyone's queries are
#     already redirected before they reach it, so its upstream traffic is
#     left alone rather than hijacked a second time.
_apply_dns() {
  local who="$1" match resolved_uid excl="" ts_excl=""
  if ! command -v nft >/dev/null 2>&1; then
    err "--dns needs nft (apt install nftables)"
    exit 1
  fi
  if [ "$who" = all ]; then
    match=""
    if resolved_uid="$(id -u systemd-resolve 2>/dev/null)"; then
      excl="meta skuid $resolved_uid return"
    fi
  else
    match="meta skuid { $who }"
  fi
  # Opt-in MagicDNS exemption. Off by default: tailscaled answers
  # non-tailnet names by forwarding them upstream itself, as root and
  # unproxied -- so with tailscale's accept-dns pointing resolv.conf at
  # 100.100.100.100, exempting it would leak ALL of these users' DNS.
  if [ "$TAILNET_BYPASS" = 1 ] && [ "$TAILNET_MAGICDNS" = 1 ]; then
    ts_excl="ip daddr $TAILNET_DNS return"
  fi
  nft -f - <<EOF
table inet $NFT_TABLE {
  chain dns_redirect {
    type nat hook output priority -100; policy accept;
    ip daddr { $GW_IP, $DNS_TARGET } return
    $ts_excl
    $excl
    $match udp dport 53 dnat ip to $DNS_TARGET:53
    $match tcp dport 53 dnat ip to $DNS_TARGET:53
  }
  chain ipv6_guard {
    type filter hook output priority 0; policy accept;
    $match meta l4proto { udp, tcp } th dport 53 ip6 daddr != ::1 reject
    $match ip6 daddr 2000::/3 reject
  }
}
EOF
}

# Plain ICMP ping to the gateway's own bridge-local address. This only
# confirms the gateway container is up and answering on the bridge -- not
# that xray/tun0 inside it is actually relaying traffic end-to-end -- but
# "container isn't running/crashed" is the failure mode that actually
# matters at boot, and this catches it without needing anything heavier.
# Logs the result either way (picked up by the journal under systemd) and
# returns 1 on failure, but callers don't treat that as fatal: the
# configured intent still gets applied, since the gateway may come up
# moments later.
_check_gateway() {
  if ping -c1 -W2 "$GW_IP" >/dev/null 2>&1; then
    log "gateway $GW_IP is reachable"
    return 0
  fi
  err "gateway $GW_IP did not respond to ping -- rules are applied, but traffic routed through it will likely hang until the gateway container is up"
  return 1
}

# Only meaningful with DNS protection on: is anything actually listening
# where the queries are being redirected to? If not, the protected users'
# DNS fails closed (errors, never leaks) until the gateway is up.
_check_dns() {
  if ss -Hlun "src $DNS_TARGET:53" 2>/dev/null | grep -q .; then
    log "DNS listener $DNS_TARGET:53 is up"
    return 0
  fi
  err "nothing listening on $DNS_TARGET:53 -- protected users' DNS will fail until the gateway container is (re)started with '-p $DNS_TARGET:53:53/udp -p $DNS_TARGET:53:53/tcp'"
  return 1
}

cmd_enable() {
  require_root
  [ $# -ge 1 ] || usage
  GW_IP="${GW_IP:-$DEFAULT_GW_IP}"

  local MODE USERS DNS="${DNS_FLAG:-$HIJACK_DNS}"
  if [ "$1" = all ]; then
    MODE=all
    USERS=""
  else
    MODE=users
    local name
    for name in "$@"; do
      id -u "$name" >/dev/null 2>&1 || { err "user not found: $name"; exit 1; }
    done
    USERS="$*"
  fi

  log "clearing old rules"
  _clear
  log "applying new rules (gateway=$GW_IP, mode=$MODE${USERS:+, users=$USERS}, dns=$DNS)"
  _apply

  mkdir -p "$STATE_DIR"
  {
    echo "GW_IP=$GW_IP"
    echo "MODE=$MODE"
    echo "USERS=\"$USERS\""
    echo "DNS=$DNS"
  } > "$STATE_FILE"
  _check_gateway || true
  if [ "$DNS" = 1 ]; then _check_dns || true; fi
  log "done. Run '$0 status' to see the current state."
}

cmd_disable() {
  require_root
  log "clearing rules"
  _clear
  mkdir -p "$STATE_DIR"
  : > "$STATE_FILE"
  log "done"
}

# Clears the rules like `disable`, but leaves the state file alone, so the
# next `reapply` (systemctl start/restart, or the next boot) restores them.
# This is what the systemd unit's ExecStop runs: systemd stops the unit on
# every shutdown and as the first half of `restart`, and running `disable`
# there would wipe the persisted state before it could ever be replayed.
cmd_stop() {
  require_root
  log "clearing rules (state kept for the next reapply)"
  _clear
  log "done"
}

cmd_reapply() {
  require_root
  if [ ! -s "$STATE_FILE" ]; then
    log "state file is empty/missing, nothing to do"
    exit 0
  fi
  local GW_IP MODE USERS DNS
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  [ -n "${MODE:-}" ] || exit 0
  GW_IP="${GW_IP:-$DEFAULT_GW_IP}"
  DNS="${DNS:-0}"
  log "replaying state: gateway=$GW_IP, mode=$MODE${USERS:+, users=$USERS}, dns=$DNS"
  _clear
  _apply
  _check_gateway || true
  if [ "$DNS" = 1 ]; then _check_dns || true; fi
}

cmd_status() {
  echo "=== rules managed by this script (pref $LOOP_FIX_PREF, $TAILNET_PREF-$((TAILNET_PREF + 3)), $BASE_PREF-$MAX_PREF) ==="
  ip rule show | awk -F: -v lo="$LOOP_FIX_PREF" -v ts="$TAILNET_PREF" -v b="$BASE_PREF" -v m="$MAX_PREF" \
    '{p=$1+0} p==lo || (p>=ts && p<=ts+3) || (p>=b && p<=m)'
  echo
  echo "=== table $TABLE ==="
  ip route show table "$TABLE" 2>/dev/null || echo "(empty)"
  echo
  echo "=== nft table inet $NFT_TABLE (DNS-leak protection) ==="
  if [ "$(id -u)" -ne 0 ]; then
    echo "(listing nft rules needs root)"
  else
    nft list table inet "$NFT_TABLE" 2>/dev/null || echo "(none)"
  fi
  echo
  if [ -s "$STATE_FILE" ]; then
    local GW_IP MODE USERS DNS
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    if [ "${MODE:-}" = all ]; then
      echo "currently enabled: all users (gateway=${GW_IP:-?}, dns=${DNS:-0})"
    elif [ -n "${USERS:-}" ]; then
      echo "currently enabled: $USERS (gateway=${GW_IP:-?}, dns=${DNS:-0})"
    else
      echo "currently disabled"
    fi
    if [ -n "${GW_IP:-}" ] && [ -n "${MODE:-}" ]; then
      _check_gateway || true
      if [ "${DNS:-0}" = 1 ]; then _check_dns || true; fi
    fi
  else
    echo "currently disabled"
  fi
}

case "$CMD" in
  enable)  cmd_enable "$@" ;;
  disable) cmd_disable ;;
  status)  cmd_status ;;
  reapply) cmd_reapply ;;
  stop)    cmd_stop ;;
  *) usage ;;
esac
