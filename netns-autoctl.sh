#!/bin/bash
#$LIB_DIR

set -euo pipefail

source "/usr/local/lib/awesome-linux/logging.sh"
source "/usr/local/lib/awesome-linux/network.sh"
source "/usr/local/lib/awesome-linux/validation.sh"
source "/usr/local/lib/awesome-linux/env.sh"
source "/usr/local/lib/awesome-linux/time.sh"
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
  $0 add <ns> <subnet> <subnet-ip6> <wan-if> <wan-gateway> <wan-gateway-ip6>
  $0 update <ns> <subnet> <subnet-ip6> <wan-if> <wan-gateway> <wan-gateway-ip6>
  $0 remove <ns>
  $0 up <ns>
  $0 down <ns>
  $0 list

  Arguments:
    ns              Name of the network namespace (e.g., wlan)
    subnet          IPv4 /24 subnet with .0 base (e.g., 10.200.0.0/24)
    subnet-ip6      IPv6 /112 subnet with .0 base (e.g., fe80:200::/112)
    wan-if          Outbound interface to use (e.g., wlan0)
    wan-gateway     Outbound gateway to use (e.g., 192.168.1.1) or auto
    wan-gateway-ip6 Outbound gateway to use (e.g., fe80::1) or auto

Examples:
  $0 add wlan 10.200.0.0/24 fe80:200::/112 wlan0 auto auto
  $0 up wlan
  $0 down wlan
  $0 remove wlan
EOF
}

if [ "$#" -lt 1 ]; then
  usage
  exit 1
fi

ACTION="${1}"
STATE_DIR="/run/netns-autoctl"
SCHEDULER_DELAY_MS="${SCHEDULER_DELAY_MS:-800}"
SCHEDULER_TICK_MS="${SCHEDULER_TICK_MS:-200}"

declare -A link_reload_timeouts=()

is_own_interface() {
  local ifname="$1"

  [[ "$ifname" == host-* || "$ifname" == ns-* ]]
}

is_interface_up() {
  local iface="$1"
  local state_file="/sys/class/net/$iface/operstate"

  if [[ ! -e "$state_file" ]]; then
    return 1
  fi

  local state=$(cat "$state_file")

  if [[ "$state" == "up" ]]; then
    return 0
  fi

  if [[ "$state" == "unknown" ]]; then
    ip link show "$iface" 2>/dev/null | grep -qs "[<,]UP[,>]"
    return $?
  fi

  return 1
}

resolve_subnet_ipv4() {
  local wan_if="${1}"

  local wan_subnet=$(ip -4 route show dev "$wan_if" scope link | awk 'NR==1{print $1}')

  echo "$wan_subnet"
}

resolve_subnet_ipv6() {
  local wan_if="${1}"

  # Trying to get subnet from router advertisment
  local wan_subnet=$(ip -6 route show dev "$wan_if" proto ra | awk '$1 ~ /\// {print $1; exit}')

  # If interface configured statically, trying to get subnet from kernel
  if [ -z "$wan_subnet" ]; then
    wan_subnet=$(ip -6 route show dev "$wan_if" proto kernel | grep -v '^fe80' | awk '$1 ~ /\// {print $1; exit}')
  fi

  echo "$wan_subnet"
}

get_subnet_ipv4() {
  local subnet="${1}"
  local number="${2}"

  echo "$subnet" | awk -F/ '{print $1}' | awk -F. '{print $1"."$2"."$3".'$number'"}'
}

get_subnet_ipv6() {
  local subnet="${1}"
  local number="${2}"

  echo "$subnet" | awk -F/ '{print $1}' | awk '{print $1"'$number'"}'
}

get_forward_table_name() {
  local ns="${1}"

  echo "${ns}_FORWARD"
}

get_postrouting_table_name() {
  local ns="${1}"

  echo "${ns}_POSTROUTING"
}

load_state() {
  local ns="${1}"

  load_env "$STATE_DIR/$ns" \
    SUBNET \
    SUBNET_IP6 \
    WAN_IF \
    WAN_GATEWAY \
    WAN_GATEWAY_AUTO \
    WAN_SUBNET \
    WAN_GATEWAY_IP6 \
    WAN_GATEWAY_IP6_AUTO \
    WAN_SUBNET_IP6 \
    HOST_IF \
    HOST_IP \
    HOST_IP6 \
    NS_IF \
    NS_IP \
    NS_IP6 \
    TABLE_ID
}

