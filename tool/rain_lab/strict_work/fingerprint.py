"""Record and verify the exact sources used by a strict work evidence run."""

import hashlib
import json
import platform
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[3]


def command(directory, *arguments):
    return subprocess.check_output(arguments, cwd=directory)


def sources(directory, paths):
    names = command(directory, 'git', 'ls-files', '-z', '--cached', '--others',
                    '--exclude-standard', '--', *paths).decode().split('\0')
    result = {}
    for name in sorted(set(names) - {''}):
        path = directory / name
        digest = hashlib.sha256()
        if path.is_symlink():
            digest.update(str(path.readlink()).encode())
        elif path.is_file():
            with path.open('rb') as source:
                for block in iter(lambda: source.read(1024 * 1024), b''):
                    digest.update(block)
        else:
            continue
        result[name] = digest.hexdigest()
    return result


snapshot = {
    'revision': command(root, 'git', 'rev-parse', 'HEAD').decode().strip(),
    'patchRevision': command(root / 'rain-core', 'git', 'rev-parse', 'HEAD').decode().strip(),
    'platform': platform.platform(),
    'go': command(root, 'go', 'version').decode().strip(),
    'rust': command(root, 'rustc', '--version').decode().strip(),
    'sources': sources(root, ['core', 'services/helper', 'tool/mihomo.dart',
                              'tool/rain_lab/strict_work', '.agents/strict-work.md']),
    'patches': sources(root / 'rain-core', ['.']),
    'engine': sources(root / 'core/mihomo', ['.']),
}
snapshot['sources']['core/version_generated.go'] = hashlib.sha256(
    (root / 'core/version_generated.go').read_bytes()).hexdigest()
destination = Path(sys.argv[1])
if '--verify' in sys.argv[2:]:
    if json.loads(destination.read_text()) != snapshot:
        raise SystemExit('Sources or toolchains changed during the evidence run; repeat the checks')
else:
    destination.write_text(json.dumps(snapshot, indent=2, sort_keys=True) + '\n')
