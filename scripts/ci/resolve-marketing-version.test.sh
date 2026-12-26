#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="${here}/resolve-marketing-version.sh"

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" != "$actual" ]]; then
    echo "FAIL: ${desc}: expected '${expected}', got '${actual}'" >&2
    exit 1
  fi
  echo "ok: ${desc}"
}

assert_eq "three parts" "1.4.0" "$("$script" 1.4.0)"
assert_eq "two parts"   "1.4"   "$("$script" 1.4)"

assert_reject() {
  local desc="$1"; shift
  if "$script" "$@" 2>/dev/null; then
    echo "FAIL: ${desc}: expected non-zero exit, got success" >&2
    exit 1
  fi
  echo "ok: ${desc}"
}

assert_reject "no version"
assert_reject "empty version" ""
# shellcheck disable=SC2016 # the literal text is the attack
assert_reject "command substitution" '1.2.3$(whoami)'
assert_reject "injected build setting" "1.4.0 CURRENT_PROJECT_VERSION=999"
assert_reject "second line" $'1.4.0\ntag=v9.9.9'
assert_reject "leading v" v1.4.0
assert_reject "not a number" foo

echo "ALL PASS"
