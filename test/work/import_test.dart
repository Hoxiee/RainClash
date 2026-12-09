import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/work/import.dart';
import 'package:rainclash/work/validation.dart';

import 'fixture.dart';

void main() {
  test(
    'one peer retains supported fields and separates both secret keys',
    () async {
      final imported = parseWorkWireGuard(workConfigSource());
      expect(imported.config.coverage, workCoverage);
      expect(imported.config.localAddresses, ['10.80.0.2/32', 'fd80::2/128']);
      expect(imported.config.mtu, 1380);
      expect(imported.config.persistentKeepalive, 25);
      expect(imported.credentials.privateKey, workPrivateKey);
      expect(imported.credentials.presharedKey, workPresharedKey);
      final json = jsonEncode(imported.config);
      expect(WorkNetworkConfig.fromJson(jsonDecode(json)), imported.config);
      for (final secret in [workPrivateKey, workPresharedKey]) {
        expect(json, isNot(contains(secret)));
        expect(imported.toString(), isNot(contains(secret)));
        expect(imported.credentials.toString(), isNot(contains(secret)));
      }
      expect(await imported.credentials.publicKey(), isNot(workPrivateKey));
    },
  );

  test('full-tunnel import requires a separate explicit work policy', () {
    final full = workConfigSource()
        .replaceFirst('10.80.0.53, corp.test', '10.80.0.53')
        .replaceFirst('10.80.0.0/24, fd80::/64', '0.0.0.0/0, ::/0');
    expect(
      () => parseWorkWireGuard(full),
      throwsA(
        isA<WorkInputException>().having(
          (e) => e.failure,
          'failure',
          WorkInputFailure.coverageRequired,
        ),
      ),
    );
    expect(
      parseWorkWireGuard(full, coverage: workCoverage).config.coverage,
      workCoverage,
    );
  });

  test('adjacent allowed CIDRs jointly cover a work prefix', () {
    final source = workConfigSource().replaceFirst(
      '10.80.0.0/24, fd80::/64',
      '10.80.0.0/25, 10.80.0.128/25, fd80::/64',
    );
    expect(
      parseWorkWireGuard(source, coverage: workCoverage).config.coverage,
      workCoverage,
    );
  });

  test('a configured probe belongs to the imported work coverage', () {
    for (final url in [
      'https://health.corp.test/ready',
      'http://10.80.0.3:8080/ready',
      'http://[fd80::3]/ready',
    ]) {
      expect(
        parseWorkWireGuard(workConfigSource(), probeUrl: url).config.probeUrl,
        url,
      );
    }
    for (final url in [
      'https://personal.test/ready',
      'http://192.0.2.3/ready',
      'https://health.corp.test:invalid/ready',
      'https://health.corp.test:0/ready',
      'https://health.corp.test:65536/ready',
      'https://user:secret@health.corp.test/ready',
      'https://health.corp.test/ready?secret=value',
      'https://health.corp.test/ready#fragment',
      'ftp://health.corp.test/ready',
    ]) {
      expect(
        () => parseWorkWireGuard(workConfigSource(), probeUrl: url),
        throwsA(
          isA<WorkInputException>().having(
            (error) => error.field,
            'field',
            'Work probe',
          ),
        ),
      );
    }
    expect(
      () => parseWorkWireGuard(workConfigSource(), probeStatus: 600),
      throwsA(isA<WorkInputException>()),
    );
  });

  test('endpoint parsing returns a redacted field error for invalid ports', () {
    for (final endpoint in [
      '192.0.2.1:invalid',
      '[2001:db8::1]:invalid',
      'bad..host:51820',
      '192.0.2.1:0',
      '192.0.2.1:65536',
    ]) {
      expect(
        () => workEndpoint(endpoint),
        throwsA(
          isA<WorkInputException>().having(
            (error) => error.field,
            'field',
            'Endpoint',
          ),
        ),
      );
    }
  });

  test('work CIDRs require a local address of their own IP family', () {
    expect(
      () => parseWorkWireGuard(
        workConfigSource().replaceFirst(', fd80::2/128', ''),
      ),
      throwsA(
        isA<WorkInputException>().having(
          (error) => error.field,
          'field',
          'Address / Work CIDR',
        ),
      ),
    );
  });

  test(
    'unsupported directives and repeated scalar values are explicit errors',
    () {
      for (final directive in [
        'PostUp = echo nope',
        'ListenPort = 1234',
        'PrivateKey = $workPrivateKey',
      ]) {
        final source = workConfigSource().replaceFirst(
          '[Peer]',
          '$directive\n[Peer]',
        );
        expect(
          () => parseWorkWireGuard(source),
          throwsA(isA<WorkInputException>()),
        );
      }
      expect(
        () => parseWorkWireGuard(
          '${workConfigSource()}\n[Peer]\nPublicKey=$workPeerKey',
        ),
        throwsA(isA<WorkInputException>()),
      );
    },
  );

  test('invalid key decoder errors never include supplied secrets', () {
    for (final value in [
      'not-a-key-secret!',
      base64Encode(List.filled(31, 9)),
      base64Encode(List.filled(32, 0)),
    ]) {
      try {
        parseWorkWireGuard(
          workConfigSource().replaceFirst(workPrivateKey, value),
        );
        fail('invalid key accepted');
      } on WorkInputException catch (error) {
        expect(error.toString(), isNot(contains(value)));
        expect(error.field, 'PrivateKey');
      }
    }
  });

  test('invalid network policy and unsupported address forms fail closed', () {
    final mutations = <String, String>{
      '10.80.0.53, corp.test': '10.90.0.53, corp.test',
      '192.0.2.1:51820': '10.80.0.1:51820',
      '10.80.0.2/32, fd80::2/128': '10.80.0.2/32, 10.80.0.3/32',
      '1380': '1000',
      'PersistentKeepalive = 25': 'PersistentKeepalive = 65536',
      'corp.test': 'corp..test',
      '10.80.0.0/24': '::ffff:10.80.0.0/120',
    };
    for (final entry in mutations.entries) {
      expect(
        () => parseWorkWireGuard(
          workConfigSource().replaceFirst(entry.key, entry.value),
        ),
        throwsA(isA<WorkInputException>()),
        reason: entry.key,
      );
    }
    expect(
      () => parseWorkWireGuard(
        workConfigSource().replaceFirst(
          '192.0.2.1:51820',
          'vpn.CORP.test.:51820',
        ),
      ),
      throwsA(
        isA<WorkInputException>().having(
          (error) => error.field,
          'field',
          'Endpoint / DNS suffix',
        ),
      ),
    );
    expect(
      () => parseWorkWireGuard(
        workConfigSource(),
        coverage: const WorkCoverage(addresses: ['10.90.0.0/24']),
      ),
      throwsA(isA<WorkInputException>()),
    );
    expect(
      () => parseWorkWireGuard(' ' * 65537),
      throwsA(isA<WorkInputException>()),
    );
  });
}
