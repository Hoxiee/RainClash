import 'dart:convert';

import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/work/credentials.dart';

final workPrivateKey = base64.encode(List.filled(32, 11));
final workPeerKey = base64.encode(List.filled(32, 22));
final workPresharedKey = base64.encode(List.filled(32, 33));
const workPeerDigest =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

String workConfigSource() =>
    '''
[Interface]
PrivateKey = $workPrivateKey
Address = 10.80.0.2/32, fd80::2/128
DNS = 10.80.0.53, corp.test
MTU = 1380

[Peer]
PublicKey = $workPeerKey
PresharedKey = $workPresharedKey
Endpoint = 192.0.2.1:51820
AllowedIPs = 10.80.0.0/24, fd80::/64
PersistentKeepalive = 25
''';

const workCoverage = WorkCoverage(
  addresses: ['10.80.0.0/24', 'fd80::/64'],
  suffixes: ['corp.test'],
);

final class MemoryWorkKeyStore implements WorkKeyStore {
  final values = <String, WorkCredentials>{};
  bool failWrite = false;

  @override
  Future<void> write(String reference, WorkCredentials credentials) async {
    if (failWrite) throw const WorkKeyStoreException();
    if (values.containsKey(reference)) throw StateError('duplicate reference');
    values[reference] = credentials;
  }

  @override
  Future<WorkCredentials?> read(String reference) async => values[reference];

  @override
  Future<void> delete(String reference) async => values.remove(reference);
}
