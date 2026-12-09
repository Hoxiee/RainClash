part of 'database.dart';

@DataClassName('RawWorkNetwork')
class WorkNetworks extends Table {
  TextColumn get id => text()();

  TextColumn get name => text()();

  IntColumn get revision => integer()();

  TextColumn get config => text().map(const WorkNetworkConfigConverter())();

  IntColumn get createdAtMillis => integer()();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('RawWorkDeviceRegistration')
class WorkDeviceRegistrations extends Table {
  TextColumn get id => text()();

  TextColumn get networkId =>
      text().references(WorkNetworks, #id, onDelete: KeyAction.cascade)();

  TextColumn get publicKey => text()();

  TextColumn get secretRef => text()();

  IntColumn get createdAtMillis => integer()();

  @override
  Set<Column> get primaryKey => {id};

  @override
  List<Set<Column>> get uniqueKeys => [
    {networkId, publicKey},
    {secretRef},
  ];
}

@DataClassName('RawWorkIntent')
class WorkIntents extends Table {
  IntColumn get id => integer()();

  IntColumn get generation => integer()();

  TextColumn get networkId => text().nullable().references(WorkNetworks, #id)();

  TextColumn get deviceId =>
      text().nullable().references(WorkDeviceRegistrations, #id)();

  TextColumn get snapshot => text().map(const WorkIntentConverter())();

  @override
  Set<Column> get primaryKey => {id};

  @override
  List<String> get customConstraints => ['CHECK (id = 1)'];
}

@DriftAccessor(tables: [WorkNetworks, WorkDeviceRegistrations, WorkIntents])
class WorkNetworksDao extends DatabaseAccessor<Database>
    with _$WorkNetworksDaoMixin {
  WorkNetworksDao(super.attachedDatabase);

  Selectable<WorkNetwork> query() {
    return (select(workNetworks)..orderBy([(t) => OrderingTerm.asc(t.name)]))
        .map((row) => row.toWorkNetwork());
  }

  Future<WorkNetwork?> get(String id) async {
    final row = await (select(
      workNetworks,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    return row?.toWorkNetwork();
  }

  Future<void> put(WorkNetwork network) => transaction(() async {
    if (network.id.isEmpty ||
        network.name.trim().isEmpty ||
        network.name.length > 256 ||
        network.revision < 1) {
      throw const FormatException('Invalid work network record');
    }
    final previous = await get(network.id);
    if (previous != null &&
        network.revision <= previous.revision &&
        previous != network) {
      throw StateError('Work network revision did not advance');
    }
    await into(workNetworks).insertOnConflictUpdate(
      WorkNetworksCompanion.insert(
        id: network.id,
        name: network.name,
        revision: network.revision,
        config: network.config,
        createdAtMillis: network.createdAtMillis,
      ),
    );
  });

  Future<List<WorkDeviceRegistration>> registrations(String networkId) async {
    final rows = await (select(
      workDeviceRegistrations,
    )..where((t) => t.networkId.equals(networkId))).get();
    return [for (final row in rows) row.toRegistration()];
  }

  Future<void> putRegistration(WorkDeviceRegistration registration) =>
      transaction(() async {
        if (registration.id.isEmpty ||
            registration.publicKey.isEmpty ||
            registration.secretRef.isEmpty) {
          throw const FormatException('Invalid work registration record');
        }
        final previous = await (select(
          workDeviceRegistrations,
        )..where((t) => t.id.equals(registration.id))).getSingleOrNull();
        if (previous != null && previous.toRegistration() != registration) {
          throw StateError('Work registration is immutable');
        }
        await into(workDeviceRegistrations).insertOnConflictUpdate(
          WorkDeviceRegistrationsCompanion.insert(
            id: registration.id,
            networkId: registration.networkId,
            publicKey: registration.publicKey,
            secretRef: registration.secretRef,
            createdAtMillis: registration.createdAtMillis,
          ),
        );
      });

  Future<WorkIntent?> intent() async {
    return (await select(workIntents).getSingleOrNull())?.snapshot;
  }

  Future<void> prepareIntent(WorkIntent next) {
    return transaction(() async {
      final generation = next.transition.generation;
      if (generation < 1 ||
          next.transition.a.isEmpty && next.transition.b.isEmpty) {
        throw const FormatException('Invalid work transition');
      }
      if (next.transition.b.isEmpty) {
        if (next.networkId != null ||
            next.deviceId != null ||
            next.networkRevision != null ||
            next.transition.peerDigest.isNotEmpty) {
          throw const FormatException(
            'Disabled work intent retains a registration',
          );
        }
      } else {
        if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(next.transition.peerDigest)) {
          throw const FormatException('Missing public work peer binding');
        }
        final networkId = next.networkId;
        final network = networkId == null ? null : await get(networkId);
        final registration = await (select(
          workDeviceRegistrations,
        )..where((t) => t.id.equals(next.deviceId ?? ''))).getSingleOrNull();
        if (network == null ||
            registration == null ||
            registration.networkId != network.id ||
            next.networkRevision != network.revision ||
            next.transition.b != network.config.coverage) {
          throw StateError(
            'Work intent does not match the registered network revision',
          );
        }
      }
      final previous = await intent();
      if (previous != null &&
          (generation < previous.transition.generation ||
              generation == previous.transition.generation &&
                  previous != next)) {
        throw StateError('Work intent generation is stale');
      }
      await into(workIntents).insertOnConflictUpdate(
        WorkIntentsCompanion.insert(
          id: const Value(1),
          generation: generation,
          networkId: Value(next.networkId),
          deviceId: Value(next.deviceId),
          snapshot: next,
        ),
      );
    });
  }
}

extension RawWorkNetworkExt on RawWorkNetwork {
  WorkNetwork toWorkNetwork() => WorkNetwork(
    id: id,
    name: name,
    revision: revision,
    config: config,
    createdAtMillis: createdAtMillis,
  );
}

extension RawWorkDeviceRegistrationExt on RawWorkDeviceRegistration {
  WorkDeviceRegistration toRegistration() => WorkDeviceRegistration(
    id: id,
    networkId: networkId,
    publicKey: publicKey,
    secretRef: secretRef,
    createdAtMillis: createdAtMillis,
  );
}
