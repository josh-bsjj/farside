#!/bin/sh
# Safe check for Mac/Push.swift: compile + input-validation paths only. Never reaches the Keychain or launchd.
set -eu
cd "$(dirname "$0")/.."
bin="$(mktemp -d)/SidecarPush"
trap 'rm -rf "$(dirname "$bin")"' EXIT
swiftc -O -target arm64-apple-macos14 Mac/Push.swift -o "$bin"
expect() { # expect <exit-code> <stderr-substring> <stdin> <args...>
  want=$1 msg=$2 input=$3; shift 3
  set +e; err=$(printf '%s' "$input" | "$bin" "$@" 2>&1 >/dev/null); got=$?; set -e
  [ "$got" = "$want" ] || { echo "FAIL $*: exit $got, want $want ($err)"; exit 1; }
  case $err in *"$msg"*) ;; *) echo "FAIL $*: stderr '$err' lacks '$msg'"; exit 1;; esac
}
expect 2 usage ''
expect 2 usage '' run /bin/sh
expect 2 absolute '' run node /etc/hosts
expect 2 'not executable' '' run /nonexistent/node /etc/hosts
expect 1 'under launchd' '' run /bin/sh /etc/hosts
expect 2 'unencrypted private key' 'not a pem' store
expect 2 'unencrypted private key' "-----BEGIN PRIVATE KEY-----$(head -c 3000 /dev/zero | tr '\0' a)" store
expect 2 'unencrypted private key' '-----BEGIN ENCRYPTED PRIVATE KEY-----' store
echo "pushkey.test.sh: ok"
