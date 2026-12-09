"""Independent TCP, UDP and DNS witnesses for the strict work lab."""

import argparse
import hashlib
import json
import os
import re
import selectors
import socket
import socketserver
import struct
import threading
import time
from pathlib import Path

WORK_IP = '198.18.0.1'
PERSONAL_IP = '192.0.2.14'
PERSONAL_IP6 = '2001:db8:3::2'
ORIGIN = (WORK_IP, 18080)
DNS_PORT = 53
PROXY = (PERSONAL_IP, 3128)
ID = re.compile(rb'[0-9a-f]{32}')


def event(kind, **fields):
    return dict(kind=kind, **fields, ns=time.monotonic_ns())


def dns_query(token):
    header = struct.pack('!6H', int(token[:4], 16), 0x0100, 1, 0, 0, 0)
    return header + b'\x20' + token + b'\x04work\x04test\x00\x00\x01\x00\x01'


def dns_question(query):
    if len(query) < 17 or query[2] & 0x80 or query[4:6] != b'\x00\x01':
        return None
    labels = []
    pos = 12
    while pos < len(query):
        length = query[pos]
        pos += 1
        if not length:
            if labels and len(query) >= pos + 4:
                token = labels[0] if ID.fullmatch(labels[0]) else hashlib.sha256(query[12:pos+4]).hexdigest()[:32].encode()
                return token, query[12:pos + 4]
            return None
        if length > 63 or pos + length > len(query):
            return None
        labels.append(query[pos:pos + length])
        pos += length
    return None


def dns_reply(query, question, answer):
    if question[-4:-2] != b'\x00\x01':
        return query[:2] + struct.pack('!5H', 0x8580, 1, 0, 0, 0) + question
    return (query[:2] + struct.pack('!5H', 0x8580, 1, 1, 0, 0) + question
            + struct.pack('!HHHIH', 0xc00c, 1, 1, 0, 4) + socket.inet_aton(answer))


class TCPOrigin(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(10)
        while line := self.rfile.readline(34):
            token = line.removesuffix(b'\n')
            if not ID.fullmatch(token):
                return
            self.server.record('tcp', token)
            self.wfile.write(line)


class HTTPOrigin(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(10)
        request = self.rfile.readline(256).split()
        if len(request) != 3 or request[0] != b'GET' or not request[1].startswith(b'/probe/'):
            return
        token = request[1][7:]
        if not ID.fullmatch(token):
            return
        for _ in range(32):
            if self.rfile.readline(4096) == b'\r\n':
                break
        else:
            return
        self.server.record('http', token)
        self.wfile.write(b'HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n')


class DatagramOrigin(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        if self.server.server_address[1] == DNS_PORT:
            question = dns_question(data)
            if question is None:
                return
            token, wire = question
            self.server.record('dns6' if self.server.address_family == socket.AF_INET6 else 'dns', token)
            answer = PERSONAL_IP if self.server.name == 'personal' else WORK_IP
            sock.sendto(dns_reply(data, wire, answer), self.client_address)
        elif ID.fullmatch(data):
            self.server.record('udp', data)
            sock.sendto(data, self.client_address)


class DNSStreamOrigin(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(10)
        while prefix := self.rfile.read(2):
            if len(prefix) != 2:
                return
            length = struct.unpack('!H', prefix)[0]
            query = self.rfile.read(length)
            if len(query) != length:
                return
            question = dns_question(query)
            if question is None:
                return
            token, wire = question
            self.server.record('dns-tcp6' if self.server.address_family == socket.AF_INET6 else 'dns-tcp', token)
            answer = PERSONAL_IP if self.server.name == 'personal' else WORK_IP
            reply = dns_reply(query, wire, answer)
            self.wfile.write(struct.pack('!H', len(reply)) + reply)


class PersonalProxy(socketserver.StreamRequestHandler):
    rbufsize = 0

    def handle(self):
        self.connection.settimeout(10)
        if self.rfile.readline(128) != b'CONNECT 198.18.0.1:18080 HTTP/1.1\r\n':
            return
        for _ in range(16):
            if self.rfile.readline(512) == b'\r\n':
                break
        else:
            return
        with socket.create_connection(ORIGIN, timeout=5) as upstream:
            self.wfile.write(b'HTTP/1.1 200 Connection established\r\n\r\n')
            with selectors.DefaultSelector() as poll:
                poll.register(self.connection, selectors.EVENT_READ, upstream)
                poll.register(upstream, selectors.EVENT_READ, self.connection)
                while ready := poll.select(10):
                    for key, _ in ready:
                        data = key.fileobj.recv(4096)
                        if not data:
                            return
                        key.data.sendall(data)


def serve(name, directory):
    lock = threading.Lock()
    with (directory / f'{name}.jsonl').open('x', buffering=1) as log:
        def record(protocol, token):
            row = event('received', receiver=name, protocol=protocol, id=token.decode())
            with lock:
                log.write(json.dumps(row) + '\n')

        services = [
            (socketserver.ThreadingTCPServer, ORIGIN, TCPOrigin),
            (socketserver.ThreadingTCPServer, (WORK_IP, 18081), HTTPOrigin),
            (socketserver.UDPServer, ORIGIN, DatagramOrigin),
            (socketserver.UDPServer, (PERSONAL_IP if name == 'personal' else WORK_IP, DNS_PORT), DatagramOrigin),
            (socketserver.ThreadingTCPServer, (PERSONAL_IP if name == 'personal' else WORK_IP, DNS_PORT), DNSStreamOrigin),
        ]
        if name == 'personal':
            services.append((socketserver.UDPServer, (PERSONAL_IP, 18082), DatagramOrigin))
            services.append((socketserver.ThreadingTCPServer, PROXY, PersonalProxy))
            class UDP6Server(socketserver.UDPServer):
                address_family = socket.AF_INET6

            class TCP6Server(socketserver.ThreadingTCPServer):
                address_family = socket.AF_INET6

            for address in [(PERSONAL_IP6, DNS_PORT), ('fe80::53', DNS_PORT, 0, socket.if_nametoindex('eth0'))]:
                services.append((UDP6Server, address, DatagramOrigin))
                services.append((TCP6Server, address, DNSStreamOrigin))
            services.append((UDP6Server, (PERSONAL_IP6, 18082), DatagramOrigin))
        servers = []
        for cls, address, handler in services:
            server = cls(address, handler)
            server.record, server.name = record, name
            servers.append(server)
            threading.Thread(target=server.serve_forever, daemon=True).start()
        (directory / f'{name}.ready').write_text(str(os.getpid()))
        threading.Event().wait()


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('name', choices=['A', 'B', 'personal'])
    parser.add_argument('state', type=Path)
    args = parser.parse_args()
    serve(args.name, args.state)
