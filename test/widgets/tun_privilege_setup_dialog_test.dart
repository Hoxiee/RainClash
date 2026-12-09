import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:rainclash/common/app_ports.dart';
import 'package:rainclash/core/desktop/macos_helper.dart';
import 'package:rainclash/core/desktop/model.dart';
import 'package:rainclash/core/desktop/privilege.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/doctor/environment/tunnels.dart';
import 'package:rainclash/models/config.dart';
import 'package:rainclash/models/clash_config.dart';
import 'package:rainclash/models/tools.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/ui/ui.dart';
import 'package:rainclash/widgets/tun_privilege_setup_dialog.dart';

import '../helpers/preferences.dart';
import '../helpers/test_app.dart';

class _Window extends Mock implements WindowPort {}

class _FakeSetupAction extends SetupAction {
  final List<Completer<Object?>> authorizations = [];
  int revision = 0;
  @override
  int get runIntentRevision => revision;

  @override
  Future<Object?> authorizeTun() {
    ref.read(tunPrivilegeSetupProvider.notifier).clear();
    revision++;
    final completer = Completer<Object?>();
    authorizations.add(completer);
    return completer.future;
  }

  @override
  Future<bool> setRunning(
    bool running, {
    bool initialize = false,
    bool silence = false,
    Object? owner,
    bool allowPrompt = false,
  }) async {
    revision++;
    if (!running) ref.read(tunPrivilegeSetupProvider.notifier).clear();
    return true;
  }
}

const _bootstrapFailed = DesktopCoreFailure(
  code: 'start_failed',
  phase: DesktopCorePhase.starting,
  revision: 1,
  cause: MacOSHelperException(
    code: 'bootstrapFailed',
    detail: 'The managed Core did not authenticate its bootstrap.',
  ),
);

