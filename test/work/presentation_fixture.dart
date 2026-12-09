import 'package:drift/native.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:rainclash/core/method.dart';
import 'package:rainclash/database/database.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/providers/app.dart';
import 'package:rainclash/providers/work.dart';
import 'package:rainclash/work/repository.dart';
import 'package:rainclash/work/session.dart';

import 'fixture.dart';

class WorkPresentation {
  final database = Database(NativeDatabase.memory());
  late final repository = WorkNetworkRepository(database, MemoryWorkKeyStore());
  late WorkNetwork network;
  final calls = <CoreMethod>[];
  WorkSessionController? session;

  Future<void> prepare() async {
    network = await repository.importWireGuard(
      name: 'Acme Work',
      source: workConfigSource(),
    );
  }

  List<Override> overrides({
    WorkConnection connection = WorkConnection.disabled,
    bool safe = false,
    bool empty = false,
  }) => [
    workRepositoryProvider.overrideWithValue(repository),
    coreStatusProvider.overrideWithValue(CoreStatus.disconnected),
    safeModeProvider.overrideWithValue(safe),
    workNetworksProvider.overrideWith(
      (ref) => Stream.value(empty ? [] : [network]),
    ),
    workIntentProvider.overrideWith((ref) => Stream.value(null)),
    workSessionProvider.overrideWith(() => _Session(this, connection, safe)),
  ];

  Map<String, dynamic> report(WorkConnection connection) => {
    'host': connection == WorkConnection.unknown
        ? null
        : {
            'journal': connection == WorkConnection.disabled
                ? null
                : {
                    'generation': 7,
                    'tun': 'RainClash',
                    'interfaceId': 9,
                    'resolver': '198.19.0.2',
                    'a': const WorkCoverage().toJson(),
                    'b': network.config.coverage.toJson(),
                    'peerDigest': workPeerDigest,
                    'digest': workPeerDigest,
                    'phase': connection == WorkConnection.blocked
                        ? 'armed'
                        : 'open',
                  },
            'address': true,
            'dns': true,
            'persisted': true,
          },
    'core': {
      'generation': 7,
      'blocked': connection == WorkConnection.blocked,
      'exit': connection == WorkConnection.disabled
          ? 'disabled'
          : connection == WorkConnection.blocked
          ? 'unavailable'
          : 'open',
      'ready': connection == WorkConnection.ready,
    },
  };
}

class _Session extends WorkSession {
  _Session(this.fixture, this.connection, this.safe);
  final WorkPresentation fixture;
  final WorkConnection connection;
  final bool safe;

  @override
  int build() {
    controller = WorkSessionController(
      fixture.repository,
      _Gateway(fixture),
      changed: () {
        if (ref.mounted) state++;
      },
    )..safeMode = safe;
    final data = fixture.report(connection);
    final host = data['host'] as Map<String, dynamic>?;
    final journal = host?['journal'] as Map<String, dynamic>?;
    if (journal != null) {
      journal['b'] = {
        'addresses': workCoverage.addresses,
        'suffixes': workCoverage.suffixes,
      };
    }
    controller.report = WorkReport(data);
    fixture.session = controller;
    return 0;
  }
}

class _Gateway implements WorkGateway {
  _Gateway(this.fixture);
  final WorkPresentation fixture;
  @override
  Future<Map<String, dynamic>> call(
    CoreMethod method,
    Map<String, Object?>? arguments,
  ) async {
    fixture.calls.add(method);
    if (method == CoreMethod.workPolicyStatus) {
      return fixture.report(WorkConnection.unknown);
    }
    throw const CoreMethodException(
      code: 'work_tun_required',
      message: 'work_tun_required',
    );
  }
}
