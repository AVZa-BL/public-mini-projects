#!/bin/bash
# Checks next_version.sh without touching git.
set -u
cd "$(dirname "$0")" || exit 1
pass=0
expect() {
  local want=$1; shift
  local got
  got=$("$@" 2>&1 | head -n 1) || true
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
  else
    echo "FAIL: $* -> '$got', expected '$want'"; exit 1
  fi
}
expect "version=1.0.0" ./next_version.sh --tags "" --message "x"
expect "version=1.0.1" ./next_version.sh --tags "mirror-v1.0.0" --message "Fix a thing"
expect "version=1.2.4" ./next_version.sh --tags "mirror-v1.2.3 mirror-v1.1.9 mirror-v0.9.0" --message "patch"
expect "version=1.3.0" ./next_version.sh --tags "mirror-v1.2.3" --message "Add a menu #minor"
expect "version=2.0.0" ./next_version.sh --tags "mirror-v1.2.3" --message "New layout #major"
expect "version=1.2.4" ./next_version.sh --tags "mirror-v1.2.3 standartize-v3.0.0 v9.9.9 mirror-vnext" --message "ignore foreign tags"
expect "version=1.10.0" ./next_version.sh --tags "mirror-v1.9.7 mirror-v1.2.3" --bump minor
expect "version=2.0.0" ./next_version.sh --tags "mirror-v1.9.7" --bump major --message "#minor is ignored with an explicit bump"
expect "version=1.9.8" ./next_version.sh --tags "mirror-v1.9.7" --bump patch --message "#major is ignored with an explicit bump"
expect "version=1.0.11" ./next_version.sh --tags "mirror-v1.0.9 mirror-v1.0.10" --message "numeric, not lexical"
expect "tag=mirror-v1.0.1" bash -c './next_version.sh --tags "mirror-v1.0.0" --message "x" | sed -n 2p'
# Outside a checkout (no tags at all) the floor mirror-v1.0.8 still counts.
outside_git() {
  local here=$PWD
  (cd "$(mktemp -d)" && "$here/next_version.sh" --message "x")
}
expect "version=1.0.9" outside_git
if ./next_version.sh --bump weird --tags "" >/dev/null 2>&1; then echo "FAIL: bad bump accepted"; exit 1; fi
pass=$((pass + 1))
echo "All $pass next_version checks passed."
