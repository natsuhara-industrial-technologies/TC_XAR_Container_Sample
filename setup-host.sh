#!/usr/bin/env bash
# SPDX-License-Identifier: Zero-Clause BSD

set -euo pipefail

readonly AUTH_DIR="/etc/apt/auth.conf.d"
readonly AUTH_FILE="${AUTH_DIR}/bhf.conf"
readonly IMAGE_ID="tc31-xar-base:latest"
readonly NFT_DIR="/etc/nftables.conf.d"
readonly NFT_FILE="${NFT_DIR}/60-mosquitto-container.conf"
readonly MQTT_PLACEHOLDER="ip-address-of-container-host"

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

is_valid_ipv4() {
  local addr="$1"
  if [[ ! "$addr" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    return 1
  fi
  local o1="${BASH_REMATCH[1]}"
  local o2="${BASH_REMATCH[2]}"
  local o3="${BASH_REMATCH[3]}"
  local o4="${BASH_REMATCH[4]}"
  local o
  for o in "$o1" "$o2" "$o3" "$o4"; do
    if [[ "$o" =~ ^0[0-9] ]] || (( 10#$o > 255 )); then
      return 1
    fi
  done
  return 0
}

is_compose_subnet() {
  local addr="$1"
  local o1 o2 o3 o4
  IFS=. read -r o1 o2 o3 o4 <<< "$addr"
  (( 10#$o1 == 192 && 10#$o2 == 168 && 10#$o3 == 20 ))
}

filter_addresses() {
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    local -a fields=()
    read -r -a fields <<< "$line"
    if (( ${#fields[@]} < 6 )); then
      continue
    fi

    local idx="${fields[0]}"
    local iface="${fields[1]}"
    local family="${fields[2]}"
    local cidr="${fields[3]}"

    [[ "$idx" =~ ^[0-9]+:$ ]] || continue
    [[ "$family" == "inet" ]] || continue

    case "$iface" in
      docker0|docker_gwbridge|br-*|veth*)
        continue
        ;;
    esac

    local has_scope_global=0
    local i
    for (( i = 4; i < ${#fields[@]} - 1; i++ )); do
      if [[ "${fields[i]}" == "scope" && "${fields[i+1]}" == "global" ]]; then
        has_scope_global=1
        break
      fi
    done
    (( has_scope_global == 1 )) || continue

    local addr="$cidr"
    if [[ "$cidr" == */* ]]; then
      addr="${cidr%%/*}"
      local prefix="${cidr#*/}"
      [[ "$prefix" =~ ^[0-9]+$ ]] || continue
      (( 10#$prefix >= 0 && 10#$prefix <= 32 )) || continue
    fi

    is_valid_ipv4 "$addr" || continue
    is_compose_subnet "$addr" && continue

    printf '%s %s\n' "$iface" "$addr"
  done
}

render_auth() {
  local login="" password="" extra=""
  if ! IFS= read -r login; then
    echo "Error: login is required." >&2
    return 1
  fi

  local pw_eof=0
  if ! IFS= read -r password; then
    pw_eof=1
  fi

  if (( pw_eof == 0 )); then
    if IFS= read -r extra || [[ -n "$extra" ]]; then
      unset password
      echo "Error: credentials must not contain newlines." >&2
      return 1
    fi
  fi

  if [[ -z "$login" || -z "$password" ]]; then
    unset password
    echo "Error: login and password must not be empty." >&2
    return 1
  fi

  if [[ "$login" =~ [[:space:]] || "$password" =~ [[:space:]] ]]; then
    unset password
    echo "Error: login and password must not contain whitespace." >&2
    return 1
  fi

  printf 'machine deb.beckhoff.com login %s password %s\n' "$login" "$password"
  printf 'machine deb-mirror.beckhoff.com login %s password %s\n' "$login" "$password"
  unset password
}

render_mqtt() {
  if (( $# != 2 )); then
    echo "Usage: $0 --render-mqtt ADDR TEMPLATE" >&2
    return 1
  fi

  local addr="$1"
  local template="$2"

  if ! is_valid_ipv4 "$addr"; then
    echo "Error: invalid IPv4 address: ${addr}" >&2
    return 1
  fi

  if [[ ! -f "$template" || ! -r "$template" ]]; then
    echo "Error: template is not readable: ${template}" >&2
    return 1
  fi

  local content
  content=$(cat -- "$template"; printf x)
  content=${content%x}

  if [[ "$content" != *"$MQTT_PLACEHOLDER"* ]]; then
    echo "Error: placeholder ${MQTT_PLACEHOLDER} not found in ${template}." >&2
    return 1
  fi

  local prefix=${content%%"$MQTT_PLACEHOLDER"*}
  local rest=${content#*"$MQTT_PLACEHOLDER"}
  if [[ "$rest" == *"$MQTT_PLACEHOLDER"* ]]; then
    echo "Error: placeholder ${MQTT_PLACEHOLDER} appears more than once in ${template}." >&2
    return 1
  fi

  printf '%s%s%s' "$prefix" "$addr" "$rest"
}

desired_nft_rules() {
  cat <<'EOF'
table inet filter {
  chain input {
    tcp dport 1883 accept
  }
  chain forward {
    type filter hook forward priority 0; policy drop;
    tcp sport 1883 accept
    tcp dport 1883 accept
  }
}
EOF
}

nft_changed() {
  if (( $# != 1 )); then
    echo "Usage: $0 --nft-changed FILE" >&2
    return 1
  fi

  local file="$1"
  if [[ ! -e "$file" ]]; then
    printf 'changed\n'
    return 0
  fi

  if [[ ! -f "$file" || ! -r "$file" ]]; then
    echo "Error: cannot read ${file}." >&2
    return 1
  fi

  local status=0
  desired_nft_rules | cmp -s -- "$file" - || status=$?
  if (( status == 0 )); then
    printf 'unchanged\n'
    return 0
  elif (( status == 1 )); then
    printf 'changed\n'
    return 0
  else
    echo "Error: failed to compare ${file}." >&2
    return 1
  fi
}

run_interactive() {
  if (( EUID != 0 )); then
    echo "Error: setup-host.sh must be run as root. Re-run with: sudo $0" >&2
    exit 1
  fi

  local login="" password=""
  printf 'myBeckhoff login: '
  if ! IFS= read -r login; then
    echo "Error: login is required." >&2
    exit 1
  fi
  printf 'myBeckhoff password: '
  if ! IFS= read -r -s password; then
    printf '\n'
    unset password
    echo "Error: password is required." >&2
    exit 1
  fi
  printf '\n'

  if [[ -z "$login" || -z "$password" || "$login" =~ [[:space:]] || "$password" =~ [[:space:]] ]]; then
    unset password
    echo "Error: login and password must be non-empty and contain no whitespace." >&2
    exit 1
  fi

  mkdir -p -- "$AUTH_DIR"
  local old_umask
  old_umask=$(umask)
  umask 077
  local tmp_auth
  tmp_auth=$(mktemp -- "${AUTH_DIR}/.bhf.conf.XXXXXX")
  chmod 600 -- "$tmp_auth"
  if ! printf '%s\n%s\n' "$login" "$password" | render_auth > "$tmp_auth"; then
    unset password
    rm -f -- "$tmp_auth"
    umask "$old_umask"
    exit 1
  fi
  unset password

  local auth_changed=1
  if [[ -f "$AUTH_FILE" ]] && cmp -s -- "$AUTH_FILE" "$tmp_auth"; then
    auth_changed=0
  fi
  mv -f -- "$tmp_auth" "$AUTH_FILE"
  umask "$old_umask"

  if (( auth_changed == 1 )) || ! docker image inspect "$IMAGE_ID" >/dev/null 2>&1; then
    make -C "$SCRIPT_DIR" build-image "APT_AUTH_CONF=${AUTH_FILE}"
  else
    printf 'Skipping image build: %s exists and %s is unchanged.\n' "$IMAGE_ID" "$AUTH_FILE"
  fi

  local nft_state
  nft_state=$(nft_changed "$NFT_FILE")
  if [[ "$nft_state" == "changed" ]]; then
    mkdir -p -- "$NFT_DIR"
    local tmp_nft
    tmp_nft=$(mktemp -- "${NFT_DIR}/.60-mosquitto-container.conf.XXXXXX")
    if ! desired_nft_rules > "$tmp_nft"; then
      rm -f -- "$tmp_nft"
      exit 1
    fi
    chmod 0644 -- "$tmp_nft"
    local backup=""
    if [[ -f "$NFT_FILE" ]]; then
      backup=$(mktemp -- "${NFT_DIR}/.60-mosquitto-container.conf.bak.XXXXXX")
      cp -a -- "$NFT_FILE" "$backup"
    fi
    mv -f -- "$tmp_nft" "$NFT_FILE"
    # Reloading nftables flushes Docker-managed rules; restart Docker only when rules changed.
    # Restore the previous file if either command fails, so the next run retries.
    if ! systemctl reload nftables || ! systemctl restart docker; then
      if [[ -n "$backup" ]]; then
        mv -f -- "$backup" "$NFT_FILE"
      else
        rm -f -- "$NFT_FILE"
      fi
      exit 1
    fi
    if [[ -n "$backup" ]]; then
      rm -f -- "$backup"
    fi
  fi

  local -a candidates=()
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] && candidates+=("$line")
  done < <(ip -4 -o address show scope global | filter_addresses)

  if (( ${#candidates[@]} == 0 )); then
    echo "Error: no eligible host IPv4 addresses found." >&2
    exit 1
  fi

  local choice=""
  PS3="Select host interface for ADS-over-MQTT: "
  select choice in "${candidates[@]}"; do
    if [[ -n "$choice" ]]; then
      break
    fi
    if [[ -z "${REPLY:-}" ]]; then
      continue
    fi
    echo "Invalid selection. Enter a number from 1 to ${#candidates[@]}." >&2
  done

  if [[ -z "$choice" ]]; then
    echo "Error: no interface selected." >&2
    exit 1
  fi

  local selected_addr="${choice#* }"
  local mqtt_template="${SCRIPT_DIR}/mqtt.xml"
  local mqtt_dest="${SCRIPT_DIR}/mqtt.local.xml"
  local tmp_mqtt
  tmp_mqtt=$(mktemp -- "${SCRIPT_DIR}/.mqtt.local.xml.XXXXXX")
  if ! render_mqtt "$selected_addr" "$mqtt_template" > "$tmp_mqtt"; then
    rm -f -- "$tmp_mqtt"
    exit 1
  fi
  chmod 0644 -- "$tmp_mqtt"
  mv -f -- "$tmp_mqtt" "$mqtt_dest"
  if [[ -n "${SUDO_USER:-}" ]]; then
    chown -- "$SUDO_USER" "$mqtt_dest"
  fi

  printf '%s\n' "$mqtt_dest"
  printf '%s\n' "Copy mqtt.local.xml to the Windows TwinCAT Routes directory and initialize the ADS router outside this script."
}

main() {
  if (( $# == 0 )); then
    run_interactive
    return
  fi

  case "$1" in
    --filter)
      shift
      if (( $# != 0 )); then
        echo "Usage: $0 --filter" >&2
        exit 1
      fi
      filter_addresses
      ;;
    --render-auth)
      shift
      if (( $# != 0 )); then
        echo "Usage: $0 --render-auth" >&2
        exit 1
      fi
      render_auth
      ;;
    --render-mqtt)
      shift
      render_mqtt "$@"
      ;;
    --nft-changed)
      shift
      nft_changed "$@"
      ;;
    *)
      echo "Usage: $0 [--filter | --render-auth | --render-mqtt ADDR TEMPLATE | --nft-changed FILE]" >&2
      exit 1
      ;;
  esac
}

main "$@"