void main() {
  late _FakeSetupAction setupAction;
  late ProviderContainer container;
  late _Window window;
  WindowPort? previousWindow;

  setUp(() async {
    await mockPreferences();
    window = _Window();
    when(window.show).thenAnswer((_) async {});
    when(window.isVisible).thenAnswer((_) async => true);
    previousWindow = windowPort;
    windowPort = window;
    setupAction = _FakeSetupAction();
    container = ProviderContainer(
      overrides: [
        setupActionProvider.overrideWith(() => setupAction),
        patchClashConfigProvider.overrideWithBuild(
          (_, _) => const PatchClashConfig(tun: Tun(enable: true)),
        ),
        networkSettingProvider.overrideWithBuild(
          (_, _) => const NetworkProps(killSwitch: KillSwitchMode.standard),
        ),
      ],
    );
  });

  tearDown(() {
    windowPort = previousWindow;
    container.dispose();
  });

  Future<void> open(
    WidgetTester tester, {
    DesktopPrivilegeSetup setup = DesktopPrivilegeSetup.install,
    String platform = 'linux',
  }) async {
    if (container.read(tunPrivilegeSetupProvider) != setup) {
      container
          .read(tunPrivilegeSetupProvider.notifier)
          .request(setup, explicit: true);
    }
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          child: Consumer(
            builder: (context, ref, _) => Scaffold(
              body: TextButton(
                onPressed: () => showTunPrivilegeSetup(
                  ref: ref,
                  setup: setup,
                  platform: platform,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  void expectModeUnchanged() {
    expect(container.read(patchClashConfigProvider).tun.enable, isTrue);
    final network = container.read(networkSettingProvider);
    expect(network.systemProxy, isFalse);
    expect(network.killSwitch, KillSwitchMode.standard);
    expect(container.read(runTimeProvider), isNull);
  }

  testWidgets('explains a Linux install before any system prompt', (
    tester,
  ) async {
    await open(tester);
    expect(find.text('Set up TUN'), findsOneWidget);
    expect(
      find.text('The administrator password is needed once for this version'),
      findsOneWidget,
    );
    expect(setupAction.authorizations, isEmpty);
  });

  for (final platform in ['windows', 'linux', 'macos']) {
    testWidgets('a $platform update authorizes without a setup dialog', (
      tester,
    ) async {
      await open(
        tester,
        setup: DesktopPrivilegeSetup.update,
        platform: platform,
      );
      verify(window.show).called(1);
      expect(setupAction.authorizations, hasLength(1));
      expect(find.byType(TunPrivilegeSetupDialog), findsNothing);
      setupAction.authorizations.single.complete(null);
      await tester.pumpAndSettle();
      expect(find.byType(CommonDialog), findsNothing);
    });

    for (final throws in [false, true]) {
      testWidgets('a $platform update failure is visible (throws: $throws)', (
        tester,
      ) async {
        await open(
          tester,
          setup: DesktopPrivilegeSetup.update,
          platform: platform,
        );
        if (throws) {
          setupAction.authorizations.single.completeError(_bootstrapFailed);
        } else {
          setupAction.authorizations.single.complete(_bootstrapFailed);
        }
        await tester.pumpAndSettle();
        expect(find.byType(CommonDialog), findsOneWidget);
        expect(find.byType(TunPrivilegeSetupDialog), findsNothing);
      });
    }

    testWidgets('a cancelled $platform update leaves no alert', (tester) async {
      await open(
        tester,
        setup: DesktopPrivilegeSetup.update,
        platform: platform,
      );
      setupAction.authorizations.single.complete(
        const DesktopPrivilegeException('launch_cancelled'),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CommonDialog), findsNothing);
    });
  }

  testWidgets(
    'a hidden window opens before initial Linux setup asks for input',
    (tester) async {
      final shown = Completer<void>();
      when(window.show).thenAnswer((_) => shown.future);
      await open(tester);
      expect(find.byType(TunPrivilegeSetupDialog), findsNothing);
      shown.complete();
      await tester.pumpAndSettle();
      expect(find.byType(TunPrivilegeSetupDialog), findsOneWidget);
      expect(setupAction.authorizations, isEmpty);
    },
  );

  testWidgets('a superseded prompt does not open when the window is shown', (
    tester,
  ) async {
    final shown = Completer<void>();
    when(window.show).thenAnswer((_) => shown.future);
    await open(tester);
    await setupAction.setRunning(true);
    shown.complete();
    await tester.pumpAndSettle();
    expect(find.byType(CommonDialog), findsNothing);
    expect(setupAction.authorizations, isEmpty);
  });

  testWidgets('a superseded open dialog cannot navigate to settings', (
    tester,
  ) async {
    final prompt = container.read(tunPrivilegeSetupProvider.notifier);
    prompt.request(DesktopPrivilegeSetup.install, explicit: true);
    await open(tester);
    final settings = find.text('Open network settings');
    expect(settings, findsOneWidget);

    prompt.request(DesktopPrivilegeSetup.install, explicit: true);
    await tester.tap(settings);
    await tester.pumpAndSettle();
    expect(container.read(currentPageLabelProvider), PageLabel.dashboard);
    expect(find.byType(TunPrivilegeSetupDialog), findsNothing);
    expect(
      container.read(tunPrivilegeSetupProvider),
      DesktopPrivilegeSetup.install,
    );
  });

  testWidgets(
    'a Windows install offers network settings and the one-time point',
    (tester) async {
      await open(tester, platform: 'windows');
      expect(find.text('Open network settings'), findsOneWidget);
      expect(
        find.text('Windows asks for confirmation once for this version'),
        findsOneWidget,
      );
    },
  );

  testWidgets('confirming locks the dialog until the setup settles', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Set up'));
    await tester.pump();
    expect(setupAction.authorizations, hasLength(1));
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Not now'))
          .onPressed,
      isNull,
    );
    setupAction.authorizations.single.complete(null);
    await tester.pumpAndSettle();
    expect(find.byType(TunPrivilegeSetupDialog), findsNothing);
  });

  testWidgets('a failed setup stays open with its reason and a retry', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Set up'));
    await tester.pump();
    setupAction.authorizations.single.complete(_bootstrapFailed);
    await tester.pumpAndSettle();
    expect(container.read(tunPrivilegeSetupProvider), isNull);
    expect(find.byType(TunPrivilegeSetupDialog), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(
      find.textContaining(
        'The managed Core did not authenticate its bootstrap.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(setupAction.authorizations, hasLength(2));
    setupAction.authorizations.last.complete(null);
    await tester.pumpAndSettle();
  });

  for (final (label, running) in [('Start', true), ('Stop', false)]) {
    testWidgets('a failed setup cannot retry after a newer $label', (
      tester,
    ) async {
      await open(tester);
      await tester.tap(find.text('Set up'));
      await tester.pump();
      setupAction.authorizations.single.complete(_bootstrapFailed);
      await tester.pumpAndSettle();
      expect(find.text('Retry'), findsOneWidget);

      await setupAction.setRunning(running);
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(setupAction.authorizations, hasLength(1));
      expect(find.byType(TunPrivilegeSetupDialog), findsNothing);
    });
  }

  testWidgets('cancelling authorization keeps setup open without an error', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Set up'));
    await tester.pump();
    setupAction.authorizations.single.complete(
      const DesktopPrivilegeException('linux_cancelled'),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TunPrivilegeSetupDialog), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Set up'), findsOneWidget);
  });

  testWidgets('not now quiets the prompt until TUN is asked for again', (
    tester,
  ) async {
    container
        .read(tunPrivilegeSetupProvider.notifier)
        .request(DesktopPrivilegeSetup.install, explicit: false);
    await open(tester);
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    final setup = container.read(tunPrivilegeSetupProvider.notifier);
    expect(container.read(tunPrivilegeSetupProvider), isNull);
    setup.request(DesktopPrivilegeSetup.install, explicit: false);
    expect(container.read(tunPrivilegeSetupProvider), isNull);
    setup.request(DesktopPrivilegeSetup.install, explicit: true);
    expect(
      container.read(tunPrivilegeSetupProvider),
      DesktopPrivilegeSetup.install,
    );
    expect(setupAction.authorizations, isEmpty);
  });

  testWidgets(
    'opening network settings dismisses setup and preserves the mode',
    (tester) async {
      await open(tester);
      await tester.tap(find.text('Open network settings'));
      await tester.pumpAndSettle();
      expect(find.byType(TunPrivilegeSetupDialog), findsNothing);
      expect(container.read(currentPageLabelProvider), PageLabel.tools);
      expect(
        container.read(toolsSessionProvider).path.last.page,
        ToolPage.network,
      );
      expectModeUnchanged();
      expect(setupAction.authorizations, isEmpty);
    },
  );

  testWidgets('an unavailable backend offers no setup', (tester) async {
    await open(tester, setup: DesktopPrivilegeSetup.unavailable);
    expect(find.text('Set up'), findsNothing);
    expect(find.text('Open network settings'), findsOneWidget);
  });

  testWidgets('retains the original failure until the app window is shown', (
    tester,
  ) async {
    var windowVisible = false;
    when(window.isVisible).thenAnswer((_) async => windowVisible);
    final visible = container.read(appVisibleProvider.notifier);
    visible.value = false;
    final notices = container.read(desktopTunNoticesProvider.notifier);
    notices.failure(_bootstrapFailed, revision: notices.intentRevision);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          withStatusManager: true,
          child: DesktopTunNoticeListener(child: SizedBox.shrink()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final reason = find.textContaining(
      'The managed Core did not authenticate its bootstrap.',
    );
    expect(reason, findsNothing);
    expect(
      container.read(desktopTunNoticesProvider).single,
      same(_bootstrapFailed),
    );
    visible.value = true;
    await tester.pumpAndSettle();
    expect(reason, findsNothing);
    expect(
      container.read(desktopTunNoticesProvider).single,
      same(_bootstrapFailed),
    );
    windowVisible = true;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'window',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('onEvent', {'name': 'show'}),
          ),
          null,
        );
    await tester.pumpAndSettle();
    expect(reason, findsOneWidget);
    expect(container.read(desktopTunNoticesProvider), isEmpty);
    await tester.tap(find.text('Open network settings'));
    await tester.pumpAndSettle();
    expect(container.read(currentPageLabelProvider), PageLabel.tools);
    expect(
      container.read(toolsSessionProvider).path.last.page,
      ToolPage.network,
    );
    expectModeUnchanged();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a superseded failure stays hidden when the window opens', (
    tester,
  ) async {
    final visible = container.read(appVisibleProvider.notifier);
    visible.value = false;
    final notices = container.read(desktopTunNoticesProvider.notifier);
    final earlier = notices.beginIntent();
    notices.failure(_bootstrapFailed, revision: earlier);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          withStatusManager: true,
          child: DesktopTunNoticeListener(child: SizedBox.shrink()),
        ),
      ),
    );
    notices.beginIntent();
    notices.failure(_bootstrapFailed, revision: earlier);
    visible.value = true;
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        'The managed Core did not authenticate its bootstrap.',
      ),
      findsNothing,
    );
    expect(container.read(desktopTunNoticesProvider), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a superseded failure action does not navigate away', (
    tester,
  ) async {
    final notices = container.read(desktopTunNoticesProvider.notifier);
    notices.failure(_bootstrapFailed, revision: notices.intentRevision);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          withStatusManager: true,
          child: DesktopTunNoticeListener(child: SizedBox.shrink()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final settings = find.text('Open network settings');
    expect(settings, findsOneWidget);

    notices.beginIntent();
    await tester.tap(settings);
    await tester.pumpAndSettle();
    expect(container.read(currentPageLabelProvider), PageLabel.dashboard);
    expectModeUnchanged();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (reason, route, message) in [
    (TunnelConflictReason.defaultRoute, '0.0.0.0/0', 'default route'),
    (TunnelConflictReason.splitDefault, '128.0.0.0/1', 'split default route'),
    (
      TunnelConflictReason.fakeIpRange,
      '198.18.0.0/16',
      'overlaps the profile’s fake-IP range',
    ),
  ]) {
    testWidgets('shows the interface and ${reason.name} conflict', (
      tester,
    ) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TestApp(
            withStatusManager: true,
            child: DesktopTunNoticeListener(child: SizedBox.shrink()),
          ),
        ),
      );
      final notices = container.read(desktopTunNoticesProvider.notifier);
      notices.conflict(
        TunnelConflict(adapter: 'utun4', reason: reason, route: route),
        revision: notices.intentRevision,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('utun4'), findsOneWidget);
      expect(find.textContaining(route), findsOneWidget);
      expect(find.textContaining(message), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
