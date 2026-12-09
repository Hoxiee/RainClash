import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:rainclash/core/controller.dart';
import 'package:rainclash/core/method.dart';
import 'package:rainclash/database/database.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/work/repository.dart';
import 'package:rainclash/work/session.dart';

import 'fixture.dart';

void main() {
  late Database database;
  late MemoryWorkKeyStore keys;
  late WorkNetworkRepository repository;
  late WorkNetwork network;
  late _Gateway gateway;
  late WorkSessionController session;
  setUp(() async {
    database = Database(NativeDatabase.memory());
    keys = MemoryWorkKeyStore();
    repository = WorkNetworkRepository(database, keys);
    network = await repository.importWireGuard(
      name: 'Company',
      source: workConfigSource(),
    );
    gateway = _Gateway(network);
    session = WorkSessionController(repository, gateway, changed: () {});
  });
  tearDown(() => database.close());

  test('a later status wins over an older failed refresh', () async {
    final old = Completer<Map<String, dynamic>>();
    gateway.onStatus = () => old.future;
    final first = session.refresh();
    gateway.onStatus = () async => _Gateway.report(null);
    await session.refresh();
    old.completeError(StateError('old connection failed'));
    await first;
    expect(session.report!.connection, WorkConnection.ready);
    expect(session.error, isNull);
  });

  test('disconnect invalidates an in-flight status and preparation', () async {
    final pending = Completer<Map<String, dynamic>>();
    gateway.onStatus = () => pending.future;
    final refresh = session.refresh();
    session.invalidate();
    pending.complete(_Gateway.report(null));
    await refresh;
    expect(session.report, isNull);
    gateway.beforePrepare = (_) async => session.invalidate();
    gateway.onStatus = () async => throw StateError('disconnected');
    await expectLater(session.activate(network.id), throwsStateError);
    expect(await database.workNetworksDao.intent(), isNull);
    expect(gateway.calls, isNot(contains(CoreMethod.workPolicySubmit)));
    expect(session.report, isNull);
    expect(session.busy, false);
  });

  test(
    'definition edits serialize with transitions and release on failure',
    () async {
      await expectLater(
        session.edit(() async {
          expect(session.busy, true);
          await expectLater(session.activate(network.id), throwsStateError);
          throw StateError('keystore locked');
        }),
        throwsStateError,
      );
      expect(session.busy, false);
      expect(gateway.calls, isEmpty);
      await session.activate(network.id);
    },
  );

  test('resume without intent cannot prepare a new policy', () async {
    await expectLater(session.resume(), throwsStateError);
    expect(gateway.calls, [CoreMethod.workPolicyStatus]);
    expect(await database.workNetworksDao.intent(), isNull);
  });

  test('malformed public status cannot survive as ready', () async {
    final report = _Gateway.report(null);
    for (final data in [
      {
        ...report,
        'core': {...report['core'] as Map, 'generation': -1},
      },
      {
        ...report,
        'host': {...report['host'] as Map, 'dns': 'true'},
      },
      {
        ...report,
        'host': {
          ...report['host'] as Map,
          'journal': {
            ...(report['host'] as Map)['journal'] as Map,
            'phase': 'unknown',
          },
        },
      },
    ]) {
      gateway.onStatus = () async => data;
      session.report = WorkReport(report);
      await session.refresh();
      expect(session.report, isNull);
      expect(session.error, isA<FormatException>());
    }
  });

  test('desktop gateway treats a missing RPC response as unknown', () async {
    final core = _Core();
    final gateway = DesktopWorkGateway(core);
    when(
      () => core.workPolicyCall(CoreMethod.workPolicyStatus, arguments: null),
    ).thenAnswer((_) async => null);
    await expectLater(
      gateway.call(CoreMethod.workPolicyStatus, null),
      throwsA(isA<CoreMethodException>()),
    );
    final status = _Gateway.report(null);
    when(
      () => core.workPolicyCall(CoreMethod.workPolicyStatus, arguments: null),
    ).thenAnswer((_) async => status);
    expect(await gateway.call(CoreMethod.workPolicyStatus, null), status);
  });

  test('submission reads committed intent and never persists keys', () async {
    gateway.beforeSubmit = (payload) async {
      final intent = await database.workNetworksDao.intent();
      expect(intent, isNotNull);
      expect(jsonDecode(jsonEncode(intent)), payload['intent']);
      expect(intent!.networkId, network.id);
      expect(intent.endpoint, '192.0.2.1:51820');
      expect(jsonEncode(intent), isNot(contains(workPrivateKey)));
      expect(
        jsonEncode(await database.workNetworksDao.query().get()),
        isNot(contains(workPresharedKey)),
      );
      expect((payload['secrets'] as Map)['privateKey'], workPrivateKey);
    };
    await session.activate(network.id);
    expect(session.report!.connection, WorkConnection.ready);
    expect(session.busy, false);
    expect(gateway.calls, [
      CoreMethod.workPolicyPrepare,
      CoreMethod.workPolicySubmit,
    ]);
  });

  test('missing keys cannot prepare or create intent', () async {
    keys.values.clear();
    await expectLater(session.activate(network.id), throwsStateError);
    expect(await database.workNetworksDao.intent(), isNull);
    expect(gateway.calls, [CoreMethod.workPolicyStatus]);
    expect(session.busy, false);
  });

  test('Safe Mode never submits a guard mutation', () async {
    session.safeMode = true;
    await expectLater(session.activate(network.id), throwsStateError);
    expect(gateway.calls, isEmpty);
    expect(await database.workNetworksDao.intent(), isNull);
  });

  test('a changed revision between prepare and commit cannot submit', () async {
    gateway.beforePrepare = (_) async {
      await database.workNetworksDao.put(
        network.copyWith(name: 'Changed', revision: 2),
      );
    };
    await expectLater(session.activate(network.id), throwsStateError);
    expect(await database.workNetworksDao.intent(), isNull);
    expect(gateway.calls, isNot(contains(CoreMethod.workPolicySubmit)));
  });

  test('a second operation cannot replace an unresolved intent', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    gateway.beforePrepare = (_) async {
      entered.complete();
      await release.future;
    };
    final first = session.activate(network.id);
    await entered.future;
    await expectLater(session.disable(), throwsStateError);
    expect(await database.workNetworksDao.intent(), isNull);
    release.complete();
    await first;
    expect((await database.workNetworksDao.intent())!.networkId, network.id);
  });

  test(
    'a lost submit response reconciles status and resumes the same intent',
    () async {
      gateway.loseReply = true;
      await expectLater(
        session.activate(network.id),
        throwsA(isA<CoreMethodException>()),
      );
      final saved = await database.workNetworksDao.intent();
      expect(saved, isNotNull);
      expect(session.report!.connection, WorkConnection.ready);
      await session.resume();
      expect(await database.workNetworksDao.intent(), saved);
      expect(gateway.preparations.last['resume'], true);
      expect(
        gateway.preparations.last['intent'],
        jsonDecode(jsonEncode(saved)),
      );
    },
  );

  test(
    'explicit off needs no device key and preserves the definition',
    () async {
      await session.activate(network.id);
      keys.values.clear();
      await session.disable();
      expect(session.report!.connection, WorkConnection.disabled);
      final off = await database.workNetworksDao.intent();
      expect(off!.networkId, isNull);
      expect(off.deviceId, isNull);
      expect(off.transition.b.isEmpty, true);
      expect(await database.workNetworksDao.get(network.id), network);
    },
  );

  test(
    'ready requires matching generation and every Helper acknowledgement',
    () {
      final base = _Gateway.report(null);
      for (final changed in [
        {...base, 'host': null},
        {...base, 'failure': 'work_helper_required'},
        {
          ...base,
          'host': {...base['host'] as Map, 'dns': false},
        },
        {
          ...base,
          'host': {...base['host'] as Map, 'address': false},
        },
        {
          ...base,
          'host': {...base['host'] as Map, 'persisted': false},
        },
        {
          ...base,
          'core': {...base['core'] as Map, 'generation': 8},
        },
        {
          ...base,
          'core': {...base['core'] as Map, 'blocked': true},
        },
      ]) {
        expect(WorkReport(changed).connection, isNot(WorkConnection.ready));
      }
      expect(WorkReport(base).connection, WorkConnection.ready);
    },
  );
}