save_state() {
  local ns="${1}"
  local subnet_ip4="${2}"
  local subnet_ip6="${3}"
  local wan_if="${4}"
  local wan_gateway_ip4="${5}"
  local wan_gateway_ip4_auto="${6}"
  local wan_subnet_ip4="${7}"
  local wan_gateway_ip6="${8}"
  local wan_gateway_ip6_auto="${9}"
  local wan_subnet_ip6="${10}"
  local host_if="${11}"
  local host_ip4="${12}"
  local host_ip6="${13}"
  local ns_if="${14}"
  local ns_ip4="${15}"
  local ns_ip6="${16}"
  local table_id="${17}"

  local tmp_state_file="$(mktemp)"

  trap "
    rm -f '$tmp_state_file'
  " EXIT

  mkdir -p "$STATE_DIR"

  umask 077
  printf "SUBNET=%q\n" "$subnet_ip4" > "$tmp_state_file"
  printf "SUBNET_IP6=%q\n" "$subnet_ip6" >> "$tmp_state_file"
  printf "WAN_IF=%q\n" "$wan_if" >> "$tmp_state_file"
  printf "WAN_GATEWAY=%q\n" "$wan_gateway_ip4" >> "$tmp_state_file"
  printf "WAN_GATEWAY_AUTO=%q\n" "$wan_gateway_ip4_auto" >> "$tmp_state_file"
  printf "WAN_SUBNET=%q\n" "$wan_subnet_ip4" >> "$tmp_state_file"
  printf "WAN_GATEWAY_IP6=%q\n" "$wan_gateway_ip6" >> "$tmp_state_file"
  printf "WAN_GATEWAY_IP6_AUTO=%q\n" "$wan_gateway_ip6_auto" >> "$tmp_state_file"
  printf "WAN_SUBNET_IP6=%q\n" "$wan_subnet_ip6" >> "$tmp_state_file"
  printf "HOST_IF=%q\n" "$host_if" >> "$tmp_state_file"
  printf "HOST_IP=%q\n" "$host_ip4" >> "$tmp_state_file"
  printf "HOST_IP6=%q\n" "$host_ip6" >> "$tmp_state_file"
  printf "NS_IF=%q\n" "$ns_if" >> "$tmp_state_file"
  printf "NS_IP=%q\n" "$ns_ip4" >> "$tmp_state_file"
  printf "NS_IP6=%q\n" "$ns_ip6" >> "$tmp_state_file"
  printf "TABLE_ID=%q\n" "$table_id" >> "$tmp_state_file"

  local state_file="$STATE_DIR/$ns"

  chmod 600 "$tmp_state_file"
  chown root:root "$tmp_state_file"
  mv -f "$tmp_state_file" "$state_file"

  trap - EXIT
}

remove_state() {
  local ns="$1"

  rm -f "$STATE_DIR/$ns"
}

state_exists() {
  local ns="$1"

  if [ -f "$STATE_DIR/$ns" ]; then
    echo 1
  else
    echo 0
  fi
}

get_link_status() {
  local ns="${1}"
  local host_if="${2}"

  if ip netns list | awk '{print $1}' | grep -qx "$ns" 2>/dev/null; then
    if ip link show "$host_if" 2>/dev/null | grep -q "state UP"; then
      echo "up"
    else
      echo "down"
    fi
  else
    echo "orphaned"
  fi
}

add_devices() {
  local ns="${1}"
  local host_if="${2}"
  local ns_if="${3}"

  ip netns add "$ns"
  ip link add "$ns_if" type veth peer name "$host_if"
  ip link set "$ns_if" netns "$ns"
}

remove_devices() {
  local ns="${1}"
  local host_if="${2}"

  (
    ip netns del "$ns"
    ip link del "$host_if"
  ) 2>/dev/null || true
}

