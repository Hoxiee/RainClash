import 'dart:async';

import 'package:rainclash/core/api/core_api.dart';
import 'package:rainclash/core/api/dto.dart';
import 'package:rainclash/core/api/errors.dart';
import 'package:rainclash/core/api/rain_core_api.dart';
import 'package:rainclash/core/event.dart';
import 'package:rainclash/core/interface.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockCore extends Mock implements CoreInterface {}

void main() {
  late _MockCore core;
  late RainCoreApi api;

  setUpAll(() {
    registerFallbackValue(
      const SetupParams(selectedMap: {}, testUrl: 'http://x.com'),
    );
  });

  setUp(() {
    core = _MockCore();
    api = RainCoreApi(core);
  });

  test('a rejected config reports its message as one issue', () async {
    when(() => core.validateConfig('a.yaml')).thenAnswer((_) async => 'bad');

    final issues = await api.validateConfig('a.yaml');

    expect(issues.single.message, 'bad');
  });

  test('a proxy listing reads as groups, members and nodes', () async {
    when(() => core.getProxies()).thenAnswer(
      (_) async => const ProxiesData(
        proxies: {
          'GLOBAL': {
            'type': 'select',
            'all': ['Proxy'],
            'now': 'Proxy',
          },
          'Proxy': {'type': 'ss', 'name': 'Proxy'},
        },
        all: ['GLOBAL', 'Proxy'],
      ),
    );

    final groups = await api.proxyGroups();

    expect(groups.order, ['GLOBAL', 'Proxy']);
    expect(groups.groups.single.name, 'GLOBAL');
    expect(groups.groups.single.all, ['Proxy']);
    expect(groups.nodes.single.name, 'Proxy');
  });

  test('a delay answer keeps the core value', () async {
    when(
      () => core.asyncTestDelay('u', 'p', const Duration(seconds: 3)),
    ).thenAnswer((_) async => const Delay(name: 'p', url: 'u', value: 42));

    final result = await api.testDelay('p', url: 'u', timeout: 3000);

    expect((result.name, result.url, result.value), ('p', 'u', 42));
  });

  test('closing named connections asks for each of them', () async {
    when(() => core.closeConnection(any())).thenAnswer((_) async => true);

    await api.closeConnections(ids: ['1', '2']);

    verify(() => core.closeConnection('1')).called(1);
    verify(() => core.closeConnection('2')).called(1);
  });

  test(
    'capabilities stay unavailable on a core that does not report them',
    () async {
      await expectLater(
        api.capabilities(),
        throwsA(
          isA<CoreMethodException>().having(
            (error) => error.code,
            'code',
            'not_implemented',
          ),
        ),
      );
    },
  );

  test('a log watch opens the log stream and closes it on cancel', () async {
    when(() => core.isInit).thenAnswer((_) async => true);
    when(() => core.startLog()).thenAnswer((_) async {});
    when(() => core.stopLog()).thenAnswer((_) async {});
    final entries = <List<LogEntry>>[];
    final subscription = api.watchLogs().listen(entries.add);
    await pumpEventQueue();

    coreEventManager.sendEvent(
      const CoreEvent(
        type: CoreEventType.log,
        data: {'LogLevel': 'info', 'Payload': 'hello'},
      ),
    );
    await pumpEventQueue();

    expect(entries.single.single.text, 'hello');
    await subscription.cancel();
    verify(() => core.stopLog()).called(1);
  });

  test(
    'a connection watch starts with the snapshot and follows requests',
    () async {
      when(() => core.getConnections()).thenAnswer(
        (_) async => [
          TrackerInfo(
            id: '1',
            start: DateTime.fromMillisecondsSinceEpoch(1000),
            metadata: const Metadata(),
            chains: const [],
            rule: 'Match',
            rulePayload: '',
          ),
        ],
      );
      final updates = <ConnectionUpdate>[];
      final subscription = api.watchConnections().listen(updates.add);
      await pumpEventQueue();

      coreEventManager.sendEvent(
        CoreEvent(
          type: CoreEventType.request,
          data: {
            'id': '2',
            'start': DateTime.fromMillisecondsSinceEpoch(
              2000,
            ).toIso8601String(),
            'metadata': {
              'network': 'tcp',
              'sourceIP': '10.0.0.1',
              'sourcePort': '5000',
              'destinationPort': '443',
              'host': 'b.test',
            },
            'chains': ['DIRECT'],
            'rule': 'Match',
            'rulePayload': '',
          },
        ),
      );
      await pumpEventQueue();

      expect(updates.first, isA<ConnectionsReset>());
      final changed = updates.last as ConnectionsChanged;
      expect(changed.delta.opened.single.id, '2');
      await subscription.cancel();
    },
  );

  test('a request during the connection snapshot is not lost', () async {
    final gate = Completer<List<TrackerInfo>>();
    when(() => core.getConnections()).thenAnswer((_) => gate.future);
    final updates = <ConnectionUpdate>[];
    final subscription = api.watchConnections().listen(updates.add);
    await pumpEventQueue();

    coreEventManager.sendEvent(
      CoreEvent(
        type: CoreEventType.request,
        data: {
          'id': 'race',
          'start': DateTime.fromMillisecondsSinceEpoch(3000).toIso8601String(),
          'metadata': {'network': 'tcp', 'sourceIP': '10.0.0.2'},
          'chains': const [],
          'rule': 'Match',
          'rulePayload': '',
        },
      ),
    );
    await pumpEventQueue();
    gate.complete(const []);
    await pumpEventQueue();

    expect(updates.first, isA<ConnectionsReset>());
    expect((updates[1] as ConnectionsChanged).delta.opened.single.id, 'race');
    await subscription.cancel();
  });

  test('traffic is polled as a stream sample', () async {
    when(
      () => core.getTraffic(false),
    ).thenAnswer((_) async => const Traffic(up: 10, down: 20));
    when(
      () => core.getTotalTraffic(false),
    ).thenAnswer((_) async => const Traffic(up: 100, down: 200));

    final sample = await api
        .watchTraffic(intervalMs: 10)
        .first
        .timeout(const Duration(seconds: 1));

    expect(
      (sample.up, sample.down, sample.totalUp, sample.totalDown),
      (10, 20, 100, 200),
    );
  });

  test('a log watch refuses a core that is not initialized', () async {
    when(() => core.isInit).thenAnswer((_) async => false);

    await expectLater(
      api.watchLogs().first,
      throwsA(
        isA<CoreMethodException>().having(
          (error) => error.code,
          'code',
          'core_unavailable',
        ),
      ),
    );
    verifyNever(() => core.startLog());
  });

  test('a rejected setup reports the Core message as an error', () async {
    when(() => core.setupConfig(any())).thenAnswer((_) async => 'bad config');

    await expectLater(
      api.applyConfig(options: const CoreOptionsArg(testUrl: 'http://x.com')),
      throwsA(
        isA<CoreMethodException>()
            .having((error) => error.code, 'code', 'core_error')
            .having((error) => error.message, 'message', 'bad config'),
      ),
    );
  });

  test('host-only apply options are not silently dropped', () async {
    await expectLater(
      api.applyConfig(
        options: const CoreOptionsArg(testUrl: 'http://x.com'),
        host: const {},
      ),
      throwsA(
        isA<CoreMethodException>().having(
          (error) => error.code,
          'code',
          'not_implemented',
        ),
      ),
    );
  });

  test(
    'an engine that never answered the log open leaves nothing running',
    () async {
      when(() => core.isInit).thenAnswer((_) async => true);
      when(() => core.startLog()).thenThrow(StateError('closed'));
      await expectLater(api.watchLogs().first, throwsA(isA<StateError>()));
      verifyNever(() => core.stopLog());
    },
  );
}
