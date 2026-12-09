import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/database/database.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/work/import.dart';

import '../work/fixture.dart';

void main() {
  late Database database;
  late WorkNetwork network;
  late WorkDeviceRegistration registration;
  setUp(() async {
    database = Database(NativeDatabase.memory());
    network = WorkNetwork(
      id: 'company',
      name: 'Company',
      config: parseWorkWireGuard(workConfigSource()).config,
      createdAtMillis: 1,
    );
    registration = WorkDeviceRegistration(
      id: 'device',
      networkId: network.id,
      publicKey: workPeerKey,
      secretRef: 'work.0123456789abcdef',
      createdAtMillis: 2,
    );
    await database.workNetworksDao.put(network);
    await database.workNetworksDao.putRegistration(registration);
  });
  tearDown(() => database.close());

  WorkIntent intent(int generation) => WorkIntent(
    transition: WorkTransition(
      generation: generation,
      tun: 'RainClash',
      interfaceId: 9,
      resolver: '198.19.0.2',
      a: const WorkCoverage(),
      b: network.config.coverage,
      peerDigest: workPeerDigest,
    ),
    requestedAtMillis: 3,
    networkId: network.id,
    deviceId: registration.id,
    networkRevision: network.revision,
  );

  test(
    'intent is durable, idempotent and round-trips nested public data',
    () async {
      final next = intent(7);
      await database.workNetworksDao.prepareIntent(next);
      await database.workNetworksDao.prepareIntent(next);
      expect(await database.workNetworksDao.intent(), next);
      expect(WorkIntent.fromJson(jsonDecode(jsonEncode(next))), next);
      expect(await database.select(database.workIntents).get(), hasLength(1));
      await expectLater(
        database.workNetworksDao.prepareIntent(intent(6)),
        throwsStateError,
      );
      await expectLater(
        database.workNetworksDao.prepareIntent(
          next.copyWith(requestedAtMillis: 5),
        ),
        throwsStateError,
      );
      expect(await database.workNetworksDao.intent(), next);
    },
  );

  test(
    'mismatched network, device, coverage or revision cannot prepare',
    () async {
      final next = intent(1);
      for (final invalid in [
        next.copyWith(deviceId: 'unknown'),
        next.copyWith(networkId: 'unknown'),
        next.copyWith(networkRevision: 2),
        next.copyWith(
          transition: next.transition.copyWith(
            b: const WorkCoverage(suffixes: ['other.test']),
          ),
        ),
      ]) {
        await expectLater(
          database.workNetworksDao.prepareIntent(invalid),
          throwsStateError,
        );
      }
      expect(await database.workNetworksDao.intent(), isNull);
    },
  );

  test(
    'registrations are immutable and uniqueness is enforced by SQLite',
    () async {
      await database.workNetworksDao.putRegistration(registration);
      await expectLater(
        database.workNetworksDao.putRegistration(
          registration.copyWith(publicKey: workPrivateKey),
        ),
        throwsStateError,
      );
      await expectLater(
        database.workNetworksDao.putRegistration(
          registration.copyWith(id: 'duplicate'),
        ),
        throwsA(anything),
      );
      expect(await database.workNetworksDao.registrations(network.id), [
        registration,
      ]);
      await expectLater(
        database.workNetworksDao.putRegistration(
          registration.copyWith(
            id: 'orphan',
            networkId: 'missing',
            secretRef: 'another',
          ),
        ),
        throwsA(anything),
      );
    },
  );

  test('revision check and write serialize concurrent changes', () async {
    final results = await Future.wait([
      for (final label in ['A', 'B'])
        database.workNetworksDao
            .put(network.copyWith(name: label, revision: 2))
            .then<Object?>((_) => null, onError: (Object e) => e),
    ]);
    expect(results.whereType<StateError>(), hasLength(1));
    expect((await database.workNetworksDao.get(network.id))!.revision, 2);
    await expectLater(database.workNetworksDao.put(network), throwsStateError);
  });

  test(
    'an enabled intent requires the canonical public peer binding',
    () async {
      final valid = intent(1);
      for (final binding in ['', 'a', workPeerDigest.toUpperCase()]) {
        await expectLater(
          database.workNetworksDao.prepareIntent(
            valid.copyWith(
              transition: valid.transition.copyWith(peerDigest: binding),
            ),
          ),
          throwsFormatException,
        );
      }
      expect(await database.workNetworksDao.intent(), isNull);
    },
  );

  test(
    'pending intent protects its references and off has no key dependency',
    () async {
      await database.workNetworksDao.prepareIntent(intent(1));
      await expectLater(
        database.customStatement('DELETE FROM work_networks WHERE id = ?', [
          network.id,
        ]),
        throwsA(anything),
      );
      final off = WorkIntent(
        transition: intent(2).transition.copyWith(
          a: network.config.coverage,
          b: const WorkCoverage(),
          peerDigest: '',
        ),
        requestedAtMillis: 5,
      );
      await database.workNetworksDao.prepareIntent(off);
      await database.customStatement('DELETE FROM work_networks WHERE id = ?', [
        network.id,
      ]);
      expect(await database.workNetworksDao.intent(), off);
      expect(await database.workNetworksDao.registrations(network.id), isEmpty);
      await expectLater(
        database.customStatement(
          'INSERT INTO work_intents (id, generation, snapshot) VALUES (2, 1, ?)',
          [jsonEncode(off)],
        ),
        throwsA(anything),
      );
    },
  );
}
