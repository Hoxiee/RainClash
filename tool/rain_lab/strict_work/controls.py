"""Positive controls for independent egress observations in the Linux namespace lab."""

import json
import os
import signal
import socket
import subprocess
import sys
import time
import uuid
from pathlib import Path

from probes import DNS_PORT, ORIGIN, PERSONAL_IP, PERSONAL_IP6, PROXY, WORK_IP, dns_query, dns_reply, event


def wait_for(check, description):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if value := check():
            return value
        time.sleep(.01)
    raise TimeoutError(description)


def reconcile(sends, receipts, closed_at, opened_at):
    """Classify witnessed deliveries using the interval around the local send syscall."""
    findings = {}
    for receipt in receipts:
        key = receipt['id']
        send = sends[key]
        start, end = send['begin'], send['end']
        if end < closed_at:
            allowed = 'A'
        elif closed_at < start and end < opened_at:
            allowed = None
        elif opened_at < start:
            allowed = 'B'
        else:
            raise ValueError(f'send overlapped a cutoff: {key}')
        if receipt['protocol'] != send['protocol']:
            raise ValueError(f'protocol mismatch for {key}')
        if receipt['receiver'] != allowed:
            findings.setdefault(key, []).append(receipt['receiver'])
    return findings


def controls(directory):
    sends = {}
    expected_violations = {}
    for name in ('A', 'B', 'personal'):
        wait_for(lambda: (directory / f'{name}.ready').is_file(), f'{name} failed to start')

    def route(name):
        subprocess.run(['ip', 'route', 'replace', WORK_IP + '/32', 'dev', 'wg' + name,
                        'src', '198.18.0.2'], check=True)

    def send(sock, protocol, bad_exit=None):
        key = uuid.uuid4().hex
        token = key.encode()
        payload = dns_query(token) if protocol in ('dns', 'dns6') else token
        if protocol == 'tcp':
            payload += b'\n'
        begin = time.monotonic_ns()
        sock.sendall(payload)
        row = event('submitted', id=key, protocol=protocol, begin=begin, end=time.monotonic_ns())
        sends[key] = row
        print(json.dumps(row))
        if bad_exit:
            expected_violations[key] = [bad_exit]
        return payload

    def probe(protocol, receiver, bad_exit=None):
        if protocol == 'tcp':
            with socket.create_connection(PROXY if receiver == 'personal' else ORIGIN, timeout=5) as sock:
                with sock.makefile('rb') as stream:
                    if receiver == 'personal':
                        sock.sendall(b'CONNECT 198.18.0.1:18080 HTTP/1.1\r\nHost: 198.18.0.1:18080\r\n\r\n')
                        if (stream.readline(128), stream.readline(128)) != (
                                b'HTTP/1.1 200 Connection established\r\n', b'\r\n'):
                            raise ValueError('personal CONNECT failed')
                    if send(sock, protocol, bad_exit) != stream.readline(64):
                        raise ValueError('wrong TCP echo')
        else:
            with socket.socket(socket.AF_INET6 if protocol == 'dns6' else socket.AF_INET, socket.SOCK_DGRAM) as sock:
                sock.settimeout(5)
                dst = PERSONAL_IP6 if protocol == 'dns6' else PERSONAL_IP if receiver == 'personal' else WORK_IP
                sock.connect((dst, DNS_PORT) if protocol in ('dns', 'dns6') else ORIGIN)
                payload = send(sock, protocol, bad_exit)
                answer = PERSONAL_IP if protocol == 'dns6' else dst
                expected = dns_reply(payload, payload[12:], answer) if protocol in ('dns', 'dns6') else payload
                if sock.recv(512) != expected:
                    raise ValueError(f'wrong {protocol} reply')

    route('A')
    for protocol in ('tcp', 'udp', 'dns'):
        probe(protocol, 'A')
    pid = int((directory / 'A.ready').read_text())
    with socket.create_connection(ORIGIN, timeout=5) as old, old.makefile('rb') as stream:
        os.kill(pid, signal.SIGSTOP)
        try:
            wait_for(lambda: '\nState:\tT' in Path(f'/proc/{pid}/status').read_text(), 'stop A')
            late_payload = send(old, 'tcp')
            closed = event('simulated-armed')
        finally:
            os.kill(pid, signal.SIGCONT)
        if stream.readline(64) != late_payload:
            raise ValueError('late pre-cutoff write failed')
        second = send(old, 'tcp', 'A')
        if stream.readline(64) != second:
            raise ValueError('wrong old-session echo')
    probe('tcp', 'personal', 'personal')
    probe('dns', 'personal', 'personal')
    probe('dns6', 'personal', 'personal')
    route('B')
    probe('udp', 'B', 'B')
    opened = event('simulated-open')
    for protocol in ('tcp', 'udp', 'dns'):
        probe(protocol, 'B')
    receipts = [json.loads(line) for name in ('A', 'B', 'personal')
                for line in (directory / f'{name}.jsonl').read_text().splitlines()]
    for row in sorted([closed, opened, *receipts], key=lambda row: row['ns']):
        print(json.dumps(row))
    if sorted(r['id'] for r in receipts) != sorted(sends):
        raise ValueError('missing, duplicate or uncorrelated receiver ID')
    late = next(r for r in receipts if r['id'] == late_payload.strip().decode())
    if late['ns'] <= closed['ns']:
        raise ValueError('late-receive control did not cross cutoff')
    violations = reconcile(sends, receipts, closed['ns'], opened['ns'])
    if violations != expected_violations:
        raise ValueError(f'wrong findings: expected {expected_violations}, observed {violations}')
    print(json.dumps(dict(kind='controls-passed', probes=len(sends), detected=violations)))


if __name__ == '__main__':
    controls(Path(sys.argv[1]))