add_rules() {
  local ns="${1}"
  local subnet_ip4="${2}"
  local subnet_ip6="${3}"
  local wan_if="${4}"
  local wan_gateway_ip4="${5}"
  local wan_subnet_ip4="${6}"
  local wan_gateway_ip6="${7}"
  local wan_subnet_ip6="${8}"
  local host_if="${9}"
  local host_ip4="${10}"
  local host_ip6="${11}"
  local ns_if="${12}"
  local ns_ip4="${13}"
  local ns_ip6="${14}"
  local table_id="${15}"

  # Add host rules
  ip addr add "${host_ip4}/${subnet_ip4#*/}" dev "$host_if"
  ip addr add "${host_ip6}/${subnet_ip6#*/}" dev "$host_if" scope global
  ip link set "$host_if" up # This is required, othervise 'Device for nexthop is not up' error appears

  if is_interface_up "$wan_if"; then
    [ -n "$wan_gateway_ip4" ] && ip route add default via "$wan_gateway_ip4" dev "$wan_if" onlink table "$table_id"
    # Adding local subnet to communicate over L2
    [ -n "$wan_subnet_ip4" ] && ip route add "$wan_subnet_ip4" dev "$wan_if" table "$table_id"
  fi
  ip route add "$subnet_ip4" dev "$host_if" table "$table_id"

  ip rule add from "$subnet_ip4" lookup "$table_id"

  if is_interface_up "$wan_if"; then
    [ -n "$wan_gateway_ip6" ] && ip -6 route add default via "$wan_gateway_ip6" dev "$wan_if" onlink table "$table_id"
    # Adding link local and local subnet to communicate over L2
    ip -6 route add fe80::/64 dev "$wan_if" table "$table_id" 
    [ -n "$wan_subnet_ip6" ] && ip -6 route add "$wan_subnet_ip6" dev "$wan_if" table "$table_id"
  fi
  ip -6 route add "$subnet_ip6" dev "$host_if" table "$table_id"

  ip -6 rule add from "$subnet_ip6" lookup "$table_id"

  # Add ns rules
  ip netns exec "$ns" ip addr add "${ns_ip4}/${subnet_ip4#*/}" dev "$ns_if"
  ip netns exec "$ns" ip addr add "${ns_ip6}/${subnet_ip6#*/}" dev "$ns_if" scope global
  ip netns exec "$ns" ip link set lo up
  ip netns exec "$ns" ip link set "$ns_if" up # This is required, othervise 'Device for nexthop is not up' error appears

  ip netns exec "$ns" ip route add default via "$host_ip4" dev "$ns_if"

  ip netns exec "$ns" ip -6 route add default via "$host_ip6" dev "$ns_if"

  local forward_table="$(get_forward_table_name $ns)"
  local postrouting_table="$(get_postrouting_table_name $ns)"

  # Add iptables rules
  iptables -N "$forward_table"
  iptables -t nat -N "$postrouting_table"

  iptables -I FORWARD 1 -j "$forward_table"
  iptables -t nat -I POSTROUTING 1 -j "$postrouting_table"

  iptables -t nat -A "$postrouting_table" -s "$subnet_ip4" -o "$wan_if" -j MASQUERADE
  iptables -A "$forward_table" -i "$wan_if" -o "$host_if" -m state --state RELATED,ESTABLISHED -j ACCEPT
  iptables -A "$forward_table" -i "$host_if" ! -s "$subnet_ip4" -j DROP
  iptables -A "$forward_table" -i "$host_if" -o "$wan_if" -s "$subnet_ip4" -j ACCEPT

  ip6tables -N "$forward_table"
  ip6tables -t nat -N "$postrouting_table"

  ip6tables -I FORWARD 1 -j "$forward_table"
  ip6tables -t nat -I POSTROUTING 1 -j "$postrouting_table"

  ip6tables -t nat -A "$postrouting_table" -s "$subnet_ip6" -o "$wan_if" -j MASQUERADE
  ip6tables -A "$forward_table" -i "$wan_if" -o "$host_if" -m state --state RELATED,ESTABLISHED -j ACCEPT
  ip6tables -A "$forward_table" -i "$host_if" ! -s "$subnet_ip6" -j DROP
  ip6tables -A "$forward_table" -i "$host_if" -o "$wan_if" -s "$subnet_ip6" -j ACCEPT
}

