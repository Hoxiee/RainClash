#!/usr/bin/env python3
"""Reproducible engine resource/race gate over a prepared mihomo checkout.

The gate only reads the checked-out engine sources, then runs the race packages
sequentially against the target's working tree. It never reads user configs,
state, or secrets, and reports only to --output; Go itself uses its own
toolchain caches. Run from the repository root:

    python3 tool/rain_lab/engine_checks.py --target /tmp/engine --output /tmp/gate

--output must not exist. The target must be an existing prepared checkout with
Go modules, the four transport packages, the inbound listener tests and the
nested third_party/smux module. Each subprocess runs with GOFLAGS=-mod=readonly
and writes its own log; engine_checks.json records incomplete/failed/passed,
exact argv, return code, duration and a source fingerprint.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time

TRANSPORT_DIRS = ('xhttp', 'xdrive', 'muxcool', 'tlsmirror')
NESTED_SMUX = Path('third_party/smux')
STATUS_FILE = 'engine_checks.json'
GRACE_SECONDS = 30
PREFLIGHT_TIMEOUT_SECONDS = 300
GOFLAGS = '-mod=readonly'
FINGERPRINT_DIRS = (
    *(f'transport/{name}' for name in TRANSPORT_DIRS),
    NESTED_SMUX.as_posix(),
    'listener/inbound',
    'common/net',
)
FINGERPRINT_FILES = (
    'go.mod',
    'go.sum',
    f'{NESTED_SMUX.as_posix()}/go.mod',
    f'{NESTED_SMUX.as_posix()}/go.sum',
)


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--target', required=True, type=Path,
                        help='prepared engine checkout to test')
    parser.add_argument('--output', required=True, type=Path,
                        help='new directory for logs and engine_checks.json')
    parser.add_argument('--soak-seconds', type=int, default=0,
                        help='mux.cool soak duration; 0 disables, otherwise >= 5')
    parser.add_argument('--workers', type=int, default=128,
                        help='mux.cool soak workers (default 128, minimum 100)')
    return parser.parse_args(argv)


def prepared_target(value):
    target = Path(value).expanduser().resolve()
    if not target.is_dir():
        raise SystemExit(f'target is not a prepared engine directory: {target}')
    required = [target / 'go.mod', target / 'listener/inbound', target / NESTED_SMUX / 'go.mod']
    required.extend(target / 'transport' / name for name in TRANSPORT_DIRS)
    missing = [path.relative_to(target).as_posix() for path in required if not path.exists()]
    if missing:
        raise SystemExit(f'target is not a prepared engine directory: missing {", ".join(missing)}')
    return target


def new_output(value):
    candidate = Path(value).expanduser()
    if candidate.is_symlink() or candidate.exists():
        raise SystemExit(f'output already exists; refusing to overwrite: {candidate}')
    output = candidate.resolve()
    if output.exists() or output.is_symlink():
        raise SystemExit(f'output already exists; refusing to overwrite: {output}')
    return output


def validate_options(soak_seconds, workers):
    if soak_seconds < 0 or 0 < soak_seconds < 5:
        raise SystemExit('--soak-seconds must be 0 or at least 5')
    if workers < 100:
        raise SystemExit('--workers must be at least 100')


def fingerprint_path(name):
    if name in FINGERPRINT_FILES:
        return True
    if not name.endswith('.go'):
        return False
    return any(name.startswith(f'{directory}/') for directory in FINGERPRINT_DIRS)


def source_fingerprint(target):
    try:
        head = subprocess.run(['git', '-C', str(target), 'rev-parse', 'HEAD'],
                              capture_output=True, check=True, text=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(f'cannot fingerprint target {target}: {error}') from error
    names = set()
    for name in FINGERPRINT_FILES:
        if (target / name).is_file():
            names.add(name)
    for directory in FINGERPRINT_DIRS:
        base = target / directory
        if not base.is_dir():
            continue
        for path in base.rglob('*.go'):
            if path.is_file():
                names.add(path.relative_to(target).as_posix())
    names = sorted(name for name in names if fingerprint_path(name))
    if not names:
        raise SystemExit(f'cannot fingerprint target {target}: no engine sources')
    digest = hashlib.sha256()
    for name in names:
        content = hashlib.sha256((target / name).read_bytes()).hexdigest()
        digest.update(name.encode('utf-8') + b'\0' + content.encode('ascii') + b'\n')
    return {'git_head': head, 'sha256': digest.hexdigest(), 'file_count': len(names)}


def build_checks(target, soak_seconds, workers):
    checks = [
        {
            'name': 'transport-race',
            'argv': ['go', 'test', '-race', '-tags', 'with_gvisor', '-count=3', '-timeout', '600s',
                     *(f'./transport/{directory}/' for directory in TRANSPORT_DIRS)],
            'cwd': str(target),
            'timeout_seconds': 600 + GRACE_SECONDS,
        },
        {
            'name': 'smux-race',
            'argv': ['go', 'test', '-race', '-count=100', '-timeout', '60s', './...'],
            'cwd': str(target / NESTED_SMUX),
            'timeout_seconds': 60 + GRACE_SECONDS,
        },
        {
            'name': 'inbound-xhttp-race',
            'argv': ['go', 'test', '-race', '-tags', 'with_gvisor', '-run', '^TestInboundVless_XHTTP$',
                     '-count=3', '-timeout', '600s', './listener/inbound/'],
            'cwd': str(target),
            'timeout_seconds': 600 + GRACE_SECONDS,
            'expected_tests': ('TestInboundVless_XHTTP',),
        },
    ]
    if soak_seconds:
        limit = soak_seconds + 120
        checks.append({
            'name': 'muxcool-soak',
            'argv': ['go', 'test', '-race', '-tags', 'with_gvisor',
                     '-run', '^TestSoakMixedSessionsUnderFaults$', '-count=1',
                     '-timeout', f'{limit}s', './transport/muxcool/'],
            'cwd': str(target),
            'timeout_seconds': limit + GRACE_SECONDS,
            'env': {'MIHOMO_SOAK_SECONDS': str(soak_seconds), 'MIHOMO_SOAK_WORKERS': str(workers)},
            'expected_tests': ('TestSoakMixedSessionsUnderFaults',),
        })
    for check in checks:
        check.setdefault('env', {})
        check.update({'status': 'pending', 'returncode': None, 'duration_seconds': None,
                      'log': None, 'preflight_log': None})
    return checks


def preflight_argv(check):
    argv = check['argv']
    command = ['go', 'test']
    if '-tags' in argv:
        index = argv.index('-tags')
        command.extend(argv[index:index + 2])
    command.extend(['-list', argv[argv.index('-run') + 1]])
    command.extend(argument for argument in argv if argument.startswith('./'))
    return command


def preflight_problem(check, env):
    expected = check.get('expected_tests')
    if not expected:
        return None, None
    try:
        process = run_subprocess(preflight_argv(check), cwd=check['cwd'], env=env,
                                 capture_output=True, text=True, check=False,
                                 timeout=PREFLIGHT_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired as error:
        output = error.output or ''
        if isinstance(output, bytes):
            output = output.decode('utf-8', 'replace')
        return f'preflight timeout after {PREFLIGHT_TIMEOUT_SECONDS}s', output
    output = (process.stdout or '') + (process.stderr or '')
    if process.returncode != 0:
        return f'preflight failed with code {process.returncode}', output
    listed = set((process.stdout or '').splitlines())
    missing = [name for name in expected if name not in listed]
    if missing:
        return 'preflight did not list expected tests: ' + ', '.join(missing), output
    return None, output


def write_status(output, payload):
    temporary = output / f'{STATUS_FILE}.tmp'
    temporary.write_text(json.dumps(payload, indent=1, sort_keys=True) + '\n')
    os.replace(temporary, output / STATUS_FILE)


def run_subprocess(argv, **kwargs):
    return subprocess.run(argv, **kwargs)


def execute_checks(checks, output, payload):
    logs = output / 'logs'
    logs.mkdir()
    for check in checks:
        log = logs / f"{check['name']}.log"
        check['log'] = log.relative_to(output).as_posix()
        check['status'] = 'running'
        env = dict(os.environ)
        # Optional load must be selected by this invocation, not inherited.
        env.pop('MIHOMO_SOAK_SECONDS', None)
        env.pop('MIHOMO_SOAK_WORKERS', None)
        env.update(check['env'])
        env['GOFLAGS'] = GOFLAGS
        env['GOWORK'] = 'off'
        problem, preflight_output = preflight_problem(check, env)
        if preflight_output is not None:
            preflight_log = logs / f"{check['name']}.list.log"
            check['preflight_log'] = preflight_log.relative_to(output).as_posix()
            preflight_log.write_text(preflight_output)
        if problem:
            check['status'] = 'failed'
            check['error'] = problem
            payload['status'] = 'failed'
            payload['completed_utc'] = datetime.now(timezone.utc).isoformat()
            payload['error'] = f"{check['name']} failed: {problem}"
            write_status(output, payload)
            return 1
        started = time.monotonic()
        try:
            with log.open('w') as handle:
                process = run_subprocess(check['argv'], cwd=check['cwd'], env=env, stdout=handle,
                                         stderr=subprocess.STDOUT, timeout=check['timeout_seconds'],
                                         check=False)
        except subprocess.TimeoutExpired:
            check['duration_seconds'] = round(time.monotonic() - started, 3)
            check['status'] = 'timeout'
            check['error'] = f'timeout after {check["timeout_seconds"]}s'
        else:
            check['duration_seconds'] = round(time.monotonic() - started, 3)
            check['returncode'] = process.returncode
            check['status'] = 'passed' if process.returncode == 0 else 'failed'
        if check['status'] != 'passed':
            payload['status'] = 'failed'
            payload['completed_utc'] = datetime.now(timezone.utc).isoformat()
            payload['error'] = f"{check['name']} {check['status']}"
            write_status(output, payload)
            return 1
        write_status(output, payload)
    # Final success is published only after the source fingerprint is rechecked.
    return 0


def after_fingerprint(target, payload):
    try:
        return source_fingerprint(target)
    except SystemExit as error:
        payload['fingerprint_error'] = str(error)
        return None


def run(target, output, soak_seconds=0, workers=128):
    target = prepared_target(target)
    output = new_output(output)
    validate_options(soak_seconds, workers)
    fingerprint = source_fingerprint(target)
    output.mkdir(parents=True)
    payload = {
        'format': 1,
        'status': 'incomplete',
        'target': str(target),
        'started_utc': datetime.now(timezone.utc).isoformat(),
        'completed_utc': None,
        'soak_seconds': soak_seconds,
        'workers': workers,
        'fingerprint': fingerprint,
        'checks': build_checks(target, soak_seconds, workers),
    }
    write_status(output, payload)
    try:
        code = execute_checks(payload['checks'], output, payload)
    except BaseException as error:
        for check in payload['checks']:
            if check['status'] == 'running':
                check['status'] = 'failed'
                check['error'] = f'{type(error).__name__}: {error}'
        payload['status'] = 'failed'
        payload['completed_utc'] = datetime.now(timezone.utc).isoformat()
        payload['error'] = f'{type(error).__name__}: {error}'
        payload['fingerprint_after'] = after_fingerprint(target, payload)
        write_status(output, payload)
        raise
    payload['fingerprint_after'] = after_fingerprint(target, payload)
    if code == 0:
        if payload['fingerprint_after'] is None:
            payload['status'] = 'failed'
            payload['error'] = payload.get('fingerprint_error', 'cannot fingerprint target after checks')
            code = 1
        elif payload['fingerprint_after'] != fingerprint:
            payload['status'] = 'failed'
            payload['error'] = 'engine sources changed during checks'
            code = 1
        else:
            payload['status'] = 'passed'
    payload['completed_utc'] = datetime.now(timezone.utc).isoformat()
    write_status(output, payload)
    for check in payload['checks']:
        duration = '' if check['duration_seconds'] is None else f" ({check['duration_seconds']}s)"
        print(f"{check['name']}: {check['status']}{duration}", flush=True)
    print(f"{payload['status']}: {len(payload['checks'])} checks; {output / STATUS_FILE}", flush=True)
    return code


def main(argv=None):
    args = parse_args(argv)
    return run(args.target, args.output, args.soak_seconds, args.workers)


if __name__ == '__main__':
    sys.exit(main())
