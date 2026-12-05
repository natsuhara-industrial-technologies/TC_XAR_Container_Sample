#!/usr/bin/env bash
# SPDX-License-Identifier: Zero-Clause BSD

set -euo pipefail

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="${REPO_ROOT}/setup-host.sh"
TMPDIR_TEST=$(mktemp -d)
trap 'rm -rf -- "$TMPDIR_TEST"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

assert_eq() {
  local name="$1"
  local expected="$2"
  local actual="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass "$name"
  else
    fail "$name (expected: [$expected], actual: [$actual])"
  fi
}

# 1. --filter tests with fixture lines
filter_fixture=$(cat <<'EOF'
1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever
2: eth0    inet 10.1.2.3/24 brd 10.1.2.255 scope global dynamic eth0\       valid_lft 86000sec preferred_lft 86000sec
3: docker0    inet 172.17.0.1/16 brd 172.17.255.255 scope global docker0\       valid_lft forever preferred_lft forever
4: br-abcdef    inet 192.168.20.1/24 brd 192.168.20.255 scope global br-abcdef\       valid_lft forever preferred_lft forever
5: eth1    inet 192.168.20.50/24 brd 192.168.20.255 scope global eth1\       valid_lft forever preferred_lft forever
6: eth2    inet 192.168.200.5/24 brd 192.168.200.255 scope global eth2\       valid_lft forever preferred_lft forever
7: veth9a8b7c@if2    inet 10.99.0.1/24 scope global veth9a8b7c\       valid_lft forever preferred_lft forever
8: docker_gwbridge    inet 172.18.0.1/16 scope global docker_gwbridge\       valid_lft forever preferred_lft forever
9: eth3    inet 192.168.21.1/24 scope global eth3\       valid_lft forever preferred_lft forever
10: eth4    inet6 fe80::1/64 scope global eth4
malformed line without proper fields
EOF
)

expected_filter=$(printf 'eth0 10.1.2.3\neth2 192.168.200.5\neth3 192.168.21.1')
actual_filter=$(printf '%s\n' "$filter_fixture" | bash "$SCRIPT" --filter)
assert_eq "filter keeps eligible IPv4 globals and drops docker/bridge/compose/veth/host/invalid" "$expected_filter" "$actual_filter"

# 2. --render-auth valid credentials
expected_auth=$(printf 'machine deb.beckhoff.com login a@b.c password s3cret\nmachine deb-mirror.beckhoff.com login a@b.c password s3cret')
actual_auth=$(printf 'a@b.c\ns3cret\n' | bash "$SCRIPT" --render-auth)
assert_eq "render-auth emits two machine lines for valid credentials" "$expected_auth" "$actual_auth"

# 3. --render-auth rejects password with space, non-zero exit, no stdout
auth_err_out=""
auth_err_rc=0
auth_err_out=$(printf 'a@b.c\ns3 cret\n' | bash "$SCRIPT" --render-auth 2>/dev/null) || auth_err_rc=$?
if (( auth_err_rc != 0 )) && [[ -z "$auth_err_out" ]]; then
  pass "render-auth rejects password with space with no stdout"
else
  fail "render-auth rejects password with space (rc=$auth_err_rc, out=[$auth_err_out])"
fi

# 4. --render-auth rejects empty password
auth_empty_rc=0
auth_empty_out=$(printf 'a@b.c\n\n' | bash "$SCRIPT" --render-auth 2>/dev/null) || auth_empty_rc=$?
if (( auth_empty_rc != 0 )) && [[ -z "$auth_empty_out" ]]; then
  pass "render-auth rejects empty password"
else
  fail "render-auth rejects empty password (rc=$auth_empty_rc, out=[$auth_empty_out])"
fi

# 5. --render-mqtt on repo mqtt.xml with 10.1.2.3
rendered_mqtt=$(bash "$SCRIPT" --render-mqtt 10.1.2.3 "${REPO_ROOT}/mqtt.xml")
if [[ "$rendered_mqtt" == *"<Address Port=\"1883\">10.1.2.3</Address>"* ]] \
  && [[ "$rendered_mqtt" != *"ip-address-of-container-host"* ]] \
  && [[ "$rendered_mqtt" == *"<Topic>AdsOverMqtt</Topic>"* ]] \
  && [[ "$rendered_mqtt" == *'Unidirectional="true"'* ]]; then
  pass "render-mqtt replaces only placeholder and preserves AdsOverMqtt and Unidirectional"
