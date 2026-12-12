part of '../action.dart';

@Riverpod(keepAlive: true)
class CoreAction extends _$CoreAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  int _requestedRestartRevision = 0;
  Future<bool>? _restartOperation;
  Future<bool>? _startOperation;
  bool _restartSilence = false;
  bool _restartingDesktopTun = false;
  int _launchRevision = 0;

  @override
  void build() {
    ref.listen(coreStatusProvider, (_, status) {
      if (status != CoreStatus.connected) {
        ref.read(authorizedTunEnableProvider.notifier).value =
            TunAuthorizationState.none;
        ref.read(tunAppliedProvider.notifier).value = false;
      }
    });
  }

  void _configureLaunch({bool allowPrompt = false, bool useTun = true}) {
    _core.configurePrivilege(
      tunEnabled:
          useTun &&
          ref.read(patchClashConfigProvider).tun.enable &&
          !ref.read(safeModeProvider) &&
          !ref.read(sandboxProvider),
      allowPrompt: allowPrompt,
    );
  }

  Future<void> cancelCoreStart() async {
    final revision = ++_launchRevision;
    _core.revokePrivilegePrompt();
    CoreLifecycleResult? result;
    try {
      result = await _core.stop();
    } finally {
      if (ref.mounted &&
          revision == _launchRevision &&
          result?.outcome != CoreLifecycleOutcome.superseded) {
        ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
      }
    }
  }

  Future<void> initCore() async {
    final isInit = await _core.isInit;

    final version = ref.read(versionProvider);
    if (!isInit) {
      final res = await _core.init(version);
      commonPrint.log('init result: $res');
    } else {
      await ref.read(proxiesActionProvider.notifier).updateGroups();
      await ref.read(providersProvider.notifier).syncProviders();
    }
  }

  Future<bool> ensureCoreReady({bool silence = true}) async {
    final pendingTun = ref
        .read(setupActionProvider.notifier)
        .pendingDesktopTunStart;
    if (pendingTun != null) return pendingTun;
    final operation = _restartOperation ?? _startOperation;
    if (operation != null) return operation;
    if (ref.read(coreStatusProvider) == CoreStatus.connected) return true;
    if (ref.read(appSettingProvider).acceptedDisclaimerVersion <
        disclaimerVersion) {
      return false;
    }
    return startCore(silence: silence);
  }

  Future<bool> startCore({bool silence = false, bool allowPrompt = false}) =>
      _trackStart(silence: silence, allowPrompt: allowPrompt);

  Future<bool> startIdleCore({bool silence = true}) => _trackStart(
    silence: silence,
    allowPrompt: false,
    useTun: false,
    reportFailure: !silence,
  );

  Future<bool> _trackStart({
    required bool silence,
    required bool allowPrompt,
    bool restart = false,
    bool reportFailure = true,
    bool useTun = true,
  }) {
    final operation = _startCore(
      silence: silence,
      allowPrompt: allowPrompt,
      restart: restart,
      reportFailure: reportFailure,
      useTun: useTun,
    );
    _startOperation = operation;
    return operation.whenComplete(() {
      if (identical(_startOperation, operation)) _startOperation = null;
    });
  }

  Future<bool> _startCore({
    required bool silence,
    required bool allowPrompt,
    bool restart = false,
    bool reportFailure = true,
    bool useTun = true,
  }) async {
    final revision = ++_launchRevision;
    final notices = ref.read(desktopTunNoticesProvider.notifier);
    final noticeRevision = notices.beginIntent();
    _configureLaunch(allowPrompt: allowPrompt, useTun: useTun);
    ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
    try {
      final result = await (restart ? restartLifecycle() : startLifecycle());
      if (revision != _launchRevision || !ref.mounted) return false;
      return await _applyLifecycleResult(result, launchRevision: revision);
    } catch (error) {
      commonPrint.log('Core start failed: $error', logLevel: LogLevel.warning);
      if (revision != _launchRevision || !ref.mounted) return false;
      _core.revokePrivilegePrompt();
      ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
      if (isDesktopLaunchCancelled(error)) return false;
      if (reportFailure &&
          system.isDesktop &&
          isPrivilegedLaunchFailure(error)) {
        notices.failure(error, revision: noticeRevision);
      } else if (reportFailure && !silence) {
        dialogs.showNotifier(
          userFacingErrorMessage(error, currentAppLocalizations),
          level: MessageLevel.error,
        );
      }
      if (silence) rethrow;
      return false;
    }
  }

  @protected
  Future<CoreLifecycleResult> startLifecycle() {
    return _core.start();
  }

  @protected
  Future<CoreLifecycleResult> restartLifecycle() {
    return _core.restart();
  }

  Future<bool> _applyLifecycleResult(
    CoreLifecycleResult result, {
    bool statusFirst = false,
    required int launchRevision,
  }) async {
    if (!ref.mounted ||
        launchRevision != _launchRevision ||
        result.outcome == CoreLifecycleOutcome.superseded) {
      return false;
    }
    if (statusFirst) {
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await initCore();
    } else {
      await initCore();
      if (!ref.mounted || launchRevision != _launchRevision) return false;
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    }
    if (!ref.mounted || launchRevision != _launchRevision) return false;
    ref
        .read(authorizedTunEnableProvider.notifier)
        .value = system.isAndroid || isPrivilegedCoreOwner(_core.processOwner)
        ? TunAuthorizationState.authorized
        : TunAuthorizationState.none;
    return true;
  }

  Future<void> closeConnection(String id) async {
    await _core.closeConnection(id);
  }

  Future<void> closeConnections() async {
    await _core.closeConnections();
  }

  Future<void> clearDnsCacheOnNetworkChange() async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    try {
      await _core.clearDnsCache();
    } catch (error) {
      commonPrint.log(
        'clearDnsCache error: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  Future<void> requestGc() async {
    await _core.api.releaseMemory();
  }

  Future<void> crash() async {
    await _core.api.debugCrash();
  }

  Future<bool> restartCore({bool silence = false, bool allowPrompt = false}) {
    _configureLaunch(allowPrompt: allowPrompt);
    _restartSilence |= silence;
    _requestedRestartRevision++;
    final activeOperation = _restartOperation;
    if (activeOperation != null) {
      return activeOperation;
    }

    final operation = _runRestartWorker();
    _restartOperation = operation;
    return operation;
  }

  Future<bool> _runRestartWorker() async {
    final launchRevision = ++_launchRevision;
    final notices = ref.read(desktopTunNoticesProvider.notifier);
    final noticeRevision = notices.beginIntent();
    final setupAction = ref.read(setupActionProvider.notifier);
    final runRevision = setupAction.runIntentRevision;
    final restartTun =
        (ref.read(isStartProvider) ||
            setupAction._startingDesktopTun != null) &&
        setupAction.desktopTunRequested;
    _restartingDesktopTun = restartTun;
    if (restartTun) setupAction._holdDesktopTun();
    try {
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
      final result = await restartLifecycle();
      if (!ref.mounted || launchRevision != _launchRevision) return false;
      if (!await _applyLifecycleResult(
        result,
        statusFirst: !restartTun,
        launchRevision: launchRevision,
      )) {
        return false;
      }

      var appliedRevision = 0;
      var applied = true;
      while (appliedRevision < _requestedRestartRevision) {
        if (!ref.mounted || launchRevision != _launchRevision) return false;
        final revision = _requestedRestartRevision;
        if (ref.read(isStartProvider) ||
            (restartTun && runRevision == setupAction.runIntentRevision)) {
          applied = await setupAction.setRunning(
            true,
            initialize: true,
            silence: _restartSilence,
            owner: setupAction.runIntentOwner,
          );
        } else {
          applied = await setupAction.applyProfile(
            force: true,
            silence: _restartSilence,
            suppressErrors: _restartSilence,
          );
        }
        appliedRevision = revision;
      }
      return applied;
    } catch (error) {
      if (!ref.mounted || launchRevision != _launchRevision) return false;
      _core.revokePrivilegePrompt();
      ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
      if (restartTun && runRevision == setupAction.runIntentRevision) {
        setupAction._clearDesktopTun();
      }
      if (isDesktopLaunchCancelled(error)) return false;
      if (system.isDesktop &&
          (restartTun || isPrivilegedLaunchFailure(error)) &&
          !setupAction._authorizingTun) {
        notices.failure(error, revision: noticeRevision);
        if (!_restartSilence) return false;
      }
      rethrow;
    } finally {
      _restartOperation = null;
      _restartSilence = false;
      _restartingDesktopTun = false;
    }
  }
}