remove_rules() {
  local ns="${1}"
  local subnet_ip4="${2}"
  local subnet_ip6="${3}"
  local wan_if="${4}"
  local wan_gateway_ip4="${5}"
  local wan_subnet_ip4="${6}"
  local wan_gateway_ip6="${7}"
  local wan_subnet_ip6="${8}"
  local host_if="${9}"
  local host_ip4="${10}"
  local host_ip6="${11}"
  local ns_if="${12}"
  local ns_ip4="${13}"
  local ns_ip6="${14}"
  local table_id="${15}"

  local forward_table="$(get_forward_table_name $ns)"
  local postrouting_table="$(get_postrouting_table_name $ns)"

  (
    # Remove host rules
    ip addr flush dev "$host_if" scope global

    ip route del default via "$wan_gateway_ip4" dev "$wan_if" onlink table "$table_id"
    ip route del "$wan_subnet_ip4" dev "$wan_if" table "$table_id"
    ip route del "$subnet_ip4" dev "$host_if" table "$table_id"

    ip rule del from "$subnet_ip4" lookup "$table_id"

    ip -6 route del default via "$wan_gateway_ip6" dev "$wan_if" onlink table "$table_id"
    ip -6 route del fe80::/64 dev "$wan_if" table "$table_id"
    ip -6 route del "$wan_subnet_ip6" dev "$wan_if" table "$table_id"
    ip -6 route del "$subnet_ip6" dev "$host_if" table "$table_id"

    ip -6 rule del from "$subnet_ip6" lookup "$table_id"

    # Remove ns rules
    ip netns exec "$ns" ip addr flush dev "$ns_if" scope global

    ip netns exec "$ns" ip route del default via "$host_ip4"

    ip netns exec "$ns" ip -6 route del default via "${host_ip6%%/*}"

    # Remove iptables rules
    iptables -D FORWARD -j "$forward_table"
    iptables -t nat -D POSTROUTING -j "$postrouting_table"

    iptables -F "$forward_table"
    iptables -X "$forward_table"
    iptables -t nat -F "$postrouting_table"
    iptables -t nat -X "$postrouting_table"

    ip6tables -D FORWARD -j "$forward_table"
    ip6tables -t nat -D POSTROUTING -j "$postrouting_table"

    ip6tables -F "$forward_table"
    ip6tables -X "$forward_table"
    ip6tables -t nat -F "$postrouting_table"
    ip6tables -t nat -X "$postrouting_table"

    # Remove legacy rules
    iptables -t nat -D POSTROUTING -s "$subnet_ip4" -o "$wan_if" -j MASQUERADE
    iptables -D FORWARD -i "$host_if" -o "$wan_if" -j ACCEPT
    iptables -D FORWARD -i "$wan_if" -o "$host_if" -m state --state RELATED,ESTABLISHED -j ACCEPT
  ) 2>/dev/null || true
}

add() {
  local ns="${1}"
  local subnet_ip4="${2}"
  local subnet_ip6="${3}"
  local wan_if="${4}"
  local wan_gateway_ip4="${5}"
  local wan_gateway_ip6="${6}"

  validate_ns "$ns"

  if ip netns list | awk '{print $1}' | grep -qx "$ns"; then
    err "ns already used"
    return 1
  fi

  validate_subnet_ipv4 "$subnet_ip4" 24
  # TODO: validate_subnet_ipv6 "$subnet_ip6" 112
  validate_interface "$wan_if"
 
  local host_if="host-$ns"
  local ns_if="ns-$ns"

  if [ "${#host_if}" -gt 15 ] || [ "${#ns_if}" -gt 15 ]; then
    err "Derived interface names exceed 15 chars:"
    err "  host if: $host_if (${#host_if})"
    err "  ns   if: $ns_if (${#ns_if})"
    err "Choose a shorter ns-name"
    return 1
  fi

  local host_ip4="$(get_subnet_ipv4 "$subnet_ip4" 1)"
  local ns_ip4="$(get_subnet_ipv4 "$subnet_ip4" 2)"

  local host_ip6="$(get_subnet_ipv6 "$subnet_ip6" 1)"
  local ns_ip6="$(get_subnet_ipv6 "$subnet_ip6" 2)"

  local table_name="$ns"
  local table_id="$(reserve_rt_table "$table_name")"

  local wan_subnet_ip4="$(resolve_subnet_ipv4 "$wan_if")"
  local wan_gateway_ip4_auto="false"

  if [[ "$wan_gateway_ip4" == "auto" ]]; then
    wan_gateway_ip4="$(get_default_gateway "$wan_if" 4)"
    wan_gateway_ip4_auto="true"
  fi
  if [ -n "$wan_gateway_ip4" ]; then
    validate_ipv4 "$wan_gateway_ip4"
  fi

  local wan_subnet_ip6="$(resolve_subnet_ipv6 "$wan_if")"
  local wan_gateway_ip6_auto="false"

  if [[ "$wan_gateway_ip6" == "auto" ]]; then
    wan_gateway_ip6="$(get_default_gateway "$wan_if" 6)"
    wan_gateway_ip6_auto="true"
  fi
  if [ -n "$wan_gateway_ip6" ]; then
    validate_ipv6 "$wan_gateway_ip6"
  fi

  trap "
    remove_rules '$ns' \
      '$subnet_ip4' \
      '$subnet_ip6' \
      '$wan_if' \
      '$wan_gateway_ip4' \
      '$wan_subnet_ip4' \
      '$wan_gateway_ip6' \
      '$wan_subnet_ip6' \
      '$host_if' \
      '$host_ip4' \
      '$host_ip6' \
      '$ns_if' \
      '$ns_ip4' \
      '$ns_ip6' \
      '$table_id'
    remove_devices '$ns' '$host_if'
    free_rt_table '$table_id'
  " EXIT

  add_devices "$ns" "$host_if" "$ns_if"
  add_rules "$ns" \
    "$subnet_ip4" \
    "$subnet_ip6" \
    "$wan_if" \
    "$wan_gateway_ip4" \
    "$wan_subnet_ip4" \
    "$wan_gateway_ip6" \
    "$wan_subnet_ip6" \
    "$host_if" \
    "$host_ip4" \
    "$host_ip6" \
    "$ns_if" \
    "$ns_ip4" \
    "$ns_ip6" \
    "$table_id"
  save_state "$ns" \
    "$subnet_ip4" \
    "$subnet_ip6" \
    "$wan_if" \
    "$wan_gateway_ip4" \
    "$wan_gateway_ip4_auto" \
    "$wan_subnet_ip4" \
    "$wan_gateway_ip6" \
    "$wan_gateway_ip6_auto" \
    "$wan_subnet_ip6" \
    "$host_if" \
    "$host_ip4" \
    "$host_ip6" \
    "$ns_if" \
    "$ns_ip4" \
    "$ns_ip6" \
    "$table_id"

  trap - EXIT
  
  info "netns $ns added"
}

