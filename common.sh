#!/bin/bash

source "/usr/local/lib/awesome-linux/logging.sh"

validate_ns() {
  local ns="${1}"

  if [ -z "$ns" ]; then
    err "ns required."
    return 1
  fi

  if [[ ! "$ns" =~ ^[a-zA-Z0-9_-]+$ ]] || [ "${#ns}" -gt 15 ]; then
    err "Invalid namespace name (use alphanumeric, -, _ only, max 15 chars)"
    return 1
  fi
}