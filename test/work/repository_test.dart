import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/database/database.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/work/credentials.dart';
import 'package:rainclash/work/repository.dart';

import 'fixture.dart';

void main() {
  late Database database;
  late MemoryWorkKeyStore keys;
  late WorkNetworkRepository repository;
  setUp(() {
    database = Database(NativeDatabase.memory());
    keys = MemoryWorkKeyStore();
    repository = WorkNetworkRepository(database, keys);
  });
  tearDown(() => database.close());

  test(
    'reattachment rotates a lost registration and never reuses its key reference',
    () async {
      final network = await repository.importWireGuard(
        name: 'Company',
        source: workConfigSource(),
      );
      final original = (await database.workNetworksDao.registrations(
        network.id,
      )).single;
      expect(
        await repository.importWireGuard(
          name: 'Company',
          source: workConfigSource(),
          existingId: network.id,
        ),
        network,
      );
      expect(
        (await database.workNetworksDao.registrations(network.id)).single,
        original,
      );
      keys.values.clear();
      await repository.importWireGuard(
        name: 'Company',
        source: workConfigSource(),
        existingId: network.id,
      );
      final replacement = (await database.workNetworksDao.registrations(
        network.id,
      )).single;
      expect(replacement.id, isNot(original.id));
      expect(replacement.secretRef, isNot(original.secretRef));
      expect(replacement.publicKey, original.publicKey);
      expect(await database.workNetworksDao.get(network.id), network);
    },
  );

  test(
    'lost keys require explicit off before reattachment or deletion',
    () async {
      final network = await repository.importWireGuard(
        name: 'Company',
        source: workConfigSource(),
      );
      final original = (await database.workNetworksDao.registrations(
        network.id,
      )).single;
      final intent = WorkIntent(
        transition: WorkTransition(
          generation: 1,
          tun: 'RainClash',
          interfaceId: 9,
          resolver: '198.19.0.2',
          a: const WorkCoverage(),
          b: network.config.coverage,
          peerDigest: workPeerDigest,
        ),
        requestedAtMillis: 1,
        networkId: network.id,
        deviceId: original.id,
        networkRevision: 1,
      );
      await database.workNetworksDao.prepareIntent(intent);
      keys.values.clear();
      await expectLater(
        repository.importWireGuard(
          name: 'Company',
          source: workConfigSource(),
          existingId: network.id,
        ),
        throwsStateError,
      );
      await expectLater(repository.remove(network.id), throwsStateError);
      expect(keys.values, isEmpty);
      expect(
        (await database.workNetworksDao.registrations(network.id)).single,
        original,
      );
      await database.workNetworksDao.prepareIntent(
        WorkIntent(
          transition: intent.transition.copyWith(
            generation: 2,
            a: intent.transition.b,
            b: const WorkCoverage(),
            peerDigest: '',
          ),
          requestedAtMillis: 2,
        ),
      );
      await repository.importWireGuard(
        name: 'Company',
        source: workConfigSource(),
        existingId: network.id,
      );
      await repository.remove(network.id);
      expect(keys.values, isEmpty);
      expect(await database.workNetworksDao.get(network.id), isNull);
    },
  );

  test(
    'import stores public registration without changing activation intent',
    () async {
      final network = await repository.importWireGuard(
        name: 'Company',
        source: workConfigSource(),
      );
      expect(await database.workNetworksDao.query().get(), [network]);
      expect(await database.workNetworksDao.intent(), isNull);
      final registration = (await database.workNetworksDao.registrations(
        network.id,
      )).single;
      expect(
        registration.publicKey,
        await keys.values.values.single.publicKey(),
      );
      expect(
        (await repository.credentials(registration))!.privateKey,
        workPrivateKey,
      );
      final rows = await database
          .customSelect(
            'SELECT * FROM work_networks UNION ALL SELECT id, network_id, 1, public_key, created_at_millis FROM work_device_registrations',
          )
          .get();
      final serialized = jsonEncode(rows.map((row) => row.data).toList());
      expect(serialized, isNot(contains(workPrivateKey)));
      expect(serialized, isNot(contains(workPresharedKey)));
    },
  );

  test(
    'keystore failure leaves no public registration or plaintext fallback',
    () async {
      keys.failWrite = true;
      await expectLater(
        repository.importWireGuard(name: 'Company', source: workConfigSource()),
        throwsA(isA<WorkKeyStoreException>()),
      );
      expect(await database.workNetworksDao.query().get(), isEmpty);
      expect(
        await database.select(database.workDeviceRegistrations).get(),
        isEmpty,
      );
      expect(await database.workNetworksDao.intent(), isNull);
    },
  );

  test(
    'database failure rolls back registration and removes the new key',
    () async {
      await expectLater(
        repository.importWireGuard(name: ' ', source: workConfigSource()),
        throwsFormatException,
      );
      expect(await database.workNetworksDao.query().get(), isEmpty);
      expect(keys.values, isEmpty);
    },
  );

  test(
    'restored reference never admits a key with another device identity',
    () async {
      final network = await repository.importWireGuard(
        name: 'Company',
        source: workConfigSource(),
      );
      final registration = (await database.workNetworksDao.registrations(
        network.id,
      )).single;
      keys.values[registration.secretRef] = WorkCredentials(
        privateKey: workPeerKey,
      );
      await expectLater(
        repository.credentials(registration),
        throwsA(isA<WorkKeyStoreException>()),
      );
      keys.values.clear();
      expect(await repository.credentials(registration), isNull);
    },
  );
}
