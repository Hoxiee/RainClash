part of '../action.dart';

Future<void> _showSubscriptionDeviceLimit() async {
  if (globalState.navigatorKey.currentContext == null) return;
  final l10n = currentAppLocalizations;
  await dialogs.showAlert(
    title: l10n.tip,
    message: TextSpan(text: l10n.subscriptionDeviceLimit),
  );
}

enum _SetupTaskResult { completed, handoffToCoreRestart, failed }

typedef _SetupInputs = (
  SetupState,
  PatchClashConfig,
  NetworkProps,
  SetupParams,
);

typedef _DesktopTunAttempt = ({
  bool Function() current,
  Future<bool> Function() finish,
});

typedef BuiltProfile = ({
  String yaml,
  String md5,
  ConfigCounts counts,
  bool useSystemHosts,
  SetupBase? base,
  String webDashboardDirectory,
  List<String> dropped,
});

class _RunRequest {
  final bool running;
  final bool initialize;

  /// Adopts a run the Android service has, config and groups alike.
  final bool resume;
  final DateTime? previousStartTime;
  final Object? owner;

  final bool cancelledStart;

  const _RunRequest({
    required this.running,
    required this.initialize,
    required this.resume,
    required this.previousStartTime,
    required this.owner,
    this.cancelledStart = false,
  });
}

@Riverpod(keepAlive: true)
class SetupAction extends _$SetupAction {
  CoreController get _core => ref.read(coreHandlerProvider);
  AppliedUseSystemHosts get _appliedUseSystemHosts =>
      ref.read(appliedUseSystemHostsProvider.notifier);

  Timer? _runtimeTimer;
  final _setupScheduler = SerialTaskScheduler();
  final _listenerScheduler = SerialTaskScheduler();
  _RunRequest? _latestRunRequest;
  _RunRequest? _startingDesktopTun;
  _RunRequest? _tunSetupRun;
  Future<bool>? _desktopTunStart;
  bool _authorizingTun = false;
  DateTime? _heldDesktopTunStartTime;
  DateTime? _startTime;
  bool _sandboxedListener = false;
  _SetupInputs? _appliedInputs;
  var _lastPushDuration = Duration.zero;
  var _pendingForceApply = false;
  var _runIntentRevision = 0;
  int _updateParamsRevision = 0;
  int _profileApplyRevision = 0;
  int _profileApplyTasks = 0;
  bool _profileApplyDebounced = false;
  bool _allowPrivilegePrompt = false;
  int _privilegeIntentRevision = 0;
  int _privilegeSetupEpoch = 0;
  String _appliedWebDashboardDirectory = '';
  DateTime? _lastCoreCrash;

  int get runIntentRevision => _runIntentRevision;

  int get tunPrivilegeIntentRevision => _privilegeIntentRevision;

  int get profileApplyRevision => _profileApplyRevision;

  bool get isProfileApplyPending =>
      ref.mounted && (_profileApplyDebounced || _profileApplyTasks > 0);

  Object? get runIntentOwner => _latestRunRequest?.owner;

  /// The desktop TUN start that has not settled yet, registered before the
  /// Helper is asked, so readiness callers wait for it instead of launching a
  /// second, unprivileged Core.
  Future<bool>? get pendingDesktopTunStart => _desktopTunStart;

  bool get isStartingDesktopTun =>
      system.isDesktop &&
      (_startingDesktopTun != null ||
          ref.read(coreActionProvider.notifier)._restartingDesktopTun);

  bool get _isRunning => _startTime != null && _startTime!.isBeforeNow;

  bool get desktopTunRequested =>
      system.isDesktop &&
      ref.read(patchClashConfigProvider).tun.enable &&
      !ref.read(safeModeProvider) &&
      !ref.read(sandboxProvider);

  int _readUpdateParamsRevision() {
    // A settings change can invalidate this provider before its listener runs.
    ref.read(updateParamsProvider);
    return _updateParamsRevision;
  }

  @override
  void build() {
    ref.onDispose(() {
      _stopRuntimeTicker();
      _profileApplyDebounced = false;
      debouncer.cancel(FunctionTag.applyProfile);
    });
    ref.listen(appVisibleProvider, (_, _) => _syncRuntimeTicker());
    ref.listen(updateParamsProvider, (previous, next) {
      if (previous != next) _updateParamsRevision++;
    });
    ref.listen(
      appSettingProvider.select((state) => state.showTrayTitle),
      (_, _) => _syncRuntimeTicker(),
    );
    // A new Core process starts empty: the snapshot from the previous one
    // must not let a listener start claim the profile is already applied.
    ref.listen(coreStatusProvider, (prev, next) {
      if (prev == CoreStatus.connected && next != CoreStatus.connected) {
        _appliedInputs = null;
        globalState.lastConfigMd5 = null;
      }
    });
  }

  bool get _isTrafficShown =>
      ref.read(appVisibleProvider) ||
      (system.isMacOS &&
          !ref.read(safeModeProvider) &&
          ref.read(appSettingProvider).showTrayTitle);

  SetupParams get _setupParams {
    final selectedMap = ref.read(selectedMapProvider);
    final appSetting = ref.read(appSettingProvider);
    final required = ref.read(providerRequiredAppsProvider);
    final running = ref.read(runningVpnOptionsProvider);
    final applied = running == null || running.excludesRequiredApps(required);
    final policy = ref.read(providerPolicyProvider);
    return SetupParams(
      selectedMap: selectedMap,
      testUrl: ref.read(patchClashConfigProvider).testUrl,
      skipCertVerify: !appSetting.checkCertificate,
      rcx: ref.read(currentRoutingLayerProvider),
      noGlobal: ref
          .read(providerRestrictionsProvider)
          .contains(ProviderRestriction.noGlobal),
      lockGlobal: policy?.lockGlobal,
      lockApps: policy?.lockApps,
      vpnEnabled: system.isAndroid && ref.read(vpnSettingProvider).enable,
      excludedApps: applied ? (required.toList()..sort()) : const [],
      siteLocks: ref.read(activeSiteLocksProvider),
    );
  }

  // The selection reaches the Core through changeProxy, not through an apply.
  SetupParams get _appliedParams =>
      _setupParams.copyWith(selectedMap: const {});

  /// Enabled chains in their order, the provider's after the user's; the
  /// hint is the input `pickMainGroup` takes, which the Core resolves a
  /// chain's default target group with.
  Future<SetupParams> _withChains(SetupParams params, int? profileId) async {
    if (profileId == null) return params;
    final chains = await database.proxyChainsDao.query(profileId).get();
    final provided = await readStoredProviderChains(profileId);
    final off = await preferences.getProviderChainsOff();
    final specs = [
      for (final chain in chains)
        if (chain.enabled) chain.toSpec(),
      for (final (index, chain) in provided.indexed)
        if (!off.contains(providerChainKey(profileId, chain.name)))
          chain.toSpec(providerChainId(index)),
    ];
    if (specs.isEmpty) return params;
    return params.copyWith(
      chains: specs,
      mainGroupHint: ref.read(providerHintsProvider)?.serverGroup,
    );
  }

  /// The config.yaml md5 alone misses chains, which the Core adds to it.
  String _md5WithChains(String md5, SetupParams params) {
    final chains = params.chains;
    if (md5.isEmpty || chains == null) return md5;
    return '$md5${json.encode([chains, params.mainGroupHint])}'.toMd5();
  }

  Future<void> _refreshChainReports({bool onlyMissing = false}) async {
    final reports = ref.read(chainReportsProvider.notifier);
    if (onlyMissing && ref.read(chainReportsProvider) != null) return;
    await reports.refresh();
  }

  Future<bool> fullSetup() async {
    if (!ref.read(initProvider)) return true;
    ref.read(proxiesActionProvider.notifier).cancelDelayTests();
    ref.read(delayDataSourceProvider.notifier).value = {};
    final setupResult = _sandboxSwitched
        ? _restartRunning()
        : applyProfile(force: true);
    ref.read(logsProvider.notifier).value = FixedList(maxLogsLength);
    ref.read(requestsProvider.notifier).value = ConnectionLog(
      maxRequestsLength,
    );
    ref.read(dnsQueriesProvider.notifier).value = FixedList(
      maxDnsQueriesLength,
    );
    ref.read(dnsQueryCountProvider.notifier).value = 0;
    ref.read(requestCountProvider.notifier).value = 0;
    try {
      return await setupResult;
    } catch (e, s) {
      commonPrint.log('fullSetup ===> ${compactError(e)}, $s');
      return false;
    }
  }

