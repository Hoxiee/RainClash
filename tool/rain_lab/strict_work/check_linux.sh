#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
output=${1:-"$root/.dart_tool/strict_work/linux"}
managed=${2:-}
[[ -z "$managed" || "$managed" == --managed ]] || { echo 'Expected optional --managed' >&2; exit 1; }
if [[ "$managed" == --managed ]]; then
    command -v cc >/dev/null
    sudo -n true
fi
mkdir -p -- "$output"
output=$(cd "$output" && pwd)
printf '%s\n' '{"platform":"linux","componentChecks":"incomplete","p1aAccepted":false}' >"$output/result.json"
[[ $(uname -s) == Linux ]] || { echo 'Run this check on Linux' >&2; exit 1; }
for command in dart go cargo python3 ip unshare wg nft; do
    command -v "$command" >/dev/null || { echo "Missing prerequisite: $command" >&2; exit 1; }
done
export GOOS=linux GOARCH
GOARCH=$(go env GOHOSTARCH)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
run() {
    local name=$1
    shift
    echo "Running $name"
    if ! "$@" >"$output/$name.log" 2>&1; then
        cat "$output/$name.log" >&2
        echo "Failed: $name ($output/$name.log)" >&2
        exit 1
    fi
}
cd "$root"
git rev-parse HEAD >"$output/source.txt"
git status --short >>"$output/source.txt"
git -C rain-core rev-parse HEAD >>"$output/source.txt"
git -C rain-core status --short >>"$output/source.txt"
sha256sum rain-core/patches/rainclash/0040-terminal-egress.patch rain-core/patches/rainclash/0081-outbound-config.patch >>"$output/source.txt"
run engine dart tool/mihomo.dart apply
run source-start python3 tool/rain_lab/strict_work/fingerprint.py "$output/sources.json"
cd core
run core env CGO_ENABLED=0 go test -tags=with_gvisor ./workpolicy ./sitelock ./extensions ./telegram ./cmd/core . -timeout 180s
run race env CGO_ENABLED=1 go test -race -tags=with_gvisor ./workpolicy ./sitelock ./extensions ./telegram ./cmd/core . \
    -run 'Work|Recovery|Coordinator|TransportDomain|HostJournal|HostClient' -timeout 90s
run build-wg env CGO_ENABLED=0 go test -c -o "$scratch/workpolicy.test" ./workpolicy
run build-tun env CGO_ENABLED=0 go test -tags=with_gvisor -c -o "$scratch/tun.test" .
run build-core env CGO_ENABLED=0 go build -tags=with_gvisor -o "$output/RainClashCore" ./cmd/core
cd "$root/services/helper"
run rust-format cargo fmt --check
run rust cargo test -q
core_hash=$(sha256sum "$output/RainClashCore" | cut -d ' ' -f 1)
run build-helper env CORE_SHA256="$core_hash" cargo build --release
cp target/release/helper "$output/RainClashHelper"
cargo test --no-run --message-format=json >"$scratch/helper.json" 2>"$output/build-helper-test.log"
helper=$(python3 - "$scratch/helper.json" <<'PY'
import json, sys
executables = [entry['executable'] for line in open(sys.argv[1])
               if (entry := json.loads(line)).get('executable')]
if len(executables) != 1:
    raise SystemExit('Expected one Helper test executable')
print(executables[0])
PY
)
cd "$root"
lab="$root/tool/rain_lab/strict_work/linux.sh"
run wireguard "$lab" "$scratch/workpolicy.test" -test.run '^TestWireGuardLab$' -test.v -test.timeout 60s
run tun "$lab" "$scratch/tun.test" -test.run '^TestWorkTunNativeLab$' -test.v -test.timeout 60s
run runtime "$lab" "$scratch/tun.test" -test.run '^TestWorkRuntimeNativeLab$' -test.v -test.timeout 60s
run host "$lab" "$helper" --ignored work_guard_kernel --nocapture
run paired env STRICT_WORK_CORE_TEST="$scratch/tun.test" "$lab" python3 "$root/tool/rain_lab/strict_work/capabilities.py" "$helper" --ignored work_runtime_kernel_pair --nocapture
if [[ "$managed" == --managed ]]; then
    run build-pause cc -shared -fPIC -O2 -Wall -Wextra -Werror -o "$scratch/persist-pause.so" "$root/tool/rain_lab/strict_work/persist_pause.c"
    run managed sudo -n env "PATH=$PATH" STRICT_WORK_MANAGED=1 "STRICT_WORK_PAUSE_LIBRARY=$scratch/persist-pause.so" \
        "$lab" python3 "$root/tool/rain_lab/strict_work/managed.py" "$output/RainClashCore" "$output/RainClashHelper"
fi
sha256sum "$output/RainClashCore" "$output/RainClashHelper" "$scratch/workpolicy.test" "$scratch/tun.test" "$helper" >"$output/artifacts.txt"
run source-end python3 tool/rain_lab/strict_work/fingerprint.py "$output/sources.json" --verify
python3 - "$output" "$managed" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
result = {'platform': 'linux', 'componentChecks': 'passed', 'p1aAccepted': False,
          'managedRecovery': 'passed' if sys.argv[2] == '--managed' else 'not-run',
          'remaining': ['Windows native WFP/NRPT acceptance'] if sys.argv[2] == '--managed' else
                       ['Linux managed recovery acceptance (--managed)', 'Windows native WFP/NRPT acceptance']}
(path / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
PY
echo "Component checks passed. Evidence: $output. Full P1a acceptance remains pending."
