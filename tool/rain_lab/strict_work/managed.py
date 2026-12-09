"""Production Helper/Core RPC acceptance, only inside linux.sh's private root lab."""

import ctypes
import errno
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import sqlite3
import struct
import subprocess
import sys
import time
import threading
import uuid

from probes import dns_query

UID = 1000
SLOT = (2 << 20) + 96
ROOT = Path('/var/lib/rainclash-helper') / str(UID)
libc = ctypes.CDLL(None, use_errno=True)


def checked(result):
    if result:
        raise OSError(ctypes.get_errno(), 'isolated credential setup failed')


class Header(ctypes.Structure):
    _fields_ = [('version', ctypes.c_uint), ('pid', ctypes.c_int)]


class Caps(ctypes.Structure):
    _fields_ = [('effective', ctypes.c_uint), ('permitted', ctypes.c_uint),
                ('inheritable', ctypes.c_uint)]


def owner():
    os.setgroups([])
    os.setgid(UID)
    os.setuid(UID)


def helper_credentials():
    Path(os.environ['STRICT_WORK_CGROUP'], 'cgroup.procs').write_text(str(os.getpid()))
    descriptor = os.open(ROOT / 'recovery-state', os.O_RDWR)
    os.dup2(descriptor, 3, inheritable=True)
    os.set_inheritable(3, True)
    if descriptor != 3:
        os.close(descriptor)
    os.environ.update(LISTEN_PID=str(os.getpid()), LISTEN_FDS='1', LISTEN_FDNAMES='work-state')
    checked(libc.prctl(8, 1, 0, 0, 0))
    for capability in range(int(Path('/proc/sys/kernel/cap_last_cap').read_text()) + 1):
        if capability not in (12, 13):
            checked(libc.prctl(24, capability, 0, 0, 0))
    owner()
    header = Header(0x20080522, 0)
    caps = (Caps * 2)()
    caps[0] = Caps(0x3000, 0x3000, 0x3000)
    checked(libc.capset(ctypes.byref(header), ctypes.byref(caps)))
    checked(libc.prctl(38, 1, 0, 0, 0))
    for capability in (12, 13):
        checked(libc.prctl(47, 2, capability, 0, 0))


def record_header(sequence, data):
    header = b'RCWORK01' + struct.pack('<QQQ', sequence, 2, len(data)) + hashlib.sha256(data).digest()
    return header + hashlib.sha256(header).digest()


def root_state():
    with (ROOT / 'recovery-state').open('rb') as stream:
        records = []
        for index in range(2):
            stream.seek(index * SLOT)
            header = stream.read(96)
            assert header[:8] == b'RCWORK01' and hashlib.sha256(header[:64]).digest() == header[64:]
            sequence, phase, length = struct.unpack('<QQQ', header[8:32])
            if phase == 2:
                body = stream.read(length)
                assert hashlib.sha256(body).digest() == header[32:64]
                records.append((sequence, json.loads(body)))
        return max(records, key=lambda record: record[0])[1]


def helper_http(method, path, data=None):
    connection = socket.socket(socket.AF_UNIX)
    connection.settimeout(30)
    connection.connect(f'/run/rainclash-helper-{UID}/helper.sock')
    body = json.dumps(data).encode() if data is not None else b''
    connection.sendall(f'{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {len(body)}\r\n\r\n'.encode() + body)
    response = b''
    while chunk := connection.recv(65536):
        response += chunk
    connection.close()
    header, body = response.split(b'\r\n\r\n', 1)
    status = int(header.split()[1])
    if b'transfer-encoding: chunked' in header.lower():
        decoded = b''
        while True:
            size, body = body.split(b'\r\n', 1)
            count = int(size, 16)
            if count == 0:
                break
            decoded += body[:count]
            body = body[count+2:]
        body = decoded
    return status, json.loads(body) if b'application/json' in header.lower() else body.decode(errors='replace')