update() {
  local ns="${1}"
  local subnet_ip4="${2}"
  local subnet_ip6="${3}"
  local wan_if="${4}"
  local wan_gateway_ip4="${5}"
  local wan_gateway_ip6="${6}"

  validate_ns "$ns"
  validate_subnet_ipv4 "$subnet_ip4" 24
  # TODO: validate_subnet_ipv6 "$subnet_ip6" 112
  validate_interface "$wan_if"

  local host_ip4="$(get_subnet_ipv4 "$subnet_ip4" 1)"
  local ns_ip4="$(get_subnet_ipv4 "$subnet_ip4" 2)"

  local host_ip6="$(get_subnet_ipv6 "$subnet_ip6" 1)"
  local ns_ip6="$(get_subnet_ipv6 "$subnet_ip6" 2)"

  local wan_subnet_ip4="$(resolve_subnet_ipv4 "$wan_if")"
  local wan_gateway_ip4_auto="false"

  if [[ "$wan_gateway_ip4" == "auto" ]]; then
    wan_gateway_ip4="$(get_default_gateway "$wan_if" 4)"
    wan_gateway_ip4_auto="true"
  fi
  if [ -n "$wan_gateway_ip4" ]; then
    validate_ipv4 "$wan_gateway_ip4"
  fi

  local wan_subnet_ip6="$(resolve_subnet_ipv6 "$wan_if")"
  local wan_gateway_ip6_auto="false"

  if [[ "$wan_gateway_ip6" == "auto" ]]; then
    wan_gateway_ip6="$(get_default_gateway "$wan_if" 6)"
    wan_gateway_ip6_auto="true"
  fi
  if [ -n "$wan_gateway_ip6" ]; then
    validate_ipv6 "$wan_gateway_ip6"
  fi

  load_state "$ns"

  remove_rules "$ns" \
    "${SUBNET:-}" \
    "${SUBNET_IP6:-}" \
    "$WAN_IF" \
    "${WAN_GATEWAY:-}" \
    "${WAN_SUBNETL:-}" \
    "${WAN_GATEWAY_IP6:-}" \
    "${WAN_SUBNET_IP6:-}" \
    "$HOST_IF" \
    "${HOST_IP:-}" \
    "${HOST_IP6:-}" \
    "$NS_IF" \
    "${NS_IP:-}" \
    "${NS_IP6:-}" \
    "$TABLE_ID"

  trap "
    remove_rules '$ns' \
      '$subnet_ip4' \
      '$subnet_ip6' \
      '$wan_if' \
      '$wan_gateway_ip4' \
      '$wan_subnet_ip4' \
      '$wan_gateway_ip6' \
      '$wan_subnet_ip6' \
      '$HOST_IF' \
      '$host_ip4' \
      '$host_ip6' \
      '$NS_IF' \
      '$ns_ip4' \
      '$ns_ip6' \
      '$TABLE_ID'
  " EXIT

  add_rules "$ns" \
    "$subnet_ip4" \
    "$subnet_ip6" \
    "$wan_if" \
    "$wan_gateway_ip4" \
    "$wan_subnet_ip4" \
    "$wan_gateway_ip6" \
    "$wan_subnet_ip6" \
    "$HOST_IF" \
    "$host_ip4" \
    "$host_ip6" \
    "$NS_IF" \
    "$ns_ip4" \
    "$ns_ip6" \
    "$TABLE_ID"
  save_state "$ns" \
    "$subnet_ip4" \
    "$subnet_ip6" \
    "$wan_if" \
    "$wan_gateway_ip4" \
    "$wan_gateway_ip4_auto" \
    "$wan_subnet_ip4" \
    "$wan_gateway_ip6" \
    "$wan_gateway_ip6_auto" \
    "$wan_subnet_ip6" \
    "$HOST_IF" \
    "$host_ip4" \
    "$host_ip6" \
    "$NS_IF" \
    "$ns_ip4" \
    "$ns_ip6" \
    "$TABLE_ID"

  trap - EXIT
  
  info "netns $ns updated"
}

