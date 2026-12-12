import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/features/doctor/cause.dart';
import 'package:rainclash/features/doctor/journal.dart';
import 'package:rainclash/features/doctor/kernel.dart';
import 'package:rainclash/features/doctor/path.dart';
import 'package:rainclash/features/doctor/probes/scheduler.dart';
import 'package:rainclash/features/doctor/remedies/connection.dart';
import 'package:rainclash/features/doctor/rules/rules.dart';
import 'package:rainclash/features/doctor/snapshot.dart';
import 'package:rainclash/features/doctor/supervisor/health.dart';
import 'package:rainclash/features/doctor/supervisor/supervisor.dart';
import 'package:rainclash/models/models.dart';

final _start = DateTime(2026, 11, 9, 12);

class _Config implements ConfigAccess {
  Config config = const Config(
    themeProps: defaultThemeProps,
    patchClashConfig: defaultClashConfig,
  );

  @override
  Config read() => config;

  @override
  void write(Config next) => config = next;
}

const _ladderIds = [
  ConnectionRemedy.bestNode,
  'profile.update',
  ConnectionRemedy.resetConnections,
  ConnectionRemedy.restartCore,
  ConnectionRemedy.reconnect,
];

class _Rig {
  _Rig(this.async) {
    DateTime clock() => _start.add(async.elapsed);
    kernel = DoctorKernel(
      engine: const RuleEngine(defaultRules),
      scheduler: ProbeScheduler(clock: clock),
      journal: DiagnosticJournal(MemoryIncidentStore()),
      config: _Config(),
      remedies: [
        for (final id in _ladderIds)
          ConnectionRemedy(id, () async {
            applied.add(id);
            if (remedyTime > Duration.zero) {
              await Future<void>.delayed(remedyTime);
            }
            onRemedy[id]?.call();
          }),
      ],
      verifyChecks: (step, limit) => PathCheck(
        cost: CheckCost.local,
        run: (_) async {
          if (step != PathStep.internet) return const StepCheck.pass();
          checks++;
          limits.add(limit);
          if (stalls > 0) {
            stalls--;
            await Future<void>.delayed(limit ?? const Duration(seconds: 10));
            return const StepCheck.fail(FailureCause.timeout);
          }
          final gate = this.gate;
          if (gate != null) await gate.future;
          return answer;
        },
      ),
      clock: clock,
    );
    supervisor = ConnectionSupervisor(
      kernel: kernel,
      selectedNode: () => 'Tokyo 2',
      clock: clock,
    )..start();
    supervisor.updates.listen(phases.add);
  }

  final FakeAsync async;
  late final DoctorKernel kernel;
  late final ConnectionSupervisor supervisor;
  StepCheck answer = const StepCheck.pass();
  Completer<void>? gate;
  Duration remedyTime = Duration.zero;
  int checks = 0;
  int stalls = 0;
  final limits = <Duration?>[];
  final applied = <String>[];
  final onRemedy = <String, void Function()>{};
  final phases = <ConnectionHealth>[];

  ConnectionHealth get health => supervisor.health;

  void fail([FailureCause cause = FailureCause.timeout]) =>
      answer = StepCheck.fail(cause);

  void pass() => answer = const StepCheck.pass();

  void run(Duration duration) {
    async.elapse(duration);
    async.flushMicrotasks();
  }

  void settle() => run(const Duration(milliseconds: 50));

  void connect() {
    supervisor.setRunning(true);
    settle();
  }

  void dispose() {
    unawaited(supervisor.dispose());
    unawaited(kernel.dispose());
    async.flushMicrotasks();
  }
}

void _test(String name, void Function(_Rig rig) body) {
  test(name, () {
    fakeAsync((async) {
      final rig = _Rig(async);
      body(rig);
      rig.dispose();
    });
  });
}

