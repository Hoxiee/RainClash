import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart';
import 'package:rainclash/common/backup.dart';
import 'package:rainclash/common/constant.dart';
import 'package:rainclash/database/database.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/work/repository.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'fixture.dart';

void main() {
  late Directory root;
  late File snapshot;
  late WorkNetwork network;
  late WorkDeviceRegistration registration;
  late WorkIntent intent;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('rainclash-work-backup-');
    snapshot = File(join(root.path, 'snapshot.sqlite'));
    final database = Database(NativeDatabase(snapshot));
    try {
      network = await WorkNetworkRepository(
        database,
        MemoryWorkKeyStore(),
      ).importWireGuard(name: 'Company', source: workConfigSource());
      registration = (await database.workNetworksDao.registrations(
        network.id,
      )).single;
      intent = WorkIntent(
        transition: WorkTransition(
          generation: 7,
          tun: 'RainClash',
          interfaceId: 9,
          resolver: '198.19.0.2',
          a: const WorkCoverage(),
          b: network.config.coverage,
          peerDigest: workPeerDigest,
        ),
        networkId: network.id,
        deviceId: registration.id,
        networkRevision: network.revision,
        requestedAtMillis: 3,
      );
      await database.workNetworksDao.prepareIntent(intent);
    } finally {
      await database.close();
    }
  });

  tearDown(() => root.delete(recursive: true));

  Future<String> archive() async {
    final path = join(root.path, 'backup.zip');
    await writeBackupArchive(
      archivePath: path,
      configMap: const {'version': 1},
      databaseSnapshotPath: snapshot.path,
      homeDirPath: root.path,
      entries: const [],
    );
    return path;
  }

  test(
    'archive removes device and intent without changing the source',
    () async {
      final originalBytes = await snapshot.readAsBytes();
      final path = await archive();
      expect(await snapshot.readAsBytes(), originalBytes);
      final zipped = ZipDecoder().decodeBytes(await File(path).readAsBytes());
      final bytes =
          zipped.files
                  .singleWhere((entry) => entry.name == backupDatabaseName)
                  .content
              as List<int>;
      final archived = File(join(root.path, 'archived.sqlite'));
      await archived.writeAsBytes(bytes);
      final raw = sqlite.sqlite3.open(archived.path);
      try {
        expect(raw.select('SELECT * FROM work_intents'), isEmpty);
        expect(raw.select('SELECT * FROM work_device_registrations'), isEmpty);
        expect(
          raw.select('SELECT id FROM work_networks').single['id'],
          network.id,
        );
      } finally {
        raw.close();
      }
      final content = latin1.decode(bytes);
      for (final removed in [
        registration.id,
        registration.secretRef,
        workPrivateKey,
        workPresharedKey,
        '"generation":7',
      ]) {
        expect(content, isNot(contains(removed)));
      }
      final data = await readBackupArchive(
        archivePath: path,
        stagingDirPath: join(root.path, 'restore'),
      );
      expect(data.workNetworks, [network]);
    },
  );

  test(
    'an unsanitized archive still cannot restore device or intent',
    () async {
      final path = join(root.path, 'foreign.zip');
      final zipped = Archive()
        ..addFile(ArchiveFile.string('config.json', '{"version":1}'))
        ..addFile(
          ArchiveFile.bytes(backupDatabaseName, await snapshot.readAsBytes()),
        );
      await File(path).writeAsBytes(ZipEncoder().encodeBytes(zipped));
      final data = await readBackupArchive(
        archivePath: path,
        stagingDirPath: join(root.path, 'restore'),
      );
      final destination = Database(NativeDatabase.memory());
      try {
        await WorkNetworkRepository.restoreDefinitions(
          destination,
          data.workNetworks,
        );
        final restored =
            (await destination.workNetworksDao.query().get()).single;
        expect(restored.id, isNot(network.id));
        expect(restored.config, network.config);
        expect(
          await destination.workNetworksDao.registrations(restored.id),
          isEmpty,
        );
        expect(await destination.workNetworksDao.intent(), isNull);
      } finally {
        await destination.close();
      }
    },
  );

  for (final config in ['[]', '{"privateKey":"sensitive-invalid-config"}']) {
    test('malformed work config is a redacted invalid backup', () async {
      final raw = sqlite.sqlite3.open(snapshot.path);
      try {
        raw.execute('UPDATE work_networks SET config = ?', [config]);
      } finally {
        raw.close();
      }
      await expectLater(
        readBackupArchive(
          archivePath: await archive(),
          stagingDirPath: join(root.path, 'restore'),
        ),
        throwsA(
          isA<BackupException>().having(
            (error) => error.failure,
            'failure',
            BackupFailure.invalid,
          ),
        ),
      );
    });
  }

  test(
    'restoring definitions preserves local intent, keys and revisions',
    () async {
      final database = Database(NativeDatabase(snapshot));
      try {
        final changed = network.copyWith(
          name: 'Another company',
          revision: 23,
          config: network.config.copyWith(endpoint: '192.0.2.2:51820'),
        );
        await WorkNetworkRepository.restoreDefinitions(database, [
          network,
          changed,
        ]);
        await WorkNetworkRepository.restoreDefinitions(database, [
          network,
          changed,
        ]);
        final stored = await database.workNetworksDao.query().get();
        expect(stored, hasLength(2));
        expect(await database.workNetworksDao.get(network.id), network);
        expect(await database.workNetworksDao.intent(), intent);
        expect(await database.workNetworksDao.registrations(network.id), [
          registration,
        ]);
        final restored = stored.singleWhere((item) => item.id != network.id);
        expect(restored.name, changed.name);
        expect(restored.revision, 1);
        expect(restored.config, changed.config);
        expect(
          await database.workNetworksDao.registrations(restored.id),
          isEmpty,
        );
      } finally {
        await database.close();
      }
    },
  );

  test(
    'an invalid definition rolls back every definition in the restore',
    () async {
      final database = Database(NativeDatabase(snapshot));
      try {
        await expectLater(
          WorkNetworkRepository.restoreDefinitions(database, [
            network.copyWith(name: 'Valid copy'),
            network.copyWith(
              config: network.config.copyWith(resolver: 'invalid'),
            ),
          ]),
          throwsA(isA<Exception>()),
        );
        expect(await database.workNetworksDao.query().get(), [network]);
        expect(await database.workNetworksDao.intent(), intent);
      } finally {
        await database.close();
      }
    },
  );
}