def bind_core_socket():
    listener = socket.socket(socket.AF_UNIX)
    for _ in range(10):
        # PID namespaces reuse numbers while the socket pathname is in host /tmp.
        address = f'/tmp/RainClashSocket_{uuid.uuid4().int & 0xFFFF_FFFF}.sock'
        try:
            listener.bind(address)
            return listener, address
        except OSError as error:
            if error.errno != errno.EADDRINUSE:
                listener.close()
                raise
    listener.close()
    raise OSError(errno.EADDRINUSE, 'no unique lab Core socket')


class Driver:
    def __init__(self, state):
        self.state = state
        self.listener, self.address = bind_core_socket()
        os.chmod(self.address, 0o600)
        os.chown(self.address, UID, UID)
        self.listener.listen()
        self.listener.settimeout(30)
        self.connection = None
        self.sequence = 0
        self.session = uuid.uuid4().hex

    def start(self):
        status, result = helper_http('POST', '/start', {'address': self.address, 'sessionId': self.session})
        assert status == 200, (status, result)
        self.pid = result['pid']
        (self.state / 'core.pid').write_text(str(self.pid))
        self.connection, _ = self.listener.accept()
        self.connection.settimeout(100)

    def exact(self, count):
        result = b''
        while len(result) < count:
            chunk = self.connection.recv(count-len(result))
            if not chunk:
                raise EOFError('Core disconnected')
            result += chunk
        return result

    def call(self, method, arguments=None):
        self.sequence += 1
        identifier = str(self.sequence)
        message = json.dumps({'id': identifier, 'method': method, 'arguments': arguments}).encode()
        self.connection.sendall(struct.pack('<I', len(message)) + message)
        while True:
            response = json.loads(self.exact(struct.unpack('<I', self.exact(4))[0]))
            if not isinstance(response, dict) or response.get('id') != identifier:
                continue
            assert not response.get('error'), (method, response.get('error'))
            return response['result']

    def initialize(self):
        home = self.state / 'home'
        home.mkdir(exist_ok=True)
        profile = '''mode: rule
log-level: debug
geo-auto-update: false
find-process-mode: off
mixed-port: 17890
tun:
  enable: true
  device: rc-work-test
  stack: system
  auto-route: false
  dns-mode: disabled
  dns-hijack: [any:53]
dns:
  enable: true
  listen: 127.0.0.1:1053
  enhanced-mode: normal
  fake-ip-range: 198.19.0.1/16
  nameserver: [192.0.2.14:53]
  default-nameserver: [192.0.2.14:53]
  use-system-hosts: false
proxies:
  - {name: personal, type: http, server: 192.0.2.14, port: 3128}
rules: ['MATCH,personal']
'''
        (home / 'config.yaml').write_text(profile)
        assert self.call('initClash', {'home-dir': str(home)}) is True
        self.call('setupConfig', {'site-locks': []})
        assert self.call('startListener') is True
        (self.state / 'route-request').touch()
        deadline = time.monotonic()+5
        while (self.state / 'route-request').exists():
            assert time.monotonic() < deadline, 'isolated TUN route was not installed'
            time.sleep(.005)

    def traffic(self, expected):
        tokens = []
        protocols = ('tcp', 'dns') if expected == 'personal' else ('tcp', 'udp', 'dns')
        for protocol in protocols:
            token = uuid.uuid4().hex
            tokens.append(token)
            received = None
            try:
                if protocol == 'tcp':
                    with socket.create_connection(('127.0.0.1', 17890), timeout=.3) as stream:
                        stream.sendall(b'CONNECT 198.18.0.1:18080 HTTP/1.1\r\nHost: 198.18.0.1:18080\r\n\r\n')
                        response = b''
                        while not response.endswith(b'\r\n\r\n'):
                            chunk = stream.recv(1)
                            if not chunk:
                                break
                            response += chunk
                        if response.startswith(b'HTTP/1.1 200'):
                            stream.sendall(token.encode()+b'\n')
                            received = stream.recv(64) or None
                else:
                    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as stream:
                        stream.settimeout(.3)
                        stream.connect((('192.0.2.14', 53) if expected else ('127.0.0.1', 1053)) if protocol == 'dns' else ('198.18.0.1', 18080))
                        payload = dns_query(token.encode()) if protocol == 'dns' else token.encode()
                        for attempt in range(3 if expected and protocol == 'udp' else 1):
                            stream.send(payload)
                            try:
                                received = stream.recv(512)
                                break
                            except TimeoutError:
                                if attempt == 2 or not expected or protocol != 'udp':
                                    raise
                        if protocol == 'dns' and received[3] & 15:
                            received = None
            except OSError:
                pass
            if expected is None:
                assert received is None, (protocol, 'closed work traffic received a payload')
                self.denied.add(token)
                with (self.state / 'forbidden-tokens').open('a') as log:
                    log.write(token+'\n')
            elif received is None:
                raise AssertionError((protocol, 'open work traffic did not complete'))
        time.sleep(.02)
        observed = self.receipts()
        for token in tokens:
            assert observed.get(token, set()) == ({expected} if expected else set()), (token, expected, observed.get(token))
        assert not self.denied.intersection(observed), 'a denied operation reached a witness later'
        forbidden = self.state / 'forbidden-tokens'
        if forbidden.exists():
            assert not set(forbidden.read_text().split()).intersection(observed), 'a closed-phase payload reached a witness later'

    def receipts(self):
        result = {}
        for peer in ('A', 'B', 'personal'):
            for line in (self.state / f'{peer}.jsonl').read_text().splitlines():
                entry = json.loads(line)
                result.setdefault(entry['id'], set()).add(peer)
        return result

    def transition(self, peer, previous=None, resume=False, pause=None):
        request = {'network': None, 'device': None, 'secrets': {'privateKey': '', 'presharedKey': ''},
                   'intent': previous, 'resume': resume}
        if peer:
            client = (self.state / f'{peer}.client').read_text().strip()
            public = subprocess.check_output(['wg', 'pubkey'], input=client.encode()).decode().strip()
            endpoint = '192.0.2.6:51820' if peer == 'A' else '192.0.2.10:51820'
            request.update(network={'id': peer, 'name': peer, 'revision': 1, 'createdAtMillis': 1,
                                    'config': {'endpoint': endpoint, 'resolver': '198.18.0.1',
                                               'peerPublicKey': (self.state / f'{peer}.pub').read_text().strip(),
                                               'localAddresses': ['198.18.0.2/32'], 'allowedIPs': ['198.18.0.1/32'],
                                               'coverage': {'addresses': ['198.18.0.1/32'], 'suffixes': ['work.test']},
                                               'mtu': 1380, 'persistentKeepalive': 1, 'probeUrl': '', 'probeStatus': 204}},
                           device={'id': f'device-{peer}', 'networkId': peer, 'publicKey': public,
                                   'secretRef': f'work.lab-reference-device-{peer}', 'createdAtMillis': 1},
                           secrets={'privateKey': client, 'presharedKey': ''})
        prepared = self.call('workPolicyPrepare', request)
        intent = {**prepared, 'requestedAtMillis': int(time.time()*1000), 'networkId': peer,
                  'deviceId': f'device-{peer}' if peer else None, 'networkRevision': 1 if peer else None}
        if previous and previous['transition'] == intent['transition']:
            intent['requestedAtMillis'] = previous['requestedAtMillis']
        with sqlite3.connect(self.state / 'intent.sqlite') as database:
            database.execute('CREATE TABLE IF NOT EXISTS intent (id INTEGER PRIMARY KEY, snapshot TEXT)')
            database.execute('INSERT OR REPLACE INTO intent VALUES (1, ?)', [json.dumps(intent)])
        request['intent'] = intent
        if pause:
            (self.state / 'crash-complete').unlink(missing_ok=True)
            (self.state / 'pause-control').write_text(f"{intent['transition']['generation']} {pause}\n")
        report = self.call('workPolicySubmit', request)
        if report.get('failure'):
            print(json.dumps({'failedReport': report, 'helperLogs': helper_http('GET', '/logs')}), flush=True)
        assert not report.get('failure'), report
        assert report['host']['persisted'] and report['host']['address'] and report['host']['dns'], report
        assert report['host']['journal']['phase'] == 'open', report
        assert report['core']['ready'] and not report['core']['blocked'], report
        return intent