reload() {
  local ns="${1}"

  validate_ns "$ns"

  load_state "$ns"

  remove_rules "$ns" \
    "${SUBNET:-}" \
    "${SUBNET_IP6:-}" \
    "$WAN_IF" \
    "${WAN_GATEWAY:-}" \
    "${WAN_SUBNET:-}" \
    "${WAN_GATEWAY_IP6:-}" \
    "${WAN_SUBNET_IP6:-}" \
    "$HOST_IF" \
    "${HOST_IP:-}" \
    "${HOST_IP6:-}" \
    "$NS_IF" \
    "${NS_IP:-}" \
    "${NS_IP6:-}" \
    "$TABLE_ID"

  local wan_subnet_ip4="$(resolve_subnet_ipv4 "$WAN_IF")"
  local wan_gateway_ip4="$WAN_GATEWAY"
  local wan_gateway_ip4_auto="false"

  if [[ "${WAN_GATEWAY_AUTO:-}" == "true" ]]; then
    wan_gateway_ip4="$(get_default_gateway "$WAN_IF" 4)"
    wan_gateway_ip4_auto="true"
  fi

  local wan_subnet_ip6="$(resolve_subnet_ipv6 "$WAN_IF")"
  local wan_gateway_ip6="$WAN_GATEWAY_IP6"
  local wan_gateway_ip6_auto="false"

  if [[ "${WAN_GATEWAY_IP6_AUTO:-}" == "true" ]]; then
    wan_gateway_ip6="$(get_default_gateway "$WAN_IF" 6)"
    wan_gateway_ip6_auto="true"
  fi

  trap "
    remove_rules '$ns' \
      '${SUBNET:-}' \
      '${SUBNET_IP6:-}' \
      '$WAN_IF' \
      '$wan_gateway_ip4' \
      '$wan_subnet_ip4' \
      '$wan_gateway_ip6' \
      '$wan_subnet_ip6' \
      '$HOST_IF' \
      '${HOST_IP:-}' \
      '${HOST_IP6:-}' \
      '$NS_IF' \
      '${NS_IP:-}' \
      '${NS_IP6:-}' \
      '$TABLE_ID'
  " EXIT

  add_rules "$ns" \
    "${SUBNET:-}" \
    "${SUBNET_IP6:-}" \
    "$WAN_IF" \
    "$wan_gateway_ip4" \
    "$wan_subnet_ip4" \
    "$wan_gateway_ip6" \
    "$wan_subnet_ip6" \
    "$HOST_IF" \
    "${HOST_IP:-}" \
    "${HOST_IP6:-}" \
    "$NS_IF" \
    "${NS_IP:-}" \
    "${NS_IP6:-}" \
    "$TABLE_ID"
  save_state "$ns" \
    "${SUBNET:-}" \
    "${SUBNET_IP6:-}" \
    "$WAN_IF" \
    "$wan_gateway_ip4" \
    "$wan_gateway_ip4_auto" \
    "$wan_subnet_ip4" \
    "$wan_gateway_ip6" \
    "$wan_gateway_ip6_auto" \
    "$wan_subnet_ip6" \
    "$HOST_IF" \
    "${HOST_IP:-}" \
    "${HOST_IP6:-}" \
    "$NS_IF" \
    "${NS_IP:-}" \
    "${NS_IP6:-}" \
    "$TABLE_ID"

  trap - EXIT
  
  info "netns $ns reloaded"
}

