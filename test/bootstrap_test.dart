import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:rainclash/bootstrap.dart';
import 'package:rainclash/common/app_update_state.dart';
import 'package:rainclash/common/common.dart';
import 'package:rainclash/core/controller.dart';
import 'package:rainclash/core/desktop/model.dart';
import 'package:rainclash/core/desktop/privilege.dart';
import 'package:rainclash/core/interface.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/doctor/environment/scanner.dart';
import 'package:rainclash/l10n/l10n.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/state.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/app_paths.dart';
import 'helpers/test_profiles.dart';

class _CoreHandler extends Mock implements CoreHandlerInterface {
  final List<bool> launchWithTun = [];
  int privilegeRequests = 0;
  int profileApplies = 0;
  bool _tunEnabled = false;

  @override
  CoreProcessOwner? get processOwner => CoreProcessOwner.direct;

  @override
  void configurePrivilege({
    required bool tunEnabled,
    bool allowPrompt = false,
  }) {
    _tunEnabled = tunEnabled;
  }

  @override
  Future<CoreLifecycleResult> start() async {
    launchWithTun.add(_tunEnabled);
    if (_tunEnabled) {
      throw const DesktopCoreFailure(
        code: 'coreStartFailed',
        phase: DesktopCorePhase.starting,
        revision: 1,
        owner: CoreProcessOwner.helper,
      );
    }
    return const CoreLifecycleResult(
      revision: 1,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  @override
  Future<DesktopPrivilegeDecision> preparePrivilege({
    required bool tunEnabled,
    bool allowPrompt = false,
  }) async {
    privilegeRequests++;
    return DesktopPrivilegeDecision.restartRequired;
  }

  @override
  Future<CoreLifecycleResult> restart() => start();

  @override
  Future<String> setupConfig(SetupParams params) async {
    profileApplies++;
    return '';
  }

  @override
  Future<CoreInfo?> getCoreInfo() async => null;

  @override
  Future<List<ChainReport>> getChainReport() async => [];

  @override
  Future<SiteLockReport?> siteLockStatus({String? profileScope}) async => null;
}

class _CoreAction extends CoreAction {
  @override
  Future<void> initCore() async {}
}

class _ProxiesAction extends ProxiesAction {
  @override
  Future<void> updateGroups() async {}
}

class _Providers extends Providers {
  @override
  Future<void> syncProviders() async {}
}

class _ProfilesAction extends ProfilesAction {
  bool refreshed = false;

  @override
  Future<void> autoUpdateProfiles() async {
    refreshed = true;
  }
}

class _AppUpdateAction extends AppUpdateAction {
  @override
  AppUpdateState build() => const AppUpdateState();

  @override
  Future<bool> restorePendingInstall() async => true;

  @override
  Future<bool> applyAtLaunch() async => false;
}

class _ResourcesAction extends ResourcesAction {
  @override
  Future<void> autoUpdate() async {}
}

class _SystemAction extends SystemAction {
  @override
  Future<void> updateTray() async {}
}

class _LocationPermissions extends LocationPermissions {
  @override
  Future<void> refresh() async {}
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'desktop boot prepares profiles with TUN selected and auto-run off',
    () async {
      final previousOs = system.debugOperatingSystem;
      final previousAttach = globalState.isAttach;
      system.debugOperatingSystem = 'windows';
      globalState.isAttach = false;
      addTearDown(() {
        system.debugOperatingSystem = previousOs;
        globalState.isAttach = previousAttach;
      });
      const windowChannel = MethodChannel('window');
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(windowChannel, (_) async => null);
      addTearDown(
        () => messenger.setMockMethodCallHandler(windowChannel, null),
      );
      SharedPreferences.setMockInitialValues({});
      await preferences.rebind();
      await AppLocalizations.load(const Locale('en'));
      final directory = await Directory.systemTemp.createTemp('bootstrap_test');
      addTearDown(() => directory.delete(recursive: true));
      await useAppPaths(directory);

      final core = _CoreHandler();
      final profiles = _ProfilesAction();
      final container = ProviderContainer.test(
        overrides: [
          appSettingProvider.overrideWithBuild(
            (_, _) => const AppSettingProps(
              acceptedDisclaimerVersion: disclaimerVersion,
              setupCompleted: true,
              autoRun: false,
              silentLaunch: true,
            ),
          ),
          patchClashConfigProvider.overrideWithBuild(
            (_, _) => const PatchClashConfig(tun: Tun(enable: true)),
          ),
          coreHandlerProvider.overrideWithValue(CoreController.scoped(core)),
          coreActionProvider.overrideWith(_CoreAction.new),
          profilesProvider.overrideWith(TestProfiles.new),
          currentProfileProvider.overrideWithValue(null),
          setupStateProvider.overrideWith(
            (_, _) => const SetupState(
              profileId: null,
              profileLastUpdateDate: null,
              profileType: ProfileType.file,
              extendType: ExtendType.standard,
              rules: [],
              proxyGroups: [],
              addedRules: [],
              script: null,
              overrides: ProfileOverrides(),
            ),
          ),
          profilesActionProvider.overrideWith(() => profiles),
          proxiesActionProvider.overrideWith(_ProxiesAction.new),
          providersProvider.overrideWith(_Providers.new),
          appUpdateActionProvider.overrideWith(_AppUpdateAction.new),
          resourcesActionProvider.overrideWith(_ResourcesAction.new),
          systemActionProvider.overrideWith(_SystemAction.new),
          locationPermissionsProvider.overrideWith(_LocationPermissions.new),
          environmentReaderProvider.overrideWithValue(null),
          safeModeProvider.overrideWithValue(false),
          sandboxProvider.overrideWithValue(false),
        ],
      );
      globalState.container = container;

      await bootstrap.attach();

      expect(core.launchWithTun, [false]);
      expect(core.privilegeRequests, 0);
      expect(core.profileApplies, 1);
      expect(profiles.refreshed, isTrue);
      expect(container.read(coreStatusProvider), CoreStatus.connected);
      expect(container.read(runTimeProvider), isNull);
      expect(container.read(patchClashConfigProvider).tun.enable, isTrue);

      final setup = container.read(setupActionProvider.notifier);
      expect(await setup.applyProfile(force: true), isTrue);
      expect(core.launchWithTun, [false]);
      expect(core.privilegeRequests, 0);
      expect(core.profileApplies, 2);
    },
  );
}