  /// A test subscription runs without a listener, so crossing into or out of
  /// one restarts the session rather than only reapplying the profile.
  bool get _sandboxSwitched =>
      ref.read(isStartProvider) &&
      _sandboxedListener != ref.read(sandboxProvider);

  Future<bool> _restartRunning() async {
    await setRunning(false);
    return setRunning(true, initialize: true);
  }

  void _setLocalRunning(bool running) {
    _stopRuntimeTicker();
    if (!running) {
      _startTime = null;
      debouncer.cancel(FunctionTag.applyProfile);
      _profileApplyDebounced = false;
      _pendingForceApply = false;
      _updateRunTime();
      return;
    }

    if (_startTime == null) {
      // The one-minute repeat-crash guard belongs to a run, not the process.
      _lastCoreCrash = null;
    }
    _startTime ??= DateTime.now();
    _updateRunTime();
    _syncRuntimeTicker();
  }

  void _syncRuntimeTicker() {
    if (_startTime == null || !_isTrafficShown) {
      _stopRuntimeTicker();
      return;
    }
    if (_runtimeTimer != null) {
      return;
    }
    _refreshRunningState();
    _runtimeTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _refreshRunningState(),
    );
  }

  void _stopRuntimeTicker() {
    _runtimeTimer?.cancel();
    _runtimeTimer = null;
  }

  void _refreshRunningState() {
    _updateRunTime();
    unawaited(ref.read(commonActionProvider.notifier).updateTraffic());
  }

  void _updateRunTime() {
    final startTime = _startTime;
    ref.read(runTimeProvider.notifier).value = startTime == null
        ? null
        : DateTime.now().millisecondsSinceEpoch -
              startTime.millisecondsSinceEpoch;
  }

  @protected
  Future<DateTime?> serviceStartTime() async => readNativeRunTime();

  @protected
  Future<DateTime?> readNativeRunTime() async => service?.getRunTime();

  Future<bool> restoreRunningState() async {
    final revision = _runIntentRevision;
    final startedAt = await readNativeRunTime();
    if (!ref.mounted || revision != _runIntentRevision || startedAt == null) {
      return false;
    }
    final options =
        ref.read(runningVpnOptionsProvider) ??
        await ref.read(vpnOptionsProvider.future);
    if (!ref.mounted || revision != _runIntentRevision) return false;
    _startTime = startedAt;
    ref.read(runningVpnOptionsProvider.notifier).value = options;
    _setLocalRunning(true);
    return true;
  }

  @protected
  Duration get coreCrashBackoff => const Duration(seconds: 2);

  @protected
  DateTime coreCrashTime() => DateTime.now();

  /// Restarts a run whose desktop Core died. A failed restart, or a second
  /// crash within a minute, stops the run instead so the system proxy does
  /// not keep pointing at a dead port. The kill switch stays armed: its block
  /// is what holds traffic meanwhile. A user stop, or a stop and new start,
  /// changes the run's start time and ends the recovery.
  Future<void> recoverFromCoreCrash() async {
    final startedAt = _startTime;
    if (startedAt == null || !ref.read(isStartProvider)) return;
    final now = coreCrashTime();
    final previous = _lastCoreCrash;
    _lastCoreCrash = now;
    bool sameRun() => ref.mounted && _startTime == startedAt;
    if (previous == null ||
        now.difference(previous) >= const Duration(minutes: 1)) {
      await Future<void>.delayed(coreCrashBackoff);
      if (!sameRun()) return;
      try {
        final restarted = await ref
            .read(coreActionProvider.notifier)
            .restartCore(silence: true);
        if (restarted) return;
      } catch (error) {
        commonPrint.log(
          'Core crash recovery failed: ${compactError(error)}',
          logLevel: LogLevel.warning,
        );
      }
      if (!sameRun()) return;
    }
    try {
      await setRunning(false, silence: true);
    } catch (error) {
      commonPrint.log(
        'Stopping the run after a Core crash: ${compactError(error)}',
        logLevel: LogLevel.info,
      );
    }
    if (ref.mounted) showCoreCrashStopped();
  }

  @protected
  void showCoreCrashStopped() {
    final l = currentAppLocalizations;
    unawaited(
      dialogs.showAlert(
        title: l.coreCrashStoppedTitle,
        message: TextSpan(text: l.coreCrashStoppedBody),
      ),
    );
  }

  Future<void> initStatus({bool autoRun = true}) async {
    if (!globalState.needInitStatus) {
      return;
    }
    final revision = _runIntentRevision;
    final startedAt = await serviceStartTime();
    if (!ref.mounted || revision != _runIntentRevision) return;
    _startTime = startedAt;
    if (_isRunning) {
      if (_deviceLimitBlocksStart()) {
        await setRunning(false, silence: true);
        return;
      }
      final md5 = await preferences.getAppliedConfigMd5();
      if (!ref.mounted || revision != _runIntentRevision) return;
      globalState.lastConfigMd5 = md5;
      await _run(true, initialize: true, resume: true);
    } else if (autoRun && ref.read(appSettingProvider).autoRun) {
      await setRunning(true, initialize: true);
    } else {
      await globalState.safeRun(() => applyProfile(force: true));
    }
  }

  Future<bool> setRunning(
    bool running, {
    bool initialize = false,
    bool silence = false,
    Object? owner,
    bool allowPrompt = false,
  }) {
    if (running && _deviceLimitBlocksStart(silence: silence)) {
      return Future.value(false);
    }
    if (running && !initialize && !ref.read(initProvider)) {
      return Future.value(true);
    }
    return _run(
      running,
      initialize: running && initialize,
      silence: silence,
      owner: owner,
      allowPrompt: allowPrompt,
    );
  }

  bool _deviceLimitBlocksStart({bool silence = false}) {
    final profile = ref.read(currentProfileProvider) ?? recoverMissingProfile();
    if (profile?.deviceLimitReached != true) return false;
    if (!silence) unawaited(_showSubscriptionDeviceLimit());
    return true;
  }

  Future<void> _syncDeviceLimitForAndroid() async {
    if (!system.isAndroid) return;
    final state = ref.read(sharedStateProvider);
    await preferences.saveShareState(state);
    if (!ref.mounted) return;
    await service?.syncState(ref.read(sharedStateProvider).needSyncSharedState);
  }

  Future<bool> _run(
    bool running, {
    required bool initialize,
    bool resume = false,
    bool allowPrompt = false,
    bool silence = false,
    Object? owner,
    bool fromTunDialog = false,
  }) {
    _runIntentRevision++;
    ref.read(desktopTunNoticesProvider.notifier).beginIntent();
    final pendingTun = !running && isStartingDesktopTun;
    final wasStartingDesktopTun = _startingDesktopTun != null;
    final replaceListeners = _startTime != null || wasStartingDesktopTun;
    _startingDesktopTun = null;
    _tunSetupRun = null;
    var cancelledStart = false;
    Future<void>? stoppingCore;
    if (running) {
      _allowPrivilegePrompt |= allowPrompt;
    } else {
      _heldDesktopTunStartTime = null;
      _privilegeIntentRevision++;
      _allowPrivilegePrompt = false;
      _core.revokePrivilegePrompt();
      ref.read(tunPrivilegeSetupProvider.notifier).clear();
      final status = ref.read(coreStatusProvider);
      if (system.isDesktop &&
          (status == CoreStatus.connecting ||
              (pendingTun && status == CoreStatus.connected))) {
        cancelledStart = true;
        stoppingCore = _cancelDesktopCore();
      } else if (pendingTun && status == CoreStatus.disconnected) {
        cancelledStart = true;
      }
    }
    final request = _RunRequest(
      running: running,
      initialize: initialize,
      resume: resume,
      previousStartTime: _startTime,
      owner: owner,
      cancelledStart: cancelledStart,
    );
    _latestRunRequest = request;
    if (request.initialize) {
      globalState.needInitStatus = false;
    }
    if (running && !request.resume && desktopTunRequested) {
      _startingDesktopTun = request;
      _holdDesktopTun();
      final start = _startDesktopTun(
        request,
        replaceListeners: replaceListeners,
        fromTunDialog: fromTunDialog,
      );
      _desktopTunStart = start;
      return start.whenComplete(() {
        if (identical(_desktopTunStart, start)) _desktopTunStart = null;
      });
    }
    _setLocalRunning(running);
    return running
        ? _start(request, silence: silence)
        : _stop(request, stoppingCore: stoppingCore);
  }

  void _holdDesktopTun() {
    _heldDesktopTunStartTime ??= _startTime;
    _setLocalRunning(false);
    ref.read(tunAppliedProvider.notifier).value = false;
  }

  void _clearDesktopTun() {
    _heldDesktopTunStartTime = null;
    _setLocalRunning(false);
    ref.read(tunAppliedProvider.notifier).value = false;
    ref.read(runningVpnOptionsProvider.notifier).value = null;
  }

  Future<bool> _startDesktopTun(
    _RunRequest request, {
    required bool replaceListeners,
    required bool fromTunDialog,
  }) async {
    final coreAction = ref.read(coreActionProvider.notifier);
    final notices = ref.read(desktopTunNoticesProvider.notifier);
    var noticeRevision = notices.intentRevision;
    final privilegeRevision = _privilegeIntentRevision;
    var launchRevision = coreAction._launchRevision;
    bool current() =>
        _isCurrent(request) &&
        desktopTunRequested &&
        privilegeRevision == _privilegeIntentRevision &&
        launchRevision == coreAction._launchRevision;
    try {
      final explicit = _allowPrivilegePrompt;
      final needsPrivilegedCore = !await requestAdmin(true);
      if (!current()) return false;
      bool authorized() =>
          ref.read(authorizedTunEnableProvider) ==
          TunAuthorizationState.authorized;
      final restart =
          needsPrivilegedCore ||
          (authorized() &&
              ref.read(coreStatusProvider) != CoreStatus.connected);
      if (restart) {
        final launch = coreAction._trackStart(
          silence: true,
          allowPrompt: false,
          restart: true,
          reportFailure: false,
        );
        launchRevision = coreAction._launchRevision;
        noticeRevision = notices.intentRevision;
        final launched = await launch;
        if (!current()) return false;
        if (!launched) {
          _clearDesktopTun();
          return false;
        }
      }
      if (!authorized()) {
        _tunSetupRun = request;
        if (fromTunDialog) {
          throw const DesktopPrivilegeException('authorization_required');
        }
        if (replaceListeners) await _stopFailedTun();
        if (_isCurrent(request) && desktopTunRequested) {
          unawaited(_requestPrivilegeSetup(explicit: explicit));
        }
        return false;
      }
      if (!restart && replaceListeners) {
        final stopped = await _listenerScheduler.run(() async {
          if (!current()) return true;
          return setCoreRunning(false);
        });
        if (!stopped) throw _unanswered(CoreMethod.stopListener);
        if (!current()) return false;
      }
      final updateRevision = _readUpdateParamsRevision();
      if (!await applyProfile(
        force: true,
        silence: true,
        suppressErrors: true,
      )) {
        throw const DesktopPrivilegeException('tun_not_ready');
      }
      return await _setupScheduler.run(() async {
        if (!current()) return false;
        await _warnAboutTunnelConflict(current);
        if (!current()) return false;
        await _startCoreRunning(
          request,
          tunAttempt: (
            current: current,
            finish: () => _finishDesktopTun(current, updateRevision),
          ),
        );
        return current();
      });
    } catch (error) {
      if (!current()) return false;
      final stop = _stopFailedTun();
      launchRevision = coreAction._launchRevision;
      await stop;
      if (!current() || isDesktopLaunchCancelled(error)) return false;
      if (fromTunDialog) rethrow;
      notices.failure(error, revision: noticeRevision);
      return false;
    } finally {
      if (identical(_startingDesktopTun, request)) _startingDesktopTun = null;
    }
  }

  Future<bool> _finishDesktopTun(
    bool Function() current,
    int updateRevision,
  ) async {
    Future<bool> confirmTun({bool paused = false}) async {
      while (current()) {
        final revision = _readUpdateParamsRevision();
        if (updateRevision != revision) {
          try {
            await _pushUpdateConfig();
          } catch (_) {
            if (!current()) return false;
            if (revision != _readUpdateParamsRevision()) continue;
            rethrow;
          }
          if (!current()) return false;
          updateRevision = revision;
        }
        final info = paused ? null : await _core.getCoreInfo();
        if (!current()) return false;
        if (updateRevision != _readUpdateParamsRevision()) continue;
        if (!paused && info?.tunActive != true) {
          throw DesktopPrivilegeException(
            'tun_not_ready',
            detail: info?.tunError,
          );
        }
        return true;
      }
      return false;
    }

    if (!await confirmTun() || !current()) return false;
    var appliedPause = (paused: false, fullStop: false);
    ({bool paused, bool fullStop}) readPause() {
      final paused = ref.read(suspendProvider);
      return (
        paused: paused,
        fullStop: paused && ref.read(vpnSettingProvider).onDemandFullStop,
      );
    }

    while (current()) {
      final requestedPause = readPause();
      final resumed = appliedPause.paused && !requestedPause.paused;
      if (requestedPause != appliedPause) {
        final answered = await setOnDemandPause(
          requestedPause.paused,
          fullStop: requestedPause.fullStop,
        );
        if (!current()) return false;
        if (!answered) throw _unanswered(CoreMethod.setOnDemandPaused);
        appliedPause = requestedPause;
        if (appliedPause.paused &&
            ref.read(vpnSettingProvider).onDemandCloseConnections) {
          await _core.closeConnections();
          if (!current()) return false;
        }
      }
      if (resumed || updateRevision != _readUpdateParamsRevision()) {
        if (!await confirmTun(paused: appliedPause.paused) || !current()) {
          return false;
        }
      }
      final options = await ref.read(vpnOptionsProvider.future);
      if (!current()) return false;
      if (appliedPause != readPause() ||
          updateRevision != _readUpdateParamsRevision()) {
        continue;
      }
      ref.read(runningVpnOptionsProvider.notifier).value = options;
      ref.read(tunAppliedProvider.notifier).value = !appliedPause.paused;
      _startTime = _heldDesktopTunStartTime;
      _heldDesktopTunStartTime = null;
      _setLocalRunning(true);
      return true;
    }
    return false;
  }

  Future<void> _stopFailedTun() async {
    _clearDesktopTun();
    await _cancelDesktopCore();
  }

  Future<void> _cancelDesktopCore() async {
    try {
      await ref.read(coreActionProvider.notifier).cancelCoreStart();
    } catch (error) {
      commonPrint.log(
        'Could not stop desktop Core: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
  }

  Future<void> _warnAboutTunnelConflict(bool Function() current) async {
    final reader = ref.read(environmentReaderProvider);
    if (reader == null) return;
    final notices = ref.read(desktopTunNoticesProvider.notifier);
    final noticeRevision = notices.intentRevision;
    try {
      final (info, routes) = await (
        _core.getCoreInfo(),
        reader.readTunnelRoutes(),
      ).wait.timeout(const Duration(seconds: 2));
      if (!current()) return;
      if (routes == null) {
        commonPrint.log('TUN route check: route table unavailable');
        return;
      }
      final conflict = routes.conflict(
        // Only a TUN the Core reports as active is ours; the saved device
        // name may still belong to a foreign tunnel before ours comes up.
        ours: info?.tunActive == true ? info?.tunDevice : null,
        fakeIpRanges: info?.fakeIpRanges ?? defaultFakeIpRanges,
      );
      if (conflict != null) {
        notices.conflict(conflict, revision: noticeRevision);
      }
    } catch (error) {
      commonPrint.log(
        'TUN route check: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
  }

  Future<bool> _start(_RunRequest request, {required bool silence}) async {
    if (request.initialize) {
      var applied = false;
      try {
        applied = await applyProfile(
          force: !request.resume,
          silence: silence,
          suppressErrors: silence,
          preloadInvoke: () => _startCoreRunning(request),
        );
      } catch (_) {
        if (silence) {
          _rollbackRunning(request);
          if (request.previousStartTime == null && _isCurrent(request)) {
            await setRunning(false, silence: true, owner: request.owner);
          }
          rethrow;
        }
        applied = false;
      }
      if (!applied && _isCurrent(request)) {
        if (silence && request.previousStartTime != null) {
          _rollbackRunning(request);
        } else if (silence) {
          await setRunning(false, silence: true, owner: request.owner);
        } else {
          await globalState.safeRun(
            () => setRunning(false, owner: request.owner),
          );
        }
      }
      return applied;
    }

    try {
      await _startCoreRunning(request);
    } catch (_) {
      _rollbackRunning(request);
      rethrow;
    }
    final applied = await inputsApplied();
    if (_isCurrent(request) && !applied) {
      applyProfileDebounce(force: true, silence: true);
    }
    return true;
  }

  Future<void> _startCoreRunning(
    _RunRequest request, {
    _DesktopTunAttempt? tunAttempt,
  }) async {
    if (!await _setCoreRunning(request, tunAttempt: tunAttempt) &&
        _isCurrent(request)) {
      throw _unanswered(CoreMethod.startListener);
    }
  }

  Future<bool> _stop(_RunRequest request, {Future<void>? stoppingCore}) async {
    final bool answered;
    try {
      answered = await _setCoreRunning(request);
      if (stoppingCore != null) await stoppingCore;
    } catch (_) {
      _rollbackRunning(request);
      rethrow;
    }
    if (!_isCurrent(request)) {
      return true;
    }
    ref.read(onDemandOverrideProvider.notifier).clear();
    resetCoreTraffic();
    ref.read(trafficsProvider.notifier).clear();
    ref.read(totalTrafficProvider.notifier).value = const Traffic();
    // A silent Core is gone or hung; running again would proxy traffic to it.
    if (!answered) {
      throw _unanswered(CoreMethod.stopListener);
    }
    return true;
  }

  Future<bool> _setCoreRunning(
    _RunRequest request, {
    _DesktopTunAttempt? tunAttempt,
  }) {
    if (!request.running && request.cancelledStart) {
      ref.read(tunAppliedProvider.notifier).value = false;
      ref.read(runningVpnOptionsProvider.notifier).value = null;
      return Future.value(true);
    }
    return _listenerScheduler.run(() async {
      if (!_isCurrent(request)) {
        return true;
      }
      if (ref.read(safeModeProvider)) {
        return true;
      }
      if (request.resume) {
        if (ref.read(providerRequiredAppsProvider).isNotEmpty) {
          throw MessageException(
            currentAppLocalizations.providerPolicyRestartRequired,
          );
        }
        final options = await ref.read(vpnOptionsProvider.future);
        if (ref.mounted && _isCurrent(request)) {
          ref.read(runningVpnOptionsProvider.notifier).value = options;
        }
        if (system.isAndroid) service?.adoptRunning();
        return true;
      }
      return _setListening(request, tunAttempt: tunAttempt);
    });
  }

  Future<bool> _setListening(
    _RunRequest request, {
    _DesktopTunAttempt? tunAttempt,
  }) async {
    bool current() => _isCurrent(request) && (tunAttempt?.current() ?? true);
    final running = request.running;
    await ref.read(vpnOptionsProvider.future);
    if (!current()) return true;
    if (running && _deviceLimitBlocksStart()) {
      throw const SubscriptionException(SubscriptionFailure.deviceLimit);
    }
    final answered = await setCoreRunning(running);
    if (!current()) return true;
    if (answered && tunAttempt != null) return tunAttempt.finish();
    // The service starts from the options synced up to now, not from those
    // read before the start: anything that settled meanwhile is not a change.
    final started = running && answered
        ? await ref.read(vpnOptionsProvider.future)
        : null;
    if (!current()) return true;
    ref.read(runningVpnOptionsProvider.notifier).value = started;
    if (!running && ref.mounted) {
      ref.read(tunAppliedProvider.notifier).value = false;
    }
    if (running && answered && !system.isAndroid && ref.read(suspendProvider)) {
      final vpn = ref.read(vpnSettingProvider);
      final paused = await setOnDemandPause(
        true,
        fullStop: vpn.onDemandFullStop,
      );
      if (!paused) throw _unanswered(CoreMethod.setOnDemandPaused);
      if (!current()) return true;
      if (vpn.onDemandCloseConnections) await _core.closeConnections();
    }
    return answered;
  }

  Future<bool> _syncTunApplied({Object? failure}) async {
    if (!system.isDesktop ||
        ref.read(safeModeProvider) ||
        _startingDesktopTun != null) {
      return true;
    }
    final coreAction = ref.read(coreActionProvider.notifier);
    final launchRevision = coreAction._launchRevision;
    final runRevision = _runIntentRevision;
    final privilegeRevision = _privilegeIntentRevision;
    final notices = ref.read(desktopTunNoticesProvider.notifier);
    final noticeRevision = notices.intentRevision;
    final info = await _core.getCoreInfo();
    bool current(int launch) =>
        ref.mounted &&
        runRevision == _runIntentRevision &&
        privilegeRevision == _privilegeIntentRevision &&
        launch == coreAction._launchRevision;
    if (!current(launchRevision)) return false;
    ref.read(tunAppliedProvider.notifier).value = info?.tunActive ?? false;
    if (ref.read(isStartProvider) &&
        !ref.read(suspendProvider) &&
        _effectivePatchConfig(ref.read(patchClashConfigProvider)).tun.enable &&
        info?.tunActive != true) {
      final stop = _stopFailedTun();
      final stopRevision = coreAction._launchRevision;
      await stop;
      if (current(stopRevision)) {
        notices.failure(
          failure ??
              DesktopPrivilegeException(
                'tun_not_ready',
                detail: info?.tunError,
              ),
          revision: noticeRevision,
        );
      }
      return false;
    }
    return true;
  }

  CoreMethodException _unanswered(CoreMethod method) => CoreMethodException(
    code: 'no_response',
    message: 'Core did not answer ${method.name}',
  );

  void syncSuspend() {
    debouncer.call(FunctionTag.suspend, () {
      return _listenerScheduler.run(() async {
        if (!ref.read(isStartProvider) || ref.read(safeModeProvider)) {
          return;
        }
        if (system.isAndroid) return;
        final paused = ref.read(suspendProvider);
        final runRevision = _runIntentRevision;
        final coreAction = ref.read(coreActionProvider.notifier);
        final launchRevision = coreAction._launchRevision;
        bool current() =>
            ref.mounted &&
            runRevision == _runIntentRevision &&
            launchRevision == coreAction._launchRevision &&
            paused == ref.read(suspendProvider);
        if (!paused && desktopTunRequested && !ref.read(tunAppliedProvider)) {
          await _warnAboutTunnelConflict(current);
          if (!current()) return;
        }
        final vpn = ref.read(vpnSettingProvider);
        final answered = await setOnDemandPause(
          paused,
          fullStop: vpn.onDemandFullStop,
        );
        if (!current()) return;
        if (!answered) throw _unanswered(CoreMethod.setOnDemandPaused);
        if (paused && vpn.onDemandCloseConnections) {
          await _core.closeConnections();
          if (!current()) return;
        }
        await _syncTunApplied();
      });
    });
  }

  Future<void> restartVpn() async {
    if (!ref.read(isStartProvider)) {
      return;
    }
    await setRunning(false);
    await setRunning(true);
  }

  void _rollbackRunning(_RunRequest request) {
    if (!_isCurrent(request)) {
      return;
    }
    _startTime = request.previousStartTime;
    _setLocalRunning(_startTime != null);
  }

  bool _isCurrent(_RunRequest request) =>
      ref.mounted && identical(_latestRunRequest, request);

  Future<void> updateConfigDebounce() async {
    debouncer.call(FunctionTag.updateConfig, updateConfig);
  }

  @protected
  Future<bool> setCoreRunning(bool running) async {
    if (running && ref.read(sandboxProvider)) {
      return _sandboxedListener = true;
    }
    if (!running && _sandboxedListener) {
      _sandboxedListener = false;
      return true;
    }
    return running ? _core.startListener() : _core.stopListener();
  }

  @protected
  Future<bool> setOnDemandPause(bool paused, {required bool fullStop}) =>
      _core.setOnDemandPaused(paused, fullStop: fullStop);

  @protected
  void resetCoreTraffic() {
    _core.resetTraffic();
  }

  @visibleForTesting
  Future<void> updateConfig() async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) return;
    if (_startingDesktopTun != null) return;
    await globalState.safeRun(() async {
      final shouldContinueSetup = await requestAdmin(
        ref.read(patchClashConfigProvider).tun.enable,
      );
      if (!shouldContinueSetup) {
        await _restartCoreAfterAuthorization();
        return;
      }
      // Read after the prompt and inside the scheduler.
      await _setupScheduler.run(() async {
        if (!ref.mounted ||
            _startingDesktopTun != null ||
            ref.read(coreStatusProvider) != CoreStatus.connected) {
          return;
        }
        await _pushUpdateConfig();
        await _syncTunApplied();
      });
    });
  }

  Future<void> _pushUpdateConfig() async {
    final patchConfig = ref.read(patchClashConfigProvider);
    final networkSetting = ref.read(networkSettingProvider);
    final message = await _core.updateConfig(
      _effectivePatchConfig(patchConfig).toUpdateParams(
        authentication: networkSetting.authentication.credentials,
        skipCertVerify: !ref.read(appSettingProvider).checkCertificate,
      ),
    );
    if (message.isNotEmpty) throw MessageException(message);
  }

  @protected
  Duration get minApplyDebounce => const Duration(seconds: 2);

  /// A push held up by a rule-set download or a Core timeout says little
  /// about the load, yet would hold back every apply after it.
  @protected
  Duration get maxApplyDebounce => const Duration(seconds: 10);
  Future<bool> prepareWebDashboard() async {
    if (ref.read(safeModeProvider) ||
        ref.read(coreStatusProvider) != CoreStatus.connected ||
        ref.read(currentProfileIdProvider) == null) {
      return false;
    }
    final directory = await webDashboardServedDirectory(
      await appPath.homeDirPath,
    );
    if (directory.isEmpty) return false;
    if (_appliedInputs != null && _appliedWebDashboardDirectory == directory) {
      return true;
    }
    return applyProfile(silence: true);
  }

  Future<void> syncWebDashboardAccess() async {
    if (!ref.mounted || ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    final message = await _setupScheduler.run(() async {
      if (!ref.mounted ||
          ref.read(coreStatusProvider) != CoreStatus.connected) {
        return '';
      }
      return _core.updateConfig(
        _effectivePatchConfig(
          ref.read(patchClashConfigProvider),
        ).toUpdateParams(
          authentication: ref
              .read(networkSettingProvider)
              .authentication
              .credentials,
          skipCertVerify: !ref.read(appSettingProvider).checkCertificate,
        ),
      );
    });
    if (message.isNotEmpty) {
      throw const WebDashboardException(WebDashboardFailure.apply);
    }
  }

  void applyProfileDebounce({bool silence = false, bool force = false}) {
    _profileApplyRevision++;
    _profileApplyDebounced = true;
    _pendingForceApply |= force;
    debouncer.call(
      FunctionTag.applyProfile,
      (silence) {
        final force = _pendingForceApply;
        _profileApplyDebounced = false;
        _pendingForceApply = false;
        applyProfile(silence: silence, force: force);
      },
      args: [silence],
      duration: Duration(
        microseconds: _lastPushDuration.inMicroseconds.clamp(
          minApplyDebounce.inMicroseconds,
          maxApplyDebounce.inMicroseconds,
        ),
      ),
    );
  }

  /// A mode the user picks wins over a scenario's until they pick Auto.
  void changeMode(Mode mode) {
    if (!ref.read(availableModesProvider).contains(mode)) return;
    if (ref.read(rcxStatusStateProvider)?.autoMode ?? false) {
      unawaited(
        ref.read(rcxRoutingActionProvider.notifier).setManualMode(true),
      );
    }
    ref
        .read(patchClashConfigProvider.notifier)
        .update((state) => state.copyWith(mode: mode));
    if (mode == Mode.global) {
      ref
          .read(proxiesActionProvider.notifier)
          .updateCurrentGroupName(GroupName.GLOBAL.name);
    }
  }

  /// For leaving an editor: a profile whose inputs match the config the Core
  /// already runs is not rebuilt, which on a large profile takes a while.
  void autoApplyProfile() {
    runAfterFrame(() async {
      if (!await inputsApplied()) {
        await applyProfile();
      }
    });
  }

  void applyIfGlobalRulesUsed() {
    final profile = ref.read(currentProfileProvider);
    if (profile == null ||
        profile.type == ProfileType.custom ||
        profile.extendType != ExtendType.standard) {
      return;
    }
    applyProfileDebounce(silence: true);
  }

  /// Whether the Core runs what the current profile and settings make now.
  Future<bool> inputsApplied() async {
    final applied = _appliedInputs;
    if (applied == null) {
      return false;
    }
    final profileId = ref.read(currentProfileIdProvider);
    final SetupState setupState;
    try {
      setupState = await ref.read(setupStateProvider(profileId).future);
    } catch (_) {
      return false;
    }
    final SetupParams params;
    try {
      params = await _withChains(_appliedParams, profileId);
    } catch (_) {
      return false;
    }
    return applied ==
        (
          setupState,
          _effectivePatchConfig(ref.read(patchClashConfigProvider)),
          ref.read(networkSettingProvider),
          params,
        );
  }

  // False means building the profile, the config write, or the Core setup
  // step failed; a profile that fails to build is still pushed to the Core
  // as the empty config so it never keeps serving the previous one.
  // authorizeCore failures still throw.
  Future<bool> applyProfile({
    bool silence = false,
    bool suppressErrors = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    final result = await _runSetup(
      force: force,
      silence: silence,
      suppressErrors: suppressErrors,
      preloadInvoke: preloadInvoke,
    );
    return result != _SetupTaskResult.failed;
  }

  Future<_SetupTaskResult> _runSetup({
    bool silence = false,
    bool suppressErrors = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    _profileApplyRevision++;
    _profileApplyTasks++;
    try {
      final result = await _setupScheduler.run(() {
        return _setupConfig(
          force: force,
          silence: silence,
          suppressErrors: suppressErrors,
          preloadInvoke: preloadInvoke,
          onUpdated: () async {
            await ref.read(proxiesActionProvider.notifier).updateGroups();
            await ref.read(providersProvider.notifier).syncProviders();
          },
        );
      });
      if (result != _SetupTaskResult.handoffToCoreRestart) {
        return result;
      }
      // Release the current serial task before restartCore reapplies the profile.
      final restarted = await _restartCoreAfterAuthorization(
        silence: suppressErrors,
      );
      return restarted ? _SetupTaskResult.completed : _SetupTaskResult.failed;
    } finally {
      _profileApplyTasks--;
    }
  }

  Future<bool> _restartCoreAfterAuthorization({bool silence = false}) async {
    try {
      return await ref
          .read(coreActionProvider.notifier)
          .restartCore(silence: silence);
    } catch (_) {
      ref.read(authorizedTunEnableProvider.notifier).value =
          TunAuthorizationState.none;
      rethrow;
    }
  }

  /// With a base, [BuiltProfile.yaml] is only the overlay the Core applies.
  Future<BuiltProfile> getProfile({
    required SetupState setupState,
    required PatchClashConfig patchConfig,
  }) async {
    final profileId = setupState.profileId;
    if (profileId == null) {
      return (
        yaml: '',
        md5: '',
        counts: configCountsOf(const {}),
        useSystemHosts: true,
        base: null,
        webDashboardDirectory: '',
        dropped: const <String>[],
      );
    }
    final defaultUA = globalState.packageInfo.ua;
    final networkSetting = ref.read(
      networkSettingProvider.select(
        (state) => (
          appendSystemDns: state.appendSystemDns,
          bypassPrivateRoute: state.bypassPrivateRoute,
          blockBrowserDoh: state.blockBrowserDoh,
          authentication: state.authentication,
        ),
      ),
    );
    final appendSystemDns = networkSetting.appendSystemDns;
    final isCustom = setupState.profileType == ProfileType.custom;
    final scriptContent =
        !isCustom && setupState.extendType == ExtendType.script
        ? await setupState.script?.content
        : null;
    final hasScript = scriptContent?.isNotEmpty == true;
    final profileBase = !isCustom && !hasScript
        ? await _core.getProfileBase(profileId)
        : null;
    final matchTarget = setupState.matchTarget?.trim();
    final matchOverride = matchTarget?.isNotEmpty == true ? matchTarget : null;
    Map<String, dynamic> rawConfig = isCustom
        ? {
            'proxies': appProxiesPayload(
              setupState.appProxies,
              dialers: setupState.proxyDialers,
              groups: setupState.proxyGroups,
            ),
          }
        : profileBase?.base.config ?? await _core.getConfig(profileId);
    final proxyGroups = isCustom ? setupState.proxyGroups : <ProxyGroup>[];
    final rules = isCustom ? setupState.rules : <Rule>[];
    if (hasScript) {
      rawConfig = await handleEvaluate(scriptContent!, rawConfig);
    }
    if (ref.read(sandboxProvider)) {
      rawConfig = withSandboxNodes(
        rawConfig,
        keptNodes: profileBase?.base.proxies ?? 0,
      );
    }
    final directory = await appPath.profilesPath;
    final webDashboardDirectory = await webDashboardServedDirectory(
      await appPath.homeDirPath,
    );
    final injected = await _resolveInjectedProviders(
      setupState,
      proxyGroups: proxyGroups,
      rules: rules,
    );
    final res = await makeRealProfileTask(
      MakeRealProfileState(
        rules: rules,
        proxyGroups: proxyGroups,
        injectedProxyProviders: injected.proxies,
        injectedRuleProviders: injected.rules,
        profilesPath: directory,
        profileId: profileId,
        rawConfig: rawConfig,
        realPatchConfig: patchConfig,
        overrides: setupState.overrides,
        bypassPrivateRoute: networkSetting.bypassPrivateRoute,
        blockBrowserDoh: networkSetting.blockBrowserDoh,
        // Windows multihomed resolution asks every interface's resolver at
        // once, past the TUN routes, unless strict-route blocks the others.
        strictRoute: system.isWindows,
        keepEmptyDnsOverrides: setupState.profileType != ProfileType.custom,
        appendSystemDns: appendSystemDns,
        addedRules: setupState.addedRules,
        defaultUA: defaultUA,
        authentication: networkSetting.authentication.credentials,
        matchTarget:
            matchOverride ??
            (profileBase == null
                ? null
                : lastMatchTarget(profileBase.base.matchRules)),
        addedRulesOnly: setupState.addedRulesOnly,
        safeMode: ref.read(safeModeProvider) || ref.read(sandboxProvider),
        webDashboardDirectory: webDashboardDirectory,
      ),
    );
    if (profileBase == null) {
      return (
        yaml: res.yaml,
        md5: res.md5,
        counts: res.counts,
        useSystemHosts: res.useSystemHosts,
        base: null,
        webDashboardDirectory: webDashboardDirectory,
        dropped: res.dropped,
      );
    }
    final (:base, :path) = profileBase;
    return (
      yaml: res.yaml,
      md5: '${res.md5}${base.digest}${matchOverride ?? ''}'.toMd5(),
      counts: (
        groups: res.counts.groups + base.proxyGroups,
        proxies: res.counts.proxies + base.proxies,
        rules: res.counts.rules + (setupState.addedRulesOnly ? 0 : base.rules),
      ),
      useSystemHosts: res.useSystemHosts,
      base: SetupBase(
        path: path,
        overlay: res.yaml,
        matchTarget: matchOverride,
      ),
      webDashboardDirectory: webDashboardDirectory,
      dropped: res.dropped,
    );
  }

  /// Only what the custom profile actually references is injected, so an
  /// app-level provider costs nothing in the profiles that never name it.
  Future<({Map<String, dynamic> proxies, Map<String, dynamic> rules})>
  _resolveInjectedProviders(
    SetupState setupState, {
    required List<ProxyGroup> proxyGroups,
    required List<Rule> rules,
  }) async {
    final usedProxyProviders = <String>{
      for (final proxyGroup in proxyGroups) ...?proxyGroup.use,
    };
    final usedRuleProviders = <String>{
      for (final rule in rules) ...rule.ruleSets,
      if (setupState.profileType == ProfileType.custom)
        ...setupState.overrides.ruleSets,
    };
    if (usedProxyProviders.isEmpty && usedRuleProviders.isEmpty) {
      return (
        proxies: const <String, dynamic>{},
        rules: const <String, dynamic>{},
      );
    }
    final options = setupState.overrides.proxyProviders;
    final proxies = <String, dynamic>{};
    for (final entry in setupState.profileProviders.entries) {
      if (!usedProxyProviders.contains(entry.key)) {
        continue;
      }
      proxies[entry.key] = {
        'type': 'file',
        'path': await appPath.getProfilePath(entry.value.toString()),
        ...?options[entry.key]?.definition,
      };
    }
    final clashProvidersAction = ref.read(
      clashProvidersActionProvider.notifier,
    );
    final ruleProviders = <String, dynamic>{};
    for (final provider in setupState.clashProviders) {
      if (!usedRuleProviders.contains(provider.label)) {
        continue;
      }
      final prepared = await clashProvidersAction.prepare(provider);
      ruleProviders[prepared.label] = prepared.definition(
        await prepared.corePath,
      );
    }
    return (proxies: proxies, rules: ruleProviders);
  }

  Future<String> getProfileWithId(int profileId) async {
    try {
      final setupState = await ref.read(setupStateProvider(profileId).future);
      final patchClashConfig = ref.read(patchClashConfigProvider);
      final res = await getProfile(
        setupState: setupState,
        patchConfig: patchClashConfig,
      );
      return switch (res.base) {
        final base? => await _core.buildProfile(base),
        null => res.yaml,
      };
    } catch (e) {
      dialogs.showNotifier(
        userFacingErrorMessage(e, currentAppLocalizations),
        level: MessageLevel.error,
      );
    }
    return '';
  }

  PatchClashConfig _effectivePatchConfig(PatchClashConfig patchConfig) {
    if (ref.read(safeModeProvider)) {
      return patchConfig.copyWith(
        tun: patchConfig.tun.copyWith(enable: false),
        externalController: ExternalControllerStatus.close,
      );
    }
    patchConfig = webDashboardEffectiveConfig(
      patchConfig,
      temporarySecret: ref.read(webDashboardAccessProvider).temporarySecret,
      safeMode: false,
    );
    final authorized =
        system.isAndroid ||
        (isPrivilegedCoreOwner(_core.processOwner) &&
            ref.read(authorizedTunEnableProvider) ==
                TunAuthorizationState.authorized);
    if (ref.read(providerSecureNetworkProvider)) {
      patchConfig = withoutLocalProxyPorts(patchConfig);
    }
    return patchConfig.copyWith(
      tun: patchConfig.tun.copyWith(
        enable: patchConfig.tun.enable && authorized,
      ),
      externalController: patchConfig.secret.isEmpty
          ? ExternalControllerStatus.close
          : patchConfig.externalController,
    );
  }

  Future<void> setTunEnabled(bool enabled) async {
    final stopPendingTun =
        !enabled &&
        (_startingDesktopTun != null ||
            ref.read(coreActionProvider.notifier)._restartingDesktopTun);
    _privilegeIntentRevision++;
    ref.read(desktopTunNoticesProvider.notifier).beginIntent();
    _allowPrivilegePrompt = enabled;
    if (!enabled) {
      _tunSetupRun = null;
      _core.revokePrivilegePrompt();
      ref.read(tunPrivilegeSetupProvider.notifier).clear();
      unawaited(
        ref.read(killSwitchHostStateProvider.notifier).disarmOnUserStop(),
      );
    }
    ref
        .read(patchClashConfigProvider.notifier)
        .update((state) => state.copyWith.tun(enable: enabled));
    if (stopPendingTun) {
      await setRunning(false, silence: true, owner: runIntentOwner);
      return;
    }
    if (enabled && ref.read(isStartProvider) && desktopTunRequested) {
      await setRunning(
        true,
        initialize: true,
        allowPrompt: true,
        owner: runIntentOwner,
      );
      return;
    }
    await updateConfig();
  }

  @protected
  Future<DesktopPrivilegeDecision> preparePrivilege({
    required bool tunEnabled,
    required bool allowPrompt,
  }) =>
      _core.preparePrivilege(tunEnabled: tunEnabled, allowPrompt: allowPrompt);

  @visibleForTesting
  Future<bool> requestAdmin(bool enableTun, {bool silence = false}) async {
    if (ref.read(safeModeProvider)) return true;
    if (!enableTun) {
      _allowPrivilegePrompt = false;
      _core.configurePrivilege(tunEnabled: false);
      return true;
    }
    if (system.isAndroid) {
      ref.read(authorizedTunEnableProvider.notifier).value =
          TunAuthorizationState.authorized;
      return true;
    }
    final revision = _runIntentRevision;
    final privilegeRevision = _privilegeIntentRevision;
    final allowPrompt = _allowPrivilegePrompt;
    _allowPrivilegePrompt = false;
    final decision = await preparePrivilege(
      tunEnabled: enableTun,
      allowPrompt: allowPrompt,
    );
    if (!ref.mounted ||
        revision != _runIntentRevision ||
        privilegeRevision != _privilegeIntentRevision) {
      return true;
    }
    final notifier = ref.read(authorizedTunEnableProvider.notifier);
    switch (decision) {
      case DesktopPrivilegeDecision.notRequired:
        return true;
      case DesktopPrivilegeDecision.active:
        ref.read(tunPrivilegeSetupProvider.notifier).clear();
        notifier.value = TunAuthorizationState.authorized;
        return true;
      case DesktopPrivilegeDecision.restartRequired:
        notifier.value = TunAuthorizationState.unauthorized;
        return false;
      case DesktopPrivilegeDecision.authorizationRequired:
        notifier.value = TunAuthorizationState.unauthorized;
        if (_startingDesktopTun == null && !_authorizingTun) {
          unawaited(_requestPrivilegeSetup(explicit: allowPrompt));
        }
        return true;
    }
  }

  @protected
  Future<DesktopPrivilegeSetup> inspectPrivilege() =>
      _core.inspectPrivilege(tunEnabled: true);

  Future<void> _requestPrivilegeSetup({required bool explicit}) async {
    final epoch = _privilegeSetupEpoch;
    final runRevision = _runIntentRevision;
    final privilegeRevision = _privilegeIntentRevision;
    final notices = ref.read(desktopTunNoticesProvider.notifier);
    final noticeRevision = notices.intentRevision;
    bool current() =>
        ref.mounted &&
        epoch == _privilegeSetupEpoch &&
        runRevision == _runIntentRevision &&
        privilegeRevision == _privilegeIntentRevision &&
        noticeRevision == notices.intentRevision &&
        ref.read(patchClashConfigProvider).tun.enable &&
        !isPrivilegedCoreOwner(_core.processOwner);
    final DesktopPrivilegeSetup setup;
    try {
      setup = await inspectPrivilege();
    } catch (error) {
      commonPrint.log(
        'TUN setup inspection failed: $error',
        logLevel: LogLevel.warning,
      );
      if (current() && _tunSetupRun != null) {
        notices.failure(error, revision: noticeRevision);
      }
      return;
    }
    // Several starts inspect at once; a result read before an authorization
    // finished describes the service as it was and would reopen the prompt.
    if (!current()) return;
    switch (setup) {
      case DesktopPrivilegeSetup.install ||
          DesktopPrivilegeSetup.update ||
          DesktopPrivilegeSetup.approval ||
          DesktopPrivilegeSetup.unavailable:
        ref
            .read(tunPrivilegeSetupProvider.notifier)
            .request(setup, explicit: explicit);
      case DesktopPrivilegeSetup.notRequired ||
          DesktopPrivilegeSetup.active ||
          DesktopPrivilegeSetup.ready:
        if (_tunSetupRun != null) {
          notices.failure(
            const DesktopPrivilegeException('authorization_required'),
            revision: noticeRevision,
          );
        }
        break;
    }
  }

  /// Runs what the TUN setup prompt confirmed, installing or updating the
  /// Helper or service, and moves the Core onto it. Returns the failure that
  /// kept TUN off, or null once the privileged Core runs.
  Future<Object?> authorizeTun() async {
    _privilegeSetupEpoch++;
    ref.read(tunPrivilegeSetupProvider.notifier).clear();
    _core.allowPrivilegeInstall();
    final pending = _tunSetupRun;
    final expectedRevision = _runIntentRevision + (pending == null ? 0 : 1);
    _authorizingTun = pending == null;
    try {
      final applied = pending == null
          ? await ref
                .read(coreActionProvider.notifier)
                .restartCore(silence: true, allowPrompt: true)
          : await _run(
              true,
              initialize: true,
              allowPrompt: true,
              owner: pending.owner,
              fromTunDialog: true,
            );
      if (!ref.mounted || expectedRevision != _runIntentRevision || !applied) {
        return const DesktopPrivilegeException('launch_cancelled');
      }
      if (!isPrivilegedCoreOwner(_core.processOwner)) {
        return const DesktopPrivilegeException('authorization_required');
      }
      return null;
    } catch (error) {
      if (!ref.mounted || expectedRevision != _runIntentRevision) {
        return const DesktopPrivilegeException('launch_cancelled');
      }
      return error;
    } finally {
      _authorizingTun = false;
      if (ref.mounted &&
          pending != null &&
          expectedRevision == _runIntentRevision &&
          !ref.read(isStartProvider)) {
        _tunSetupRun = pending;
      }
    }
  }

  /// An empty profile list is left alone: it is the first-run state, and it is
  /// what the profile stream holds before its first emission.
  @visibleForTesting
  Profile? recoverMissingProfile() {
    final profileId = ref.read(currentProfileIdProvider);
    if (profileId == null) return null;
    final profiles = ref.read(profilesProvider);
    if (profiles.isEmpty) return null;
    final fallback = profiles.first;
    commonPrint.log(
      'profile $profileId is missing, falling back to ${fallback.id}',
      logLevel: LogLevel.warning,
    );
    ref.read(currentProfileIdProvider.notifier).value = fallback.id;
    return fallback;
  }

  Future<_SetupTaskResult> _setupConfig({
    bool force = false,
    bool silence = false,
    bool suppressErrors = false,
    Future<void> Function()? preloadInvoke,
    FutureOr Function()? onUpdated,
  }) async {
    var profile = ref.read(currentProfileProvider) ?? recoverMissingProfile();
    Future<_SetupTaskResult> refuseProfile() async {
      if (!silence) {
        unawaited(_showSubscriptionDeviceLimit());
      }
      if (ref.read(currentProfileIdProvider) == profile?.id) {
        if (_isRunning && preloadInvoke == null) {
          await setRunning(false, silence: true);
        }
        await _syncDeviceLimitForAndroid();
      }
      return _SetupTaskResult.failed;
    }

    if (profile?.deviceLimitReached == true) return refuseProfile();
    var limitReached = false;
    Future<Profile?> refreshProfile() async {
      final requested = profile;
      try {
        return await requested?.checkAndUpdateAndCopy(
          validate: (path, key) => _core.validateProfile(path, key),
          defaultUserAgent: globalState.ua,
          decrypt: _core.decryptProfilePayload,
          globalNodes: _core.getProviderGlobalNodes,
        );
      } on SubscriptionUpdateRejected catch (error) {
        if (error.reason != SubscriptionRetryReason.deviceLimitReached) rethrow;
        limitReached = true;
        await ref
            .read(profilesActionProvider.notifier)
            ._recordDeviceLimit(requested!);
        return null;
      }
    }

    final nextProfile = suppressErrors
        ? await refreshProfile()
        : await globalState.safeRun(refreshProfile);
    if (limitReached ||
        ref
                .read(profilesProvider)
                .getProfile(profile?.id)
                ?.deviceLimitReached ==
            true) {
      return refuseProfile();
    }
    if (nextProfile != null) {
      profile = nextProfile;
      final profiles = ref.read(profilesProvider.notifier);
      if (suppressErrors) {
        await profiles.putAndWait(nextProfile);
      } else {
        profiles.put(nextProfile);
      }
    }
    commonPrint.log('setup ===> ${profile?.realLabel}');
    if (_startingDesktopTun != null) _readUpdateParamsRevision();
    final patchConfig = ref.read(patchClashConfigProvider);
    final idleDesktopTun =
        desktopTunRequested &&
        _core.processOwner == CoreProcessOwner.direct &&
        !ref.read(isStartProvider) &&
        !ref.read(appSettingProvider).autoRun &&
        !_allowPrivilegePrompt;
    final shouldContinueSetup =
        _startingDesktopTun != null ||
        idleDesktopTun ||
        await requestAdmin(patchConfig.tun.enable, silence: suppressErrors);
    if (!shouldContinueSetup) {
      return _SetupTaskResult.handoffToCoreRestart;
    }
    final pushWatch = Stopwatch();
    final realPatchConfig = _effectivePatchConfig(patchConfig);
    final networkSetting = ref.read(networkSettingProvider);
    SetupState? setupState;
    var appliedParams = _appliedParams;
    Future<BuiltProfile> buildProfile() async {
      final state = await ref.read(setupStateProvider(profile?.id).future);
      setupState = state;
      appliedParams = await _withChains(appliedParams, profile?.id);
      return getProfile(setupState: state, patchConfig: realPatchConfig);
    }

    final realProfile = suppressErrors
        ? await buildProfile()
        : await globalState.safeRun(buildProfile, title: 'build profile');
    if (realProfile != null && realProfile.dropped.isNotEmpty) {
      commonPrint.log(
        'providers the Core cannot fetch were dropped: '
        '${realProfile.dropped.join(', ')}',
        logLevel: LogLevel.warning,
      );
    }
    final profileFailed = realProfile == null;
    final sourcePath = profile == null || profile.type == ProfileType.custom
        ? ''
        : await appPath.getProfilePath(profile.id.toString());
    RcxUserLayer appliedRouting() => routingLayerFor(
      profile == null
          ? null
          : ref.read(profilesProvider).getProfile(profile.id) ?? profile,
      ref.read(rcxProfilesProvider),
    );
    List<SiteLock> appliedLocks() =>
        ref.read(locksForProfileProvider(profile?.id));
    final setupParams = _setupParams.copyWith(
      rcx: appliedRouting(),
      siteLocks: appliedLocks(),
      base: realProfile?.base,
      policyPath: sourcePath,
      chains: appliedParams.chains,
      mainGroupHint: appliedParams.mainGroupHint,
    );
    final inputs = switch (setupState) {
      final state? when !profileFailed => (
        state,
        realPatchConfig,
        networkSetting,
        appliedParams.copyWith(
          rcx: setupParams.rcx,
          siteLocks: setupParams.siteLocks,
        ),
      ),
      _ => null,
    };
    final yamlString = realProfile?.yaml ?? '';
    final yamlMd5 = _md5WithChains(realProfile?.md5 ?? '', setupParams);
    if (!profileFailed &&
        yamlMd5 == globalState.lastConfigMd5 &&
        !force &&
        _appliedInputs?.$4 == inputs?.$4 &&
        ref.read(providerPolicyProvider) == null) {
      _appliedInputs = inputs;
      globalState.lastConfigCounts = realProfile.counts;
      _appliedUseSystemHosts.value = realProfile.useSystemHosts;
      await preloadInvoke?.call();
      _appliedWebDashboardDirectory = realProfile.webDashboardDirectory;
      await _refreshChainReports(onlyMissing: true);
      return _SetupTaskResult.completed;
    }
    // Go answers a config it rejects by running its built-in default, which
    // has no proxies, so until this push succeeds no applied config is known.
    _appliedInputs = null;
    _appliedWebDashboardDirectory = '';
    globalState.lastConfigMd5 = null;
    globalState.lastConfigCounts = null;
    _appliedUseSystemHosts.value = null;
    if (system.isAndroid) {
      await ref.read(vpnOptionsProvider.future);
      await preferences.saveShareState(ref.read(sharedStateProvider));
      await preferences.saveAppliedConfigMd5(null);
    }
    // Recaptured so _start's catch can roll back after safeRun swallows it.
    (Object, StackTrace)? handoffFailure;
    var setupFailed = false;
    Future<void> pushProfile() async {
      RcxUserLayer? pushedRouting;
      List<SiteLock>? pushedLocks;
      try {
        if (setupParams.base == null) {
          final configFilePath = await appPath.configFilePath;
          await File(configFilePath).writeAsStringAtomically(yamlString);
        }
        final profileId = profile?.id;
        if (profileId != null) {
          await appPath.ensureProviderDirs(profileId);
        }
        final String message;
        pushWatch.start();
        try {
          pushedRouting = appliedRouting();
          pushedLocks = appliedLocks();
          message = await _core.setupConfig(
            params: setupParams.copyWith(
              rcx: pushedRouting,
              siteLocks: pushedLocks,
            ),
            preloadInvoke: preloadInvoke,
          );
        } finally {
          pushWatch.stop();
        }
        if (message.isNotEmpty) {
          globalState.lastConfigCounts = configCountsOf(const {});
          final error = MessageException(
            message.contains('provider app exclusions are not applied')
                ? currentAppLocalizations.providerPolicyRestartRequired
                : message,
          );
          if (desktopTunRequested &&
              ref.read(isStartProvider) &&
              !await _syncTunApplied(failure: error)) {
            setupFailed = true;
            return;
          }
          if (suppressErrors) {
            await onUpdated?.call();
          } else {
            await globalState.safeRun(() => onUpdated?.call());
          }
          throw error;
        }
      } catch (e, s) {
        setupFailed = true;
        if (preloadInvoke != null) {
          handoffFailure = (e, s);
        }
        rethrow;
      }
      if (!await _syncTunApplied()) {
        setupFailed = true;
        return;
      }
      _appliedWebDashboardDirectory = realProfile?.webDashboardDirectory ?? '';
      globalState.lastConfigMd5 = yamlMd5;
      globalState.lastConfigCounts =
          realProfile?.counts ?? configCountsOf(const {});
      _appliedUseSystemHosts.value = realProfile?.useSystemHosts;
      _appliedInputs = switch (inputs) {
        (final state, final patch, final network, final params) => (
          state,
          patch,
          network,
          params.copyWith(rcx: pushedRouting, siteLocks: pushedLocks),
        ),
        null => null,
      };
      if (system.isAndroid) {
        await preferences.saveAppliedConfigMd5(yamlMd5);
      }
      await _refreshChainReports();
      await ref.read(siteLockReportStateProvider.notifier).refresh();
      if (system.isAndroid) ref.invalidate(siteLockRoutesProvider);
      await onUpdated?.call();
    }

    if (suppressErrors) {
      await pushProfile();
    } else {
      await globalState.loadingRun(
        pushProfile,
        silence: true,
        tag: !silence ? LoadingTag.proxies : null,
      );
    }
    _lastPushDuration = pushWatch.elapsed;
    if (handoffFailure != null) {
      Error.throwWithStackTrace(handoffFailure!.$1, handoffFailure!.$2);
    }
    if (setupFailed || profileFailed) {
      return _SetupTaskResult.failed;
    }
    return _SetupTaskResult.completed;
  }
}