void main() {
  group('connect phase', () {
    _test('connecting is set synchronously and a pass verifies', (rig) {
      rig.supervisor.setRunning(true);
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig.settle();
      expect(rig.health.phase, ConnectionPhase.verified);
      expect(rig.applied, isEmpty);
    });

    _test('a failed connect is confirmed and never heals by itself', (rig) {
      rig
        ..fail(FailureCause.authRejected)
        ..connect();
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig.run(const Duration(seconds: 3));
      expect(rig.checks, greaterThanOrEqualTo(2));
      expect(rig.applied, isEmpty);
      expect(rig.health.phase, ConnectionPhase.broken);
      expect(rig.health.cause, FailureCause.authRejected);
      expect(rig.health.repairFailed, isFalse);
    });

    _test('a connect that recovers on its own verifies', (rig) {
      rig
        ..fail()
        ..connect();
      rig
        ..pass()
        ..run(const Duration(seconds: 3));
      expect(rig.applied, isEmpty);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('a connect that cannot tell asks once more', (rig) {
      rig
        ..answer = const StepCheck.unknown()
        ..connect();
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig
        ..pass()
        ..run(const Duration(seconds: 3));
      expect(rig.checks, 2);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('the budget ends a check that never answers', (rig) {
      rig
        ..gate = Completer<void>()
        ..connect()
        ..run(const Duration(seconds: 14));
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig.run(const Duration(seconds: 1));
      expect(rig.health.phase, ConnectionPhase.broken);
      expect(rig.health.cause, FailureCause.timeout);
      rig.gate!.complete();
    });

    _test('a first check that stalls is asked again at once', (rig) {
      rig
        ..stalls = 1
        ..connect()
        ..run(const Duration(seconds: 3));
      expect(rig.checks, 2);
      expect(rig.health.phase, ConnectionPhase.verified);
      expect(rig.limits, const [Duration(seconds: 3), Duration(seconds: 12)]);
    });

    _test('a connect that keeps stalling ends with the budget', (rig) {
      rig
        ..stalls = 2
        ..connect()
        ..run(const Duration(seconds: 14));
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig.run(const Duration(seconds: 1));
      expect(rig.checks, 2);
      expect(rig.health.phase, ConnectionPhase.broken);
      expect(rig.health.cause, FailureCause.timeout);
    });

    _test('only a connect cuts its first check short', (rig) {
      rig.connect();
      unawaited(rig.supervisor.recheck());
      rig.settle();
      expect(rig.limits, const [Duration(seconds: 3), null]);
    });

    _test('nothing is verified while the app is hidden', (rig) {
      rig.supervisor.setVisible(false);
      rig.connect();
      expect(rig.checks, 0);
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig.supervisor.setVisible(true);
      rig.settle();
      expect(rig.checks, 1);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('a connect waits for the tunnel before its first check', (rig) {
      rig
        ..supervisor.setTunnelUp(false)
        ..connect()
        ..run(const Duration(seconds: 20));
      expect(rig.checks, 0);
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig
        ..supervisor.setTunnelUp(true)
        ..settle();
      expect(rig.checks, 1);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('a tunnel that goes down drops the verified check', (rig) {
      rig.connect();
      expect(rig.health.phase, ConnectionPhase.verified);
      final before = rig.checks;
      rig.supervisor.setTunnelUp(false);
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig.run(const Duration(seconds: 20));
      expect(rig.checks, before);
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig
        ..supervisor.setTunnelUp(true)
        ..settle();
      expect(rig.checks, before + 1);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('the budget counts from the tunnel coming up', (rig) {
      rig
        ..gate = Completer<void>()
        ..supervisor.setTunnelUp(false)
        ..connect()
        ..run(const Duration(seconds: 20))
        ..supervisor.setTunnelUp(true)
        ..run(const Duration(seconds: 14));
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig.run(const Duration(seconds: 1));
      expect(rig.health.phase, ConnectionPhase.broken);
      rig.gate!.complete();
    });

    _test('a dead node picked while verified is not protected', (rig) {
      rig.connect();
      expect(rig.health.phase, ConnectionPhase.verified);
      rig
        ..fail()
        ..supervisor.selectionPending(requested: 'Dead', applied: 'Old');
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig
        ..supervisor.selectionApplied()
        ..run(const Duration(seconds: 3));
      expect(rig.applied, isEmpty);
      expect(rig.health.phase, ConnectionPhase.broken);
    });

    _test('a live node picked while verified stays verified', (rig) {
      rig
        ..connect()
        ..supervisor.selectionPending(requested: 'Live', applied: 'Old')
        ..supervisor.selectionApplied();
      rig.settle();
      expect(rig.health.phase, ConnectionPhase.verified);
      expect(rig.applied, isEmpty);
    });

    _test('a pending selection is not checked before the Core applies it', (
      rig,
    ) {
      rig
        ..fail()
        ..connect()
        ..supervisor.selectionPending(requested: 'Working', applied: 'Dead');
      final before = rig.checks;
      rig.run(const Duration(seconds: 2));
      expect(rig.checks, before);
      expect(rig.health.phase, ConnectionPhase.connecting);
      rig
        ..pass()
        ..supervisor.selectionApplied()
        ..settle();
      expect(rig.checks, before + 1);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('a selection already applied is checked at once', (rig) {
      rig.connect();
      final before = rig.checks;
      rig.supervisor.selectionPending(requested: 'Tokyo 2', applied: 'Tokyo 2');
      rig.settle();
      expect(rig.checks, before + 1);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('a selection replaces a check that is still running', (rig) {
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 1))
        ..supervisor.selectionPending(requested: 'Working', applied: 'Dead')
        ..pass()
        ..supervisor.selectionApplied()
        ..settle();
      expect(rig.health.phase, ConnectionPhase.verified);
      rig.run(const Duration(seconds: 20));
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('stopping returns to idle', (rig) {
      rig
        ..connect()
        ..supervisor.setRunning(false);
      expect(rig.health, ConnectionHealth.idle);
    });
  });

  group('hysteresis', () {
    _test('one failed check is not broken yet', (rig) {
      rig
        ..connect()
        ..fail();
      unawaited(rig.supervisor.recheck());
      rig.settle();
      expect(rig.health.phase, ConnectionPhase.verified);
      rig
        ..pass()
        ..run(const Duration(seconds: 3));
      expect(rig.health.phase, ConnectionPhase.verified);
      expect(rig.checks, 3);
    });

    _test('two failed checks three seconds apart are broken', (rig) {
      rig
        ..connect()
        ..fail(FailureCause.reset);
      unawaited(rig.supervisor.recheck());
      rig.run(const Duration(seconds: 3));
      expect(rig.health.phase, ConnectionPhase.broken);
      expect(rig.health.cause, FailureCause.reset);
      expect(rig.applied, isEmpty);
    });

    _test('a broken connection takes one pass to be verified', (rig) {
      rig
        ..connect()
        ..fail();
      unawaited(rig.supervisor.recheck());
      rig
        ..run(const Duration(seconds: 3))
        ..pass();
      unawaited(rig.supervisor.recheck());
      rig.settle();
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('a broken connection is checked again while visible', (rig) {
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3));
      expect(rig.health.phase, ConnectionPhase.broken);
      final before = rig.checks;
      rig.run(const Duration(seconds: 15));
      expect(rig.checks, before + 1);
      rig.run(const Duration(seconds: 29));
      expect(rig.checks, before + 1);
      rig.run(const Duration(seconds: 1));
      expect(rig.checks, before + 2);
      rig
        ..pass()
        ..run(const Duration(seconds: 60));
      expect(rig.health.phase, ConnectionPhase.verified);
      rig.run(const Duration(minutes: 10));
      expect(rig.checks, before + 3);
    });

    _test('a hidden app never rechecks a broken connection', (rig) {
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3));
      final before = rig.checks;
      rig
        ..supervisor.setVisible(false)
        ..run(const Duration(minutes: 10));
      expect(rig.checks, before);
    });

    _test('a check that cannot tell is never a problem', (rig) {
      rig
        ..connect()
        ..answer = const StepCheck.unknown();
      unawaited(rig.supervisor.recheck());
      rig.run(const Duration(seconds: 5));
      expect(rig.health.phase, ConnectionPhase.unknown);
    });
  });

  group('triggers', () {
    _test('a network change verifies after the settle', (rig) {
      rig
        ..connect()
        ..supervisor.setNetwork(online: true)
        ..run(const Duration(seconds: 4));
      expect(rig.checks, 1);
      rig.run(const Duration(seconds: 1));
      expect(rig.checks, 2);
    });

    _test('a failure within the settle of a network change is ignored', (rig) {
      rig
        ..connect()
        ..supervisor.setNetwork(online: true)
        ..fail();
      unawaited(rig.supervisor.recheck());
      rig.run(const Duration(seconds: 1));
      expect(rig.health.phase, ConnectionPhase.verified);
      rig
        ..pass()
        ..run(const Duration(seconds: 10));
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('offline waits for the network and verifies when it returns', (rig) {
      rig
        ..connect()
        ..supervisor.setNetwork(online: false);
      expect(rig.health.phase, ConnectionPhase.waitingNetwork);
      rig.supervisor.setNetwork(online: true);
      rig.run(const Duration(seconds: 5));
      expect(rig.health.phase, ConnectionPhase.verified);
      expect(rig.checks, 2);
    });

    _test('resume repeats only a check older than two minutes', (rig) {
      rig
        ..connect()
        ..supervisor.setVisible(false)
        ..run(const Duration(minutes: 1))
        ..supervisor.setVisible(true)
        ..settle();
      expect(rig.checks, 1);
      rig
        ..supervisor.setVisible(false)
        ..run(const Duration(minutes: 2))
        ..supervisor.setVisible(true)
        ..settle();
      expect(rig.checks, 2);
    });
  });

  group('healing', () {
    _test('a broken connection is rechecked without healing', (rig) {
      rig
        ..fail(FailureCause.authRejected)
        ..connect()
        ..run(const Duration(seconds: 3));
      expect(rig.health.phase, ConnectionPhase.broken);
      expect(rig.applied, isEmpty);
      final before = rig.checks;
      rig.run(const Duration(seconds: 15));
      expect(rig.checks, before + 1);
      rig
        ..pass()
        ..run(const Duration(seconds: 60));
      expect(rig.health.phase, ConnectionPhase.verified);
      expect(rig.applied, isEmpty);
    });

    _test('recovering shows only once a tapped plan runs past 800 ms', (rig) {
      rig
        ..remedyTime = const Duration(seconds: 1)
        ..fail(FailureCause.authRejected)
        ..connect()
        ..run(const Duration(seconds: 3));
      expect(rig.health.phase, ConnectionPhase.broken);
      unawaited(rig.supervisor.repair());
      rig.run(const Duration(milliseconds: 900));
      expect(rig.health.phase, ConnectionPhase.recovering);
      expect(rig.health.step, HealStep.resetConnections);
      rig.onRemedy[ConnectionRemedy.resetConnections] = rig.pass;
      rig.run(const Duration(seconds: 3));
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('repair climbs the whole ladder and reports its failure', (rig) {
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3));
      expect(rig.health.phase, ConnectionPhase.broken);
      rig.applied.clear();
      bool? healed;
      unawaited(rig.supervisor.repair().then((value) => healed = value));
      rig.run(const Duration(seconds: 1));
      expect(healed, isFalse);
      expect(rig.applied, [
        ConnectionRemedy.resetConnections,
        'profile.update',
        ConnectionRemedy.restartCore,
        ConnectionRemedy.reconnect,
      ]);
      expect(rig.health.phase, ConnectionPhase.broken);
      expect(rig.health.repairFailed, isTrue);
      rig.pass();
      unawaited(rig.supervisor.recheck());
      rig.settle();
      expect(rig.health.phase, ConnectionPhase.verified);
      expect(rig.health.repairFailed, isFalse);
    });

    _test('repair skips a subscription fetched within the hour', (rig) {
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3))
        ..kernel.put(
          Facts.subscription,
          SubscriptionFact(
            profileId: 1,
            fetchedAt: _start.add(rig.async.elapsed),
          ),
        );
      unawaited(rig.supervisor.repair());
      rig.run(const Duration(seconds: 1));
      expect(rig.applied, isNot(contains('profile.update')));
      expect(rig.applied.last, ConnectionRemedy.reconnect);
    });

    _test('only a tap switches the server', (rig) {
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3));
      expect(rig.applied, isEmpty);
      rig.onRemedy[ConnectionRemedy.bestNode] = rig.pass;
      bool? healed;
      unawaited(rig.supervisor.switchServer().then((value) => healed = value));
      rig.settle();
      expect(healed, isTrue);
      expect(rig.applied, [ConnectionRemedy.bestNode]);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('a failed server switch keeps repair on offer', (rig) {
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3));
      unawaited(rig.supervisor.switchServer());
      rig.settle();
      expect(rig.applied, [ConnectionRemedy.bestNode]);
      expect(rig.health.phase, ConnectionPhase.broken);
      expect(rig.health.repairFailed, isFalse);
    });

    _test('a restart rung keeps the plan through its own reconnect', (rig) {
      rig
        ..fail()
        ..connect()
        ..onRemedy[ConnectionRemedy.restartCore] = () {
          rig.supervisor
            ..setRunning(false)
            ..setRunning(true);
          rig.pass();
        };
      bool? healed;
      unawaited(rig.supervisor.repair().then((value) => healed = value));
      rig.run(const Duration(seconds: 1));
      expect(healed, isTrue);
      expect(rig.applied.last, ConnectionRemedy.restartCore);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('a reconnect is verified only once its tunnel is back', (rig) {
      var checksAtReconnect = 0;
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3))
        ..onRemedy[ConnectionRemedy.reconnect] = () {
          checksAtReconnect = rig.checks;
          rig
            ..supervisor.setTunnelUp(false)
            ..pass();
        };
      bool? healed;
      unawaited(rig.supervisor.repair().then((value) => healed = value));
      rig.run(const Duration(seconds: 12));
      expect(rig.applied.last, ConnectionRemedy.reconnect);
      expect(rig.checks, checksAtReconnect);
      expect(healed, isNull);
      rig
        ..supervisor.setTunnelUp(true)
        ..settle();
      expect(healed, isTrue);
      expect(rig.health.phase, ConnectionPhase.verified);
      expect(rig.health.repairFailed, isFalse);
    });

    _test('a reconnect hidden as its tunnel returns is verified on return', (
      rig,
    ) {
      var checksAtReconnect = 0;
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3))
        ..onRemedy[ConnectionRemedy.reconnect] = () {
          checksAtReconnect = rig.checks;
          rig
            ..supervisor.setTunnelUp(false)
            ..pass();
        };
      bool? healed;
      unawaited(rig.supervisor.repair().then((value) => healed = value));
      rig
        ..run(const Duration(seconds: 12))
        ..supervisor.setVisible(false)
        ..supervisor.setTunnelUp(true)
        ..run(const Duration(seconds: 5));
      expect(rig.checks, checksAtReconnect);
      expect(healed, isNull);
      rig
        ..supervisor.setVisible(true)
        ..settle();
      expect(healed, isTrue);
      expect(rig.health.phase, ConnectionPhase.verified);
    });

    _test('a newer plan drops a check that waited for the tunnel', (rig) {
      var checksAtReconnect = 0;
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3))
        ..onRemedy[ConnectionRemedy.reconnect] = () {
          checksAtReconnect = rig.checks;
          rig
            ..supervisor.setTunnelUp(false)
            ..pass();
        };
      bool? healed;
      bool? switched;
      unawaited(rig.supervisor.repair().then((value) => healed = value));
      rig.run(const Duration(seconds: 12));
      unawaited(
        rig.supervisor.switchServer().then((value) => switched = value),
      );
      rig
        ..settle()
        ..supervisor.setTunnelUp(true)
        ..settle();
      expect(healed, isFalse);
      expect(switched, isTrue);
      expect(rig.checks, checksAtReconnect + 1);
    });

    _test('stopping ends a check that waits for the tunnel', (rig) {
      rig
        ..fail()
        ..connect()
        ..run(const Duration(seconds: 3))
        ..onRemedy[ConnectionRemedy.reconnect] = () {
          rig.supervisor.setTunnelUp(false);
        };
      bool? healed;
      unawaited(rig.supervisor.repair().then((value) => healed = value));
      rig.run(const Duration(seconds: 1));
      expect(healed, isNull);
      rig
        ..supervisor.setRunning(false)
        ..settle();
      expect(healed, isFalse);
      expect(rig.health, ConnectionHealth.idle);
      rig
        ..pass()
        ..connect()
        ..supervisor.setTunnelUp(true)
        ..settle();
      expect(rig.health.phase, ConnectionPhase.verified);
    });
  });

  test('a verify run leaves the full path in place for the path card', () {
    fakeAsync((async) {
      final rig = _Rig(async);
      unawaited(rig.kernel.runPath(scope: PathScope.verify));
      async.flushMicrotasks();
      expect(rig.kernel.path, isNull);
      rig.dispose();
    });
  });
}