final class _Gateway implements WorkGateway {
  _Gateway(this.network);
  final WorkNetwork network;
  final calls = <CoreMethod>[];
  final preparations = <Map<String, Object?>>[];
  Future<void> Function(Map<String, Object?>)? beforeSubmit;
  Future<void> Function(Map<String, Object?>)? beforePrepare;
  bool loseReply = false;
  Map<String, dynamic>? savedReport;
  Future<Map<String, dynamic>> Function()? onStatus;

  static Map<String, dynamic> report(WorkIntent? intent) {
    final enabled = intent == null || !intent.transition.b.isEmpty;
    final transition =
        intent?.transition ??
        const WorkTransition(
          generation: 1,
          tun: 'RainClash',
          interfaceId: 9,
          resolver: '198.19.0.2',
          a: WorkCoverage(),
          b: workCoverage,
          peerDigest: workPeerDigest,
        );
    return {
      'host': {
        'address': true,
        'dns': true,
        'persisted': true,
        'journal': {
          ...jsonDecode(jsonEncode(transition)) as Map,
          'phase': 'open',
          'digest': workPeerDigest,
        },
      },
      'core': {
        'generation': transition.generation,
        'coverage': transition.b.toJson(),
        'pending': const WorkCoverage().toJson(),
        'blocked': false,
        'exit': enabled ? 'open' : 'disabled',
        'ready': true,
      },
    };
  }

  @override
  Future<Map<String, dynamic>> call(
    CoreMethod method,
    Map<String, Object?>? arguments,
  ) async {
    calls.add(method);
    if (method == CoreMethod.workPolicyStatus) {
      if (onStatus != null) return onStatus!();
      return savedReport ?? report(null);
    }
    final payload = jsonDecode(jsonEncode(arguments)) as Map<String, dynamic>;
    if (method == CoreMethod.workPolicyPrepare) {
      preparations.add(payload);
      await beforePrepare?.call(payload);
      final previous = payload['intent'];
      if (payload['resume'] == true && previous != null) {
        return {
          'transition': (previous as Map)['transition'],
          'endpoint': previous['endpoint'],
        };
      }
      final enabled = payload['network'] != null;
      return {
        'transition': jsonDecode(
          jsonEncode(
            WorkTransition(
              generation: enabled ? 1 : 2,
              tun: 'RainClash',
              interfaceId: 9,
              resolver: '198.19.0.2',
              a: enabled ? const WorkCoverage() : workCoverage,
              b: enabled ? network.config.coverage : const WorkCoverage(),
              peerDigest: enabled ? workPeerDigest : '',
            ).toJson(),
          ),
        ),
        'endpoint': enabled ? '192.0.2.1:51820' : '',
      };
    }
    await beforeSubmit?.call(payload);
    savedReport = report(
      WorkIntent.fromJson(Map<String, Object?>.from(payload['intent'] as Map)),
    );
    if (loseReply) {
      loseReply = false;
      throw const CoreMethodException(
        code: 'work_unknown',
        message: 'work_unknown',
      );
    }
    return savedReport!;
  }
}

class _Core extends Mock implements CoreController {}