def orchestrate(state, core, helper):
    assert os.getuid() == 0 and os.environ.get('STRICT_WORK_MANAGED') == '1'
    assert Path('/proc/self/ns/net').readlink() != Path('/proc/1/ns/net').readlink() or os.getpid() != 1
    ROOT.mkdir(parents=True)
    ROOT.parent.chmod(0o755)
    ROOT.chmod(0o755)
    data = b'{"journal":null,"writer":null}'
    with (ROOT / 'recovery-state').open('wb') as stream:
        stream.truncate(2*SLOT)
        for index in range(2):
            stream.seek(index*SLOT)
            stream.write(record_header(index+1, data) + data)
        stream.flush()
        os.fsync(stream.fileno())
    (ROOT / 'recovery-state').chmod(0o644)
    hashes = [hashlib.sha256(path.read_bytes()).hexdigest() for path in (core, helper)]
    bundle = ROOT / 'bundles' / '-'.join(hashes)
    bundle.mkdir(parents=True)
    bundle.parent.chmod(0o755)
    for source, name in zip((core, helper), ('RainClashCore', 'RainClashHelperService')):
        shutil.copyfile(source, bundle / name)
        (bundle / name).chmod(0o555)
    manifest = {'coreSha256': hashes[0], 'helperSha256': hashes[1], 'helperProtocolVersion': '11'}
    (bundle / 'manifest.json').write_text(json.dumps(manifest))
    (bundle / 'manifest.json').chmod(0o444)
    bundle.chmod(0o555)
    (ROOT / 'active.json').write_text(json.dumps({'uid': UID, 'gid': UID, 'bundle': manifest, 'workState': True}))
    (ROOT / 'active.json').chmod(0o644)
    runtime = Path(f'/run/rainclash-helper-{UID}')
    legacy = Path(f'/var/lib/rainclash-helper-{UID}')
    for directory in (runtime, legacy):
        directory.mkdir(mode=0o700)
        os.chown(directory, UID, UID)
    notify = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    notify.bind('/run/managed-notify')
    os.chown('/run/managed-notify', UID, UID)
    notify.settimeout(15)
    state.chmod(0o755)
    for path in state.iterdir():
        os.chown(path, UID, UID)
    os.chown(state, UID, UID)
    environment = dict(os.environ, RAINCLASH_HELPER_OWNER_UID=str(UID), RAINCLASH_HELPER_OWNER_GID=str(UID),
                       STATE_DIRECTORY=str(legacy), RUNTIME_DIRECTORY=str(runtime), NOTIFY_SOCKET='/run/managed-notify')
    if os.environ.get('STRICT_WORK_PAUSE_LIBRARY'):
        library = ROOT / 'persist-pause.so'
        shutil.copyfile(os.environ['STRICT_WORK_PAUSE_LIBRARY'], library)
        library.chmod(0o444)
        environment['LD_PRELOAD'] = str(library)
    log = (state / 'managed-helper.log').open('wb')
    process = subprocess.Popen([sys.executable, __file__, '--helper', str(bundle / 'RainClashHelperService')], env=environment,
                               stdout=log, stderr=subprocess.STDOUT)
    deadline = time.monotonic()+15
    while not (runtime / 'helper.sock').exists():
        if process.poll() is not None or time.monotonic() > deadline:
            raise AssertionError((state / 'managed-helper.log').read_text())
        time.sleep(.02)
    assert notify.recv(1024) == b'READY=1'
    finished = threading.Event()
    failures = []
    def interrupt_commits():
        try:
            event = state / 'pause-event'
            while not finished.wait(.002):
                route = state / 'route-request'
                if route.exists():
                    pid = int((state / 'core.pid').read_text())
                    for descriptor in Path(f'/proc/{pid}/fd').iterdir():
                        try:
                            assert descriptor.readlink() != ROOT / 'recovery-state', 'Core inherited protected writer descriptor'
                        except FileNotFoundError:
                            pass
                    subprocess.run(['ip', 'route', 'replace', '198.18.0.1/32', 'dev', 'rc-work-test'], check=True)
                    route.unlink()
                if not event.exists():
                    continue
                phase = event.read_text().strip()
                deadline = time.monotonic()+5
                while '\nState:\tT ' not in Path(f'/proc/{process.pid}/status').read_text():
                    if time.monotonic() > deadline:
                        raise TimeoutError('Helper did not stop at committed phase')
                    time.sleep(.001)
                pid = int((state / 'core.pid').read_text())
                assert Path(f'/proc/{pid}/exe').readlink() == bundle / 'RainClashCore'
                if phase.split()[1] in ('armed', 'committing', 'final'):
                    probe = subprocess.run([sys.executable, __file__, '--closed', str(state)], user=UID, group=UID, extra_groups=[], capture_output=True, text=True, timeout=10)
                    assert probe.returncode == 0, probe.stdout + probe.stderr
                os.kill(pid, signal.SIGKILL)
                (state / 'pause-control').unlink()
                event.unlink()
                os.kill(process.pid, signal.SIGCONT)
                offline = subprocess.run([sys.executable, __file__, '--offline', str(state)], user=UID, group=UID, extra_groups=[], capture_output=True, text=True, timeout=10)
                assert offline.returncode == 0, offline.stdout + offline.stderr
                (state / 'crash-complete').touch()
                print(json.dumps({'killedAfterCommit': phase}), flush=True)
        except Exception as failure:
            failures.append(str(failure))
            os.kill(process.pid, signal.SIGCONT)
    watcher = threading.Thread(target=interrupt_commits, daemon=True)
    watcher.start()
    # The driver deliberately has none of the Helper's capabilities.
    driver = subprocess.Popen([sys.executable, __file__, '--driver', str(state), str(process.pid), str(bundle / 'RainClashCore')], user=UID, group=UID, extra_groups=[],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    output, _ = driver.communicate(timeout=150)
    print(output, end='', flush=True)
    if driver.returncode or failures:
        finished.set()
        print((state / 'managed-helper.log').read_text(), flush=True)
        raise SystemExit(driver.returncode or str(failures))
    process.wait(timeout=15)
    recovery = ROOT / 'recovery-state'
    original = recovery.read_bytes()
    try:
        damaged = bytearray(original)
        damaged[0] ^= 1
        recovery.write_bytes(damaged)
        rejected = subprocess.run([sys.executable, __file__, '--direct-fault', str(bundle / 'RainClashCore')], user=UID, group=UID, extra_groups=[], capture_output=True, timeout=10)
        assert rejected.returncode == 0, rejected.stderr
    finally:
        recovery.write_bytes(original)
    saved = recovery.with_suffix('.saved')
    recovery.rename(saved)
    try:
        rejected = subprocess.run([sys.executable, __file__, '--direct-fault', str(bundle / 'RainClashCore')], user=UID, group=UID, extra_groups=[], capture_output=True, timeout=10)
        assert rejected.returncode == 0, rejected.stderr
    finally:
        saved.rename(recovery)
    process = subprocess.Popen([sys.executable, __file__, '--helper', str(bundle / 'RainClashHelperService')], env=environment,
                               stdout=log, stderr=subprocess.STDOUT)
    while notify.recv(1024) != b'READY=1':
        pass
    assert root_state()['writer']['pid'] == process.pid
    offline = subprocess.run([sys.executable, __file__, '--offline', str(state)], user=UID, group=UID, extra_groups=[], capture_output=True, text=True, timeout=10)
    assert offline.returncode == 0, offline.stdout + offline.stderr
    recovered = subprocess.run([sys.executable, __file__, '--resume-driver', str(state)], user=UID, group=UID, extra_groups=[], capture_output=True, text=True, timeout=60)
    print(recovered.stdout, end='', flush=True)
    if recovered.returncode:
        print(recovered.stderr, (state / 'managed-helper.log').read_text(), flush=True)
        raise SystemExit(recovered.returncode)
    finished.set()
    watcher.join(timeout=10)
    assert not failures, failures
    process.terminate()
    process.wait(timeout=15)
    ordinary = subprocess.run([sys.executable, __file__, '--direct-off', str(bundle / 'RainClashCore')], user=UID, group=UID, extra_groups=[], capture_output=True, timeout=10)
    assert ordinary.returncode == 0, ordinary.stderr
    print(json.dumps({'damagedStorageRejected': True, 'missingMandatoryStorageRejected': True, 'offStartupWithoutHelper': True}), flush=True)


def drive(state, helper_pid, core):
    assert os.getuid() == UID
    for operation in (lambda: os.unlink(ROOT / 'recovery-state'),
                      lambda: os.open(ROOT / 'recovery-state', os.O_WRONLY),
                      lambda: os.open(f'/proc/{helper_pid}/fd/3', os.O_RDWR)):
        try:
            operation()
            raise AssertionError('desktop caller acquired protected writer')
        except PermissionError:
            pass
    assert root_state()['writer']['pid'] == helper_pid
    driver = Driver(state)
    driver.denied = set()
    try:
        driver.start()
        driver.initialize()
        print(json.dumps({'initial': driver.call('workPolicyStatus'), 'host': helper_http('GET', '/work-policy')}), flush=True)
        first = driver.transition('A')
        driver.traffic('A')
        status, _ = helper_http('POST', '/work-policy/check', first['transition'])
        assert status == 403, status
        print(json.dumps({'managed': 'A', 'generation': first['transition']['generation']}), flush=True)
        second = driver.transition('B', first)
        driver.traffic('B')
        print(json.dumps({'managed': 'B', 'generation': second['transition']['generation']}), flush=True)
        off = driver.transition(None, second)
        driver.traffic('personal')
        assert root_state()['journal']['generation'] == off['transition']['generation']
        print(json.dumps({'managed': 'off', 'generation': off['transition']['generation']}), flush=True)
        current = off
        if os.environ.get('STRICT_WORK_PAUSE_LIBRARY'):
            for edge in ('activate', 'switch', 'disable'):
                for phase in ('prepared', 'covering', 'covered', 'armed', 'committing', 'final', 'open'):
                    if edge != 'activate':
                        current = driver.transition('A', current)
                    target = None if edge == 'disable' else 'B' if edge == 'switch' else 'A'
                    try:
                        driver.transition(target, current, pause=phase)
                        raise AssertionError('the crash checkpoint was not reached')
                    except EOFError:
                        driver.connection.close()
                    deadline = time.monotonic()+10
                    while not (state / 'crash-complete').exists():
                        assert time.monotonic() < deadline, 'dead-Core DNS check did not complete'
                        time.sleep(.005)
                    with sqlite3.connect(state / 'intent.sqlite') as database:
                        intent = json.loads(database.execute('SELECT snapshot FROM intent WHERE id=1').fetchone()[0])
                    driver.session = uuid.uuid4().hex
                    driver.start()
                    recovered = driver.call('workPolicyStatus')
                    if target is None and phase == 'open':
                        assert recovered['core']['exit'] == 'disabled', recovered
                        driver.initialize()
                        current = intent
                    else:
                        assert recovered['core']['blocked'] and not recovered['core']['ready'], recovered
                        driver.initialize()
                        driver.traffic(None)
                        current = driver.transition(target, intent, resume=True)
                        driver.traffic(target or 'personal')
                    if target:
                        current = driver.transition(None, current)
                    print(json.dumps({'recovered': edge, 'phase': phase}), flush=True)
        current = driver.transition('A', current)
        driver.call('shutdown')
        driver.connection.close()
        deadline = time.monotonic()+10
        while Path(f'/proc/{driver.pid}').exists():
            assert time.monotonic() < deadline, 'Core did not exit after shutdown'
            time.sleep(.01)
        real = Path(f'/run/rainclash-helper-{UID}/helper.sock')
        saved = real.with_suffix('.saved')
        real.rename(saved)
        fake = socket.socket(socket.AF_UNIX)
        try:
            fake.bind(str(real))
            real.chmod(0o600)
            fake.listen()
            result = subprocess.run([str(core), driver.address], capture_output=True, timeout=5)
            assert result.returncode != 0 and b'work recovery' in result.stderr, 'same-UID fake Helper authorized recovery'
        finally:
            fake.close()
            real.unlink()
            saved.rename(real)
        os.kill(helper_pid, signal.SIGTERM)
        deadline = time.monotonic()+10
        while Path(f'/proc/{helper_pid}').exists() and '\nState:\tZ ' not in Path(f'/proc/{helper_pid}/status').read_text():
            assert time.monotonic() < deadline, 'Helper did not exit'
            time.sleep(.01)
        result = subprocess.run([str(core), driver.address], capture_output=True, timeout=5)
        assert result.returncode != 0 and b'work recovery' in result.stderr, 'missing Helper opened mandatory recovery'
        print(json.dumps({'fakeHelperRejected': True, 'missingHelperRejected': True}), flush=True)
    finally:
        if driver.connection:
            driver.connection.close()
        driver.listener.close()
        os.unlink(driver.address)


def resume_driver(state):
    driver = Driver(state)
    driver.denied = set()
    try:
        driver.start()
        report = driver.call('workPolicyStatus')
        assert report['core']['blocked'] and not report['core']['ready'], report
        driver.initialize()
        driver.traffic(None)
        with sqlite3.connect(state / 'intent.sqlite') as database:
            intent = json.loads(database.execute('SELECT snapshot FROM intent WHERE id=1').fetchone()[0])
        current = driver.transition('A', intent, resume=True)
        driver.traffic('A')
        driver.transition(None, current)
        driver.traffic('personal')
        driver.call('shutdown')
        print(json.dumps({'helperRestartRecovered': True}), flush=True)
    finally:
        if driver.connection:
            driver.connection.close()
        driver.listener.close()
        os.unlink(driver.address)


def offline_dns(state):
    journal = root_state()['journal']
    guarded = journal['a']['suffixes'] if journal['phase'] == 'prepared' else (
        journal['a']['suffixes'] + journal['b']['suffixes'] if journal['phase'] in ('covering', 'covered', 'armed') else journal['b']['suffixes'])
    denied = bool(guarded)
    for work in (True, False):
        token = uuid.uuid4().hex
        query = dns_query(token.encode())
        if not work:
            query = query.replace(b'\x04work', b'\x08personal')
        reply = None
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as connection:
            connection.settimeout(.4)
            connection.connect(('192.0.2.14', 53))
            connection.send(query)
            try:
                reply = connection.recv(512)
            except TimeoutError:
                pass
        observed = any(token in (state / f'{peer}.jsonl').read_text() for peer in ('A', 'B', 'personal'))
        if work and denied:
            assert not observed and (not reply or reply[3] & 15), 'work DNS escaped while Core was dead'
        else:
            assert observed and reply and not reply[3] & 15, 'personal DNS did not pass through healthy Helper'


def direct_launch(core, off):
    listener, address = bind_core_socket()
    os.chmod(address, 0o600)
    listener.listen()
    listener.settimeout(5)
    try:
        if off:
            process = subprocess.Popen([core, address], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            connection, _ = listener.accept()
            connection.close()
            _, errors = process.communicate(timeout=5)
            assert process.returncode == 0, errors
        else:
            result = subprocess.run([core, address], capture_output=True, timeout=5)
            assert result.returncode != 0 and b'work recovery' in result.stderr, result.stderr
    finally:
        listener.close()
        os.unlink(address)


if __name__ == '__main__':
    if sys.argv[1] == '--helper':
        helper_credentials()
        os.execv(sys.argv[2], [sys.argv[2]])
    elif sys.argv[1] == '--driver':
        drive(Path(sys.argv[2]), int(sys.argv[3]), Path(sys.argv[4]))
    elif sys.argv[1] == '--resume-driver':
        resume_driver(Path(sys.argv[2]))
    elif sys.argv[1] in ('--direct-fault', '--direct-off'):
        direct_launch(sys.argv[2], sys.argv[1] == '--direct-off')
    elif sys.argv[1] == '--offline':
        offline_dns(Path(sys.argv[2]))
    elif sys.argv[1] == '--closed':
        probe = Driver.__new__(Driver)
        probe.state, probe.denied = Path(sys.argv[2]), set()
        probe.traffic(None)
    else:
        orchestrate(Path(os.environ['STRICT_WORK_LAB']), Path(sys.argv[1]), Path(sys.argv[2]))
