import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:rainclash/core/controller.dart';
import 'package:rainclash/core/interface.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/doctor/account/fetch.dart';
import 'package:rainclash/features/doctor/kernel.dart';
import 'package:rainclash/features/doctor/path.dart';
import 'package:rainclash/features/doctor/probes/scheduler.dart';
import 'package:rainclash/features/doctor/probes/verify.dart';
import 'package:rainclash/features/doctor/remedies/best_node.dart';
import 'package:rainclash/features/proxy_chains/proxy_chains.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/subscriptions/transport/transport.dart';

import '../../helpers/test_profiles.dart';

const _groups = [
  Group(type: GroupType.Selector, name: 'Hidden', hidden: true),
  Group(type: GroupType.Selector, name: 'Proxy', hidden: false),
  Group(type: GroupType.URLTest, name: 'Auto', hidden: false),
];

class _NoKernel extends Mock implements DiagnosticKernel {}

class _MockCore extends Mock implements CoreHandlerInterface {}

/// A Core whose delay tests answer only when [answer] says so and whose
/// reach never does.
class _VerifyRig {
  _VerifyRig() {
    when(() => core.asyncTestDelay(any(), any(), any())).thenAnswer((_) {
      final dial = Completer<Delay?>();
      dials.add(dial);
      return dial.future;
    });
    when(() => core.reach(any())).thenAnswer((_) {
      reaches++;
      return Completer<ReachResult?>().future;
    });
  }

  final core = _MockCore();
  final dials = <Completer<Delay?>>[];
  int reaches = 0;
  late final container = ProviderContainer(
    overrides: [
      profilesProvider.overrideWith(TestProfiles.new),
      mainGroupProvider.overrideWithValue('Proxy'),
      coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
    ],
  );

  /// Starts the internet step; the result reads null until it settles.
  StepCheck? Function() start(Duration? limit) {
    final check = container.read(
      Provider(
        (ref) => verifyCheck(ref, _NoKernel(), PathStep.internet, limit)!,
      ),
    );
    StepCheck? result;
    unawaited(check.run(ProbeToken()).then((value) => result = value));
    return () => result;
  }

  void answer(int dial, int value) =>
      dials[dial].complete(Delay(name: 'Proxy', url: '', value: value));
}

class _RecordingProxiesAction extends ProxiesAction {
  static final List<String> tested = [];

