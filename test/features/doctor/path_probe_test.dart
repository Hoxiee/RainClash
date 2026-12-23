import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:rainclash/common/constant.dart';
import 'package:rainclash/core/controller.dart';
import 'package:rainclash/core/interface.dart';
import 'package:rainclash/features/doctor/cause.dart';
import 'package:rainclash/features/doctor/kernel.dart';
import 'package:rainclash/features/doctor/path.dart';
import 'package:rainclash/features/doctor/probes/path.dart';
import 'package:rainclash/features/doctor/probes/scheduler.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/config.dart';
import 'package:rainclash/providers/core.dart';
import 'package:rainclash/providers/route_state.dart';
import 'package:rainclash/providers/routed_probe.dart';
import 'package:riverpod/riverpod.dart';

class _MockCore extends Mock implements CoreHandlerInterface {}

class _NoKernel extends Mock implements DiagnosticKernel {}

class _TestRouteTracker extends RouteTracker {
  _TestRouteTracker(this.initial);

  final RouteState initial;

  @override
  RouteState build() => initial;

  @override
  void attach() {}

  @override
  void detach() {}

  @override
  void resync() {}
}

ProviderContainer _container(_MockCore core) {
  final container = ProviderContainer(
    overrides: [
      patchClashConfigProvider.overrideWithBuild((_, _) => defaultClashConfig),
      coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
      routeTrackerProvider.overrideWith(
        () => _TestRouteTracker(
          const RouteState(
            coreEpoch: 1,
            routeVersion: 1,
            hostEpoch: 1,
            proxied: true,
            synced: true,
            live: true,
          ),
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

Future<StepCheck> _runInternet(ProviderContainer container) {
  final check = container.read(
    Provider((ref) => pathCheck(ref, _NoKernel(), PathStep.internet)!),
  );
  return check.run(ProbeToken());
}

void main() {
  setUpAll(() {
    registerFallbackValue(const ProbeParams(url: '', timeout: 0));
    registerFallbackValue(const OutboundIpParams(timeout: 0));
  });

  test(
    'an HTTP error from the test URL still passes the internet step',
    () async {
      final core = _MockCore();
      when(() => core.probe(any())).thenAnswer(
        (_) async =>
            const ProbeResult(statusCode: 403, coreEpoch: 1, routeVersion: 1),
      );
      when(() => core.outboundIp(any())).thenAnswer((_) async => null);
      final container = _container(core);

      final result = await _runInternet(container);

      expect(result.status, PathStepStatus.pass);
      expect(result.detail, 'HTTP 403');
      expect(
        container
            .read(pathRouteProbeProvider)
            .entryOf(PathTarget.internet)
            .phase,
        ProbePhase.fresh,
      );
    },
  );

  test(
    'a transport error still fails the internet step with its cause',
    () async {
      final core = _MockCore();
      when(() => core.probe(any())).thenAnswer(
        (_) async => const ProbeResult(
          error: 'timeout',
          message: 'dial timed out',
          cause: 'timeout',
          coreEpoch: 1,
          routeVersion: 1,
        ),
      );
      final container = _container(core);

      final result = await _runInternet(container);

      expect(result.status, PathStepStatus.fail);
      expect(result.cause, FailureCause.timeout);
      expect(result.detail, 'dial timed out');
      verifyNever(() => core.outboundIp(any()));
    },
  );

  test('gives the internet probe the shared ten-second timeout', () async {
    final core = _MockCore();
    when(() => core.probe(any())).thenAnswer(
      (_) async =>
          const ProbeResult(statusCode: 204, coreEpoch: 1, routeVersion: 1),
    );
    when(() => core.outboundIp(any())).thenAnswer((_) async => null);
    final container = _container(core);

    await _runInternet(container);

    final params =
        verify(() => core.probe(captureAny())).captured.single as ProbeParams;
    expect(params.timeout, probeTimeoutDuration.inMilliseconds);
  });
}
