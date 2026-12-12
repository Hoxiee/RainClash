import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/features/doctor/environment/probes.dart';

void main() {
  test('a TCP probe reports only listening ports', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;

    expect(await tcpReachable('127.0.0.1', port), isTrue);

    await server.close();

    expect(await tcpReachable('127.0.0.1', port), isFalse);
    expect(await tcpReachable('127.0.0.1', 1), isFalse);
  });

  test('a DNS probe ignores an invalid server and an empty answer', () async {
    expect(
      await dnsAnswers('not-an-address', const Duration(milliseconds: 10)),
      isFalse,
    );
    expect(
      await dnsAnswers('127.0.0.1', const Duration(milliseconds: 50)),
      isFalse,
    );
  });
}
