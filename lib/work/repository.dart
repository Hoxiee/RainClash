import 'package:flutter/foundation.dart' show compute;

import 'package:rainclash/database/database.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/work/credentials.dart';
import 'package:rainclash/work/import.dart';
import 'package:rainclash/work/validation.dart';
import 'package:uuid/uuid.dart';

final class WorkNetworkRepository {
  const WorkNetworkRepository(this.database, this.keyStore);

  final Database database;
  final WorkKeyStore keyStore;

  static Future<void> restoreDefinitions(
    Database database,
    List<WorkNetwork> networks,
  ) async {
    if (networks.isEmpty) return;
    await compute(_validateDefinitions, networks);
    await database.transaction(() async {
      final existing = {
        for (final network in await database.workNetworksDao.query().get())
          (network.name, network.config),
      };
      for (final network in networks) {
        if (!existing.add((network.name, network.config))) continue;
        final restored = network.copyWith(id: const Uuid().v4(), revision: 1);
        await database.workNetworksDao.put(restored);
      }
    });
  }

  Future<WorkNetwork> importWireGuard({
    required String name,
    required String source,
    WorkCoverage? coverage,
    String probeUrl = '',
    int probeStatus = 204,
    String? existingId,
  }) async {
    final prepared = await compute(_prepareImport, (
      source: source,
      coverage: coverage,
      probeUrl: probeUrl,
      probeStatus: probeStatus,
    ));
    final (imported, publicKey) = prepared;
    final existing = existingId == null
        ? null
        : await database.workNetworksDao.get(existingId);
    if (existingId != null &&
        (existing == null || existing.config != imported.config)) {
      throw const WorkInputException(
        WorkInputFailure.invalid,
        'WireGuard / saved network',
      );
    }
    final registrations = existing == null
        ? <WorkDeviceRegistration>[]
        : await database.workNetworksDao.registrations(existing.id);
    final previous = registrations.isEmpty ? null : registrations.single;
    if (previous != null && previous.publicKey != publicKey) {
      throw const WorkInputException(
        WorkInputFailure.invalid,
        'PrivateKey / device',
      );
    }
    if (previous != null) {
      final saved = await keyStore.read(previous.secretRef);
      if (saved != null) {
        if (saved.privateKey == imported.credentials.privateKey &&
            saved.presharedKey == imported.credentials.presharedKey) {
          return existing!;
        }
        throw const WorkKeyStoreException();
      }
      if ((await database.workNetworksDao.intent())?.networkId ==
          existing!.id) {
        throw StateError('work_disable_first');
      }
    }
    final id = existing?.id ?? const Uuid().v4();
    final reference = 'work.${const Uuid().v4()}';
    final now = DateTime.now().millisecondsSinceEpoch;
    final network =
        existing ??
        WorkNetwork(
          id: id,
          name: name.trim(),
          config: imported.config,
          createdAtMillis: now,
        );
    var keyWritten = false;
    try {
      await keyStore.write(reference, imported.credentials);
      keyWritten = true;
      await database.transaction(() async {
        if (previous != null) {
          final dao = database.workNetworksDao;
          if ((await dao.intent())?.networkId == id ||
              (await dao.registrations(id)).singleOrNull != previous) {
            throw StateError('work_disable_first');
          }
          await (database.delete(
            database.workDeviceRegistrations,
          )..where((row) => row.id.equals(previous.id))).go();
        }
        await database.workNetworksDao.put(network);
        await database.workNetworksDao.putRegistration(
          WorkDeviceRegistration(
            id: const Uuid().v4(),
            networkId: id,
            publicKey: publicKey,
            secretRef: reference,
            createdAtMillis: now,
          ),
        );
      });
    } catch (_) {
      if (keyWritten) await keyStore.delete(reference);
      rethrow;
    }
    return network;
  }

  Future<void> remove(String id) => database.transaction(() async {
    final dao = database.workNetworksDao;
    if ((await dao.intent())?.networkId == id) {
      throw StateError('work_disable_first');
    }
    final registrations = await dao.registrations(id);
    for (final registration in registrations) {
      await keyStore.delete(registration.secretRef);
    }
    await (database.delete(
      database.workNetworks,
    )..where((row) => row.id.equals(id))).go();
  });

  Future<WorkCredentials?> credentials(
    WorkDeviceRegistration registration,
  ) async {
    final credentials = await keyStore.read(registration.secretRef);
    if (credentials != null &&
        await credentials.publicKey() != registration.publicKey) {
      throw const WorkKeyStoreException();
    }
    return credentials;
  }
}

void _validateDefinitions(List<WorkNetwork> networks) {
  for (final network in networks) {
    validateWorkConfig(network.config);
  }
}

Future<(WorkWireGuardImport, String)> _prepareImport(
  ({String source, WorkCoverage? coverage, String probeUrl, int probeStatus})
  input,
) async {
  final imported = parseWorkWireGuard(
    input.source,
    coverage: input.coverage,
    probeUrl: input.probeUrl,
    probeStatus: input.probeStatus,
  );
  return (imported, await imported.credentials.publicKey());
}
