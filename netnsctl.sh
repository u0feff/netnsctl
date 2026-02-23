#!/bin/bash
#$LIB_DIR

set -euo pipefail

source "/usr/local/lib/awesome-linux/logging.sh"
source "/usr/local/lib/awesome-linux/validation.sh"
source "$LIB_DIR/common.sh"

# Root check
if [ "$(id -u)" -ne 0 ]; then
  err "This script must be run as root"
  echo "Try: sudo $0 $*"
  exit 1
fi

usage() {
  cat <<EOF
Usage:
  $0 add <ns> <host-if> <host-ip4> <host-ip6> <peer-if> <peer-ip4> <peer-ip6>
  $0 remove <ns>

  Arguments:
    ns              Name of the network namespace (e.g., wlan)
EOF
}

if [ "$#" -lt 1 ]; then
  usage
  exit 1
fi

ACTION="${1}"

add_devices() {
  local ns="${1}"
  local host_if="${2}"
  local peer_if="${3}"

  ip netns add "$ns"
  ip link add "$peer_if" type veth peer name "$host_if"
  ip link set "$peer_if" netns "$ns"
}

remove_devices() {
  local ns="${1}"

  (
    ip netns del "$ns"
  ) 2>/dev/null || true
}

add_rules() {
  local ns="${1}"
  local host_if="${2}"
  local host_ip4="${3}"
  local host_ip6="${4}"
  local peer_if="${5}"
  local peer_ip4="${6}"
  local peer_ip6="${7}"

  local host_mac=$(cat /sys/class/net/$host_if/address)
  local peer_mac=$(ip netns exec "$ns" cat /sys/class/net/$peer_if/address)

  # Add host rules
  ip addr add "${host_ip4}" dev "$host_if"
  ip addr add "${host_ip6}" dev "$host_if" scope global
  ip link set "$host_if" arp off up # This is required, othervise 'Device for nexthop is not up' error appears

  ip neigh add "${peer_ip4%/*}" lladdr $peer_mac dev "$host_if" nud permanent
  ip -6 neigh add "${peer_ip6%/*}" lladdr $peer_mac dev "$host_if" nud permanent

  # Add ns rules
  ip netns exec "$ns" ip addr add "${peer_ip4}" dev "$peer_if"
  ip netns exec "$ns" ip addr add "${peer_ip6}" dev "$peer_if" scope global
  ip netns exec "$ns" ip link set lo up
  ip netns exec "$ns" ip link set "$peer_if" arp off up # This is required, othervise 'Device for nexthop is not up' error appears

  ip netns exec "$ns" ip neigh add "${host_ip4%/*}" lladdr $host_mac dev "$peer_if" nud permanent
  ip netns exec "$ns" ip -6 neigh add "${host_ip6%/*}" lladdr $host_mac dev "$peer_if" nud permanent

  ip netns exec "$ns" ip route add default via "${host_ip4%/*}" dev "$peer_if"
  ip netns exec "$ns" ip -6 route add default via "${host_ip6%/*}" dev "$peer_if"
}

add() {
  local ns="${1}"
  local host_if="${2}"
  local host_ip4="${3}"
  local host_ip6="${4}"
  local peer_if="${5}"
  local peer_ip4="${6}"
  local peer_ip6="${7}"

  validate_ns "$ns"

  validate_subnet_ipv4 "$host_ip4" "-1"
  # TODO: validate_subnet_ipv6 "$host_ip6" "-1"

  validate_subnet_ipv4 "$peer_ip4" "-1"
  # TODO: validate_subnet_ipv6 "$peer_ip6" "-1"

  if ip netns list | awk '{print $1}' | grep -qx "$ns"; then
    err "ns already used"
    return 1
  fi

  if [ "${#host_if}" -gt 15 ] || [ "${#peer_if}" -gt 15 ]; then
    err "Interface names exceed 15 chars:"
    err "  host if: $host_if"
    err "  ns   if: $peer_if"
    err "Choose a shorter names"
    return 1
  fi

  trap "
    remove_devices '$ns'
  " EXIT

  add_devices "$ns" "$host_if" "$peer_if"
  add_rules "$ns" \
    "$host_if" \
    "$host_ip4" \
    "$host_ip6" \
    "$peer_if" \
    "$peer_ip4" \
    "$peer_ip6"

  trap - EXIT
  
  info "netns $ns added"
}

remove() {
  local ns="${1}"

  validate_ns "$ns"

  remove_devices "$ns"

  info "netns $ns removed"
}

case "$ACTION" in
  add)
    if [ "$#" -ne 8 ]; then
      err "add requires 7 arguments"
      usage
      exit 1
    fi
    add "${2}" "${3}" "${4}" "${5}" "${6}" "${7}" "${8}"
    ;;
  remove)
    if [ "$#" -ne 2 ]; then
      err "remove requires 1 arguments"
      usage
      exit 1
    fi
    remove "${2}"
    ;;
  *)
    err "Unknown action"
    exit 1
    ;;
esac