remove() {
  local ns="${1}"

  validate_ns "$ns"

  load_state "$ns"

  remove_rules "$ns" \
    "${SUBNET:-}" \
    "${SUBNET_IP6:-}" \
    "$WAN_IF" \
    "${WAN_GATEWAY:-}" \
    "${WAN_SUBNET:-}" \
    "${WAN_GATEWAY_IP6:-}" \
    "${WAN_SUBNET_IP6:-}" \
    "$HOST_IF" \
    "${HOST_IP:-}" \
    "${HOST_IP6:-}" \
    "$NS_IF" \
    "${NS_IP:-}" \
    "${NS_IP6:-}" \
    "$TABLE_ID"
  remove_devices "$ns" "$HOST_IF"
  free_rt_table "$TABLE_ID"
  remove_state "$ns"

  info "netns $ns removed"
}

up() {
  local ns="${1}"

  validate_ns "$ns"

  load_state "$ns"

  sysctl -w net.ipv4.ip_forward=1
  sysctl -w net.ipv6.conf.all.forwarding=1

  ip link set "$HOST_IF" up
  ip netns exec "$ns" ip link set "$NS_IF" up

  reload "$ns"

  info "netns $ns up"
}

down() {
  local ns="${1}"

  validate_ns "$ns"

  load_state "$ns"

  ip link set "$HOST_IF" down
  ip netns exec "$ns" ip link set "$NS_IF" down

  info "netns $ns down"
}

