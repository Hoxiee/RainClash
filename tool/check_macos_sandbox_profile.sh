#!/usr/bin/env bash
# Renders the Core sandbox profile built by rc_exec_core and runs /bin/echo under it
# with sandbox-exec, so a dyld change on a new macOS fails here instead of silently
# killing every managed Core before Go code runs (issue #11).
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "SKIP: the Core sandbox profile check needs macOS (found $(uname -s))."
  exit 0
fi
if ! command -v sandbox-exec >/dev/null 2>&1; then
  echo "SKIP: sandbox-exec is not available on this macOS."
  exit 0
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source_dir="$root/macos/PrivilegedHelper"
work="$(mktemp -d "${TMPDIR:-/tmp}/rc-sandbox.XXXXXX")"
trap 'rm -rf "$work"' EXIT
scope="$(cd -P "$work" && mkdir scope && cd scope && pwd -P)"

cat >"$work/render.c" <<'C'
#include "CoreSpawn.h"
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    char *profile = rc_core_sandbox_profile(argv[1], argv[2]);
    if (!profile) return 1;
    fputs(profile, stdout);
    free(profile);
    return 0;
}
C

cc -Wno-deprecated-declarations -I "$source_dir" \
  -o "$work/render" "$work/render.c" "$source_dir/CoreSpawn.c"

profile="$("$work/render" "$scope" /bin/echo)"
if [[ "$profile" != *'(require-not (literal "/"))'* ]]; then
  echo "FAIL: the rendered profile does not allow reading the root directory." >&2
  exit 1
fi

status=0
output="$(sandbox-exec -p "$profile" /bin/echo ok 2>&1)" || status=$?
if [[ "$status" -ne 0 || "$output" != "ok" ]]; then
  echo "FAIL: /bin/echo exited with $status under the Core sandbox profile (macOS $(sw_vers -productVersion))." >&2
  echo "$output" >&2
  echo "Profile: $profile" >&2
  exit 1
fi
echo "OK: /bin/echo runs under the Core sandbox profile (macOS $(sw_vers -productVersion))."