else
  fail "render-mqtt output unexpected: [$rendered_mqtt]"
fi

# 6. --render-mqtt allows 192.168.20.1 (legal IPv4 for renderer)
rendered_compose_ip=$(bash "$SCRIPT" --render-mqtt 192.168.20.1 "${REPO_ROOT}/mqtt.xml")
if [[ "$rendered_compose_ip" == *"<Address Port=\"1883\">192.168.20.1</Address>"* ]]; then
  pass "render-mqtt accepts 192.168.20.1 as a legal IPv4 address"
else
  fail "render-mqtt rejected 192.168.20.1"
fi

# 7. --render-mqtt rejects invalid IPv4 10.1.2.3.4
mqtt_bad_rc=0
bash "$SCRIPT" --render-mqtt 10.1.2.3.4 "${REPO_ROOT}/mqtt.xml" >/dev/null 2>&1 || mqtt_bad_rc=$?
if (( mqtt_bad_rc != 0 )); then
  pass "render-mqtt rejects 10.1.2.3.4"
else
  fail "render-mqtt should reject 10.1.2.3.4"
fi

# 8. --render-mqtt rejects template with zero or two placeholders
printf '<TcConfig><Address>10.0.0.1</Address></TcConfig>\n' > "${TMPDIR_TEST}/no-placeholder.xml"
mqtt_zero_rc=0
bash "$SCRIPT" --render-mqtt 10.1.2.3 "${TMPDIR_TEST}/no-placeholder.xml" >/dev/null 2>&1 || mqtt_zero_rc=$?
if (( mqtt_zero_rc != 0 )); then
  pass "render-mqtt rejects template without placeholder"
else
  fail "render-mqtt should reject template without placeholder"
fi

printf '<TcConfig>ip-address-of-container-host ip-address-of-container-host</TcConfig>\n' > "${TMPDIR_TEST}/dup-placeholder.xml"
mqtt_dup_rc=0
bash "$SCRIPT" --render-mqtt 10.1.2.3 "${TMPDIR_TEST}/dup-placeholder.xml" >/dev/null 2>&1 || mqtt_dup_rc=$?
if (( mqtt_dup_rc != 0 )); then
  pass "render-mqtt rejects template with duplicate placeholder"
else
  fail "render-mqtt should reject template with duplicate placeholder"
fi

# 9. --nft-changed on missing path prints changed
nft_missing=$(bash "$SCRIPT" --nft-changed "${TMPDIR_TEST}/does-not-exist.conf")
assert_eq "nft-changed on missing path prints changed" "changed" "$nft_missing"

# 10. --nft-changed on file with README rules prints unchanged
cat <<'EOF' > "${TMPDIR_TEST}/readme-nft.conf"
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
nft_same=$(bash "$SCRIPT" --nft-changed "${TMPDIR_TEST}/readme-nft.conf")
assert_eq "nft-changed on README rules prints unchanged" "unchanged" "$nft_same"

# 11. --nft-changed on file with one extra word prints changed
cat <<'EOF' > "${TMPDIR_TEST}/extra-word-nft.conf"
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
extra
EOF
nft_diff=$(bash "$SCRIPT" --nft-changed "${TMPDIR_TEST}/extra-word-nft.conf")
assert_eq "nft-changed on file with extra word prints changed" "changed" "$nft_diff"

# 12. Verify tracked files were not modified
tracked_diff=$(git -C "$REPO_ROOT" diff -- mqtt.xml tc31-xar-base/apt-config/bhf.conf)
assert_eq "tracked mqtt.xml and bhf.conf are untouched" "" "$tracked_diff"

printf '\nPassed: %d, Failed: %d\n' "$PASS_COUNT" "$FAIL_COUNT"
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