  @override
  Future<void> delayTestGroups(List<Group> groups) async {
    tested.addAll(groups.map((group) => group.name));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('resolveMainGroup', () {
    test('direct mode has no main group', () {
      expect(
        resolveMainGroup(
          mode: Mode.direct,
          groups: _groups,
          serverGroup: 'Auto',
        ),
        isNull,
      );
    });

    test('global mode always dials GLOBAL', () {
      expect(resolveMainGroup(mode: Mode.global, groups: _groups), 'GLOBAL');
    });

    test('the provider hint wins in any case', () {
      expect(
        resolveMainGroup(mode: Mode.rule, groups: _groups, serverGroup: 'auto'),
        'Auto',
      );
    });

    test('an unknown hint falls back to the first shown group', () {
      expect(
        resolveMainGroup(
          mode: Mode.rule,
          groups: _groups,
          serverGroup: 'Missing',
        ),
        'Proxy',
      );
    });

    test('a hidden group is never the main group', () {
      expect(
        resolveMainGroup(
          mode: Mode.rule,
          groups: _groups,
          serverGroup: 'Hidden',
        ),
        'Proxy',
      );
      expect(resolveMainGroup(mode: Mode.rule, groups: const []), isNull);
    });

    test('the dashboard picks the same group', () {
      for (final hint in [null, 'auto', 'Missing', 'Hidden']) {
        expect(
          resolveMainGroup(mode: Mode.rule, groups: _groups, serverGroup: hint),
          pickMainGroup(shownGroups(Mode.rule, _groups), hint)?.name,
        );
      }
    });
  });

  group('verifyCheck', () {
    setUpAll(() {
      registerFallbackValue(const ReachParams(url: '', timeout: 0));
      registerFallbackValue(Duration.zero);
    });

    const limit = Duration(seconds: 3);
    const slower = Duration(milliseconds: 2999);

    test('a limit bounds the wait for a Core test slot', () {
      fakeAsync((async) {
        final rig = _VerifyRig();
        final result = rig.start(limit);
        async.elapse(slower);
        expect(result(), isNull);
        async.elapse(const Duration(milliseconds: 1));
        expect(result()?.status, PathStepStatus.unknown);
        rig.container.dispose();
      });
    });

    test('a limit bounds the reach after a fast failure', () {
      fakeAsync((async) {
        final rig = _VerifyRig();
        final result = rig.start(limit);
        async.flushMicrotasks();
        rig.answer(0, -2);
        async.elapse(slower);
        expect(rig.reaches, 1);
        expect(result(), isNull);
        async.elapse(const Duration(milliseconds: 1));
        expect(result()?.status, PathStepStatus.unknown);
        rig.container.dispose();
      });
    });

    test('an expired dial starts no reach', () {
      fakeAsync((async) {
        final rig = _VerifyRig()..start(limit);
        async.elapse(limit);
        rig.answer(0, -2);
        async.flushMicrotasks();
        expect(rig.reaches, 0);
        rig.container.dispose();
      });
    });

    test(
      'a retry waits for the expired dial instead of dialling beside it',
      () {
        fakeAsync((async) {
          final rig = _VerifyRig()..start(limit);
          async.elapse(limit);
          final retry = rig.start(const Duration(seconds: 12));
          async.flushMicrotasks();
          expect(rig.dials, hasLength(1));
          rig.answer(0, -1);
          async.flushMicrotasks();
          expect(rig.dials, hasLength(2));
          rig.answer(1, 140);
          async.flushMicrotasks();
          expect(retry()?.status, PathStepStatus.pass);
          rig.container.dispose();
        });
      },
    );

    test('a late pass of the expired dial answers the retry', () {
      fakeAsync((async) {
        final rig = _VerifyRig()..start(limit);
        async.elapse(limit);
        final retry = rig.start(const Duration(seconds: 12));
        rig.answer(0, 4200);
        async.flushMicrotasks();
        expect(retry()?.status, PathStepStatus.pass);
        expect(rig.dials, hasLength(1));
        rig.container.dispose();
      });
    });

    test(
      'stays inconclusive without a main group instead of dialling',
      () async {
        final container = ProviderContainer(
          overrides: [profilesProvider.overrideWith(TestProfiles.new)],
        );
        addTearDown(container.dispose);
        final check = container.read(
          Provider((ref) => verifyCheck(ref, _NoKernel(), PathStep.internet)!),
        );
        final result = await check.run(ProbeToken());
        expect(result.status, PathStepStatus.unknown);
      },
    );
  });

  group('fastestNode', () {
    test('never picks a built-in outbound or a dead node', () {
      const nodes = [
        Proxy(name: 'DIRECT', type: 'Direct'),
        Proxy(name: 'Slow', type: 'Vless'),
        Proxy(name: 'Dead', type: 'Trojan'),
        Proxy(name: 'Fast', type: 'Hysteria2'),
      ];
      final delays = {'DIRECT': 1, 'Slow': 300, 'Dead': -1, 'Fast': 80};
      expect(fastestNode(nodes, (proxy) => delays[proxy.name]), 'Fast');
      expect(fastestNode(nodes.take(1).toList(), (_) => 1), isNull);
    });
  });

  group('selectBestNode', () {
    test('re-tests the group holding a selected broken chain', () async {
      final container = ProviderContainer(
        overrides: [
          mainGroupProvider.overrideWithValue('Proxy'),
          selectedBrokenChainProvider.overrideWithValue(
            const ChainReport(
              id: 1,
              group: 'A → B',
              status: ChainStatus.broken,
              target: 'Inner',
            ),
          ),
          groupsProvider.overrideWithBuild(
            (_, _) => const [
              Group(type: GroupType.Selector, name: 'Proxy'),
              Group(type: GroupType.Selector, name: 'Inner'),
            ],
          ),
          proxiesActionProvider.overrideWith(_RecordingProxiesAction.new),
        ],
      );
      addTearDown(container.dispose);
      final run = FutureProvider((ref) => selectBestNode(ref));

      await expectLater(container.read(run.future), throwsStateError);
      expect(_RecordingProxiesAction.tested, ['Inner']);
    });
  });

  group('profileUpdateFailed', () {
    final at = DateTime(2026, 11, 9);

    test('keeps the status of a refused link', () {
      final fact = profileUpdateFailed(
        3,
        const SubscriptionException(SubscriptionFailure.http, status: 410),
        at: at,
      );
      expect(fact.status, 410);
      expect(fact.error, 'http');
      expect(fact.ok, isFalse);
    });

    test('drops the status of a failure that says nothing about the link', () {
      final fact = profileUpdateFailed(
        3,
        const SubscriptionException(
          SubscriptionFailure.rateLimited,
          status: 429,
        ),
        at: at,
      );
      expect(fact.status, isNull);
      expect(fact.error, 'rateLimited');
    });

    test('names an unrecognised error as other', () {
      expect(profileUpdateFailed(3, StateError('x'), at: at).error, 'other');
    });
  });
}