list() {
  if [ ! -d "$STATE_DIR" ]; then
    return 0
  fi

  local files=("$STATE_DIR"/*)
  
  if [ ! -e "${files[0]}" ]; then
    return 0
  fi

  local table_format='%-15s %-21s %-40s %-12s %-21s %-21s %-40s %-40s %-6s\n'
  local table_width=$(echo "$table_format" | grep -oE '[0-9]+' | awk '{s+=$1+1} END {print s-1}')

  printf "$table_format" "NAMESPACE" "SUBNET" "SUBNET_IP6" "WAN-IF" "WAN-GATEWAY (IP4)" "WAN-SUBNET (IP4)" "WAN-GATEWAY (IP6)" "WAN-SUBNET (IP6)" "STATUS"
  printf '%'$table_width's\n' '' | tr ' ' '-'

  for state_file in "$STATE_DIR"/*; do
    [ -f "$state_file" ] || continue

    local ns="$(basename "$state_file")"

    load_state "$ns"

    local status="$(get_link_status "$ns" "$HOST_IF")"
    
    printf "$table_format" "$ns" "$SUBNET" "${SUBNET_IP6:-}" "$WAN_IF" "$WAN_GATEWAY" "$WAN_SUBNET" "${WAN_GATEWAY_IP6:-}" "${WAN_SUBNET_IP6:-}" "$status"
  done
}

exists() {
  local ns="${1}"

  validate_ns "$ns"

  if [[ "$(state_exists "$ns")" == "1" ]]; then
    return 0
  else
    return 1
  fi
}

schedule_link_reload() {
  local ifname="$1"

  local timeout="$(($(now_ms) + SCHEDULER_DELAY_MS))"

  link_reload_timeouts["$ifname"]="$timeout"
}

fire_link_reloads() {
  local now="$(now_ms)"

  for ifname in "${!link_reload_timeouts[@]}"; do
    local timeout="${link_reload_timeouts[$ifname]}"

    [[ -n "$timeout" ]] || continue

    if (( now >= timeout )); then
      unset 'link_reload_timeouts[$ifname]'

      debug "Calling scheduled link reload for $ifname"
      
      link_reload "$ifname"
    fi
  done
}

handle_link_line() {
  local line="$1"

  if [[ "$line" =~ ^Deleted[[:space:]] ]]; then
    return 0
  fi

  if [[ "$line" =~ ^[0-9]+:[[:space:]]([^:]+): ]]; then
    local ifname="${BASH_REMATCH[1]}"

    if is_own_interface "$ifname"; then
      return 0
    fi

    debug "Interface $ifname changed"

    schedule_link_reload "$ifname"
  fi
}

handle_addr_line() {
  local line="$1"

  if [[ "$line" =~ ^(Deleted[[:space:]]+)?[0-9]+:[[:space:]]([^[:space:]]+) ]]; then
    local ifname="${BASH_REMATCH[2]}"

    if is_own_interface "$ifname"; then
      return 0
    fi

    debug "Address changed of interface $ifname"

    schedule_link_reload "$ifname"
  fi
}

handle_route_line() {
  local line="$1"

  if ! printf '%s' "$line" | grep -qE '(^|[[:space:]])table[[:space:]]+main([[:space:]]|$)'; then
    return 0
  fi

  if [[ "$line" =~ (^|[[:space:]])default([[:space:]]|$) ]] && [[ "$line" =~ [[:space:]]dev[[:space:]]([^[:space:]]+) ]]; then
    local ifname="${BASH_REMATCH[1]}"

    if is_own_interface "$ifname"; then
      return 0
    fi

    debug "Default route changed of interface $ifname"

    schedule_link_reload "$ifname"
  fi
}

get_updates() {
  local prefix=()
  
  if command -v stdbuf >/dev/null 2>&1; then
    prefix=(stdbuf -oL -eL)
  fi

  ("${prefix[@]}" ip -o monitor link    2>/dev/null | sed -u "s/^/[link] /") &
  ("${prefix[@]}" ip -o monitor address 2>/dev/null | sed -u "s/^/[addr] /") &
  ("${prefix[@]}" ip -o monitor route   2>/dev/null | sed -u 's/^/[route] /') &
  wait
}

watch() {
  exec 3< <(get_updates)

  while true; do
    if IFS= read -r -t "$(awk -v ms="$SCHEDULER_TICK_MS" 'BEGIN{printf "%.3f\n", ms/1000}')" line <&3; then
      case "$line" in
        "[link] "*)  handle_link_line "${line#"[link] "}" ;;
        "[addr] "*)  handle_addr_line "${line#"[addr] "}" ;;
        "[route] "*) handle_route_line "${line#"[route] "}" ;;
        *) : ;;
      esac
    fi

    fire_link_reloads
  done
}

link_reload() {
  local if="${1}"

  if is_own_interface "$if"; then
    return 0
  fi

  for state_file in "$STATE_DIR"/*; do
    [ -f "$state_file" ] || continue

    local ns="$(basename "$state_file")"

    (
      load_state "$ns"

      if [[ "$if" == "$WAN_IF" ]]; then
        # Restoring routes after interface down or removed
        reload "$ns"
      fi
    )
  done
}

case "$ACTION" in
  add)
    if [ "$#" -ne 7 ]; then
      err "add requires 6 arguments"
      usage
      exit 1
    fi
    add "${2}" "${3}" "${4}" "${5}" "${6}" "${7}"
    ;;
  update)
    if [ "$#" -ne 7 ]; then
      err "update requires 6 arguments"
      usage
      exit 1
    fi
    update "${2}" "${3}" "${4}" "${5}" "${6}" "${7}"
    ;;
  reload)
    if [ "$#" -ne 2 ]; then
      err "reload requires 1 arguments"
      usage
      exit 1
    fi
    reload "${2}"
    ;;
  remove)
    if [ "$#" -ne 2 ]; then
      err "remove requires 1 arguments"
      usage
      exit 1
    fi
    remove "${2}"
    ;;
  up)
    if [ "$#" -ne 2 ]; then
      err "up requires 1 arguments"
      usage
      exit 1
    fi
    up "${2}"
    ;;
  down)
    if [ "$#" -ne 2 ]; then
      err "down requires 1 arguments"
      usage
      exit 1
    fi
    down "${2}"
    ;;
  list) list ;;
  exists)
    if [ "$#" -ne 2 ]; then
      err "exists requires 1 arguments"
      usage
      exit 1
    fi
    exists "${2}"
    ;;
  watch) watch ;;
  link-reload)
    if [ "$#" -ne 2 ]; then
      err "link-reload requires 1 arguments"
      usage
      exit 1
    fi
    link_reload "${2}"
    ;;
  *)
    err "Unknown action"
    exit 1
    ;;
esac
