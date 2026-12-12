import 'dart:async';
import 'dart:io';

import 'package:path/path.dart';

import 'package:rainclash/common/common.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/models/speed_test.dart';
import 'package:rainclash/subscriptions/metadata/provider_policy.dart';
import 'package:rainclash/subscriptions/protocol/registry.dart';
import 'package:rainclash/subscriptions/transport/transport.dart';

import '../desktop/privilege.dart';
import '../event.dart';
import '../interface.dart';
import '../spill.dart';
import 'core_api.dart';
import 'dto.dart';
import 'errors.dart';
import 'mapping.dart';
import 'rainclash_api.dart';

/// [CoreApi] over rain-core's method protocol.
///
/// The Go core speaks `{id, method, arguments}` rather than Concord's
/// JSON-RPC, so this adapter keeps its wire vocabulary while presenting the
/// typed API Concord reports. The wire-typed DTOs are the seam: when the Rust
/// core answers the same methods, [RpcCoreApi] replaces this class.
final class RainCoreApi implements RainClashCoreApi {
  final CoreInterface _core;
  final _engine = StreamController<EngineStatus>.broadcast();
  bool? _running;
  int _inputSerial = 0;
  int _logOwners = 0;
  bool _logOwned = false;
  int _routeOwners = 0;

  RainCoreApi(this._core);

  @override
  Future<void> dispose() => _engine.close();

  EngineStatus _engineStatus({required bool running}) =>
      EngineStatus(state: running ? EngineState.running : EngineState.created);

  Future<T> _withInput<T>(String path, Future<T> Function(String) read) async {
    if (!isPrivilegedCoreOwner(_core.processOwner)) {
      return read(path);
    }
    final home = await Directory(
      await appPath.homeDirPath,
    ).resolveSymbolicLinks();
    final source = File(path);
    final canonical = await source.resolveSymbolicLinks();
    if (isWithin(home, canonical)) {
      return read(canonical);
    }
    final input = await source.copy(
      '${await appPath.tempFilePath}.${++_inputSerial}',
    );
    try {
      return await read(await input.resolveSymbolicLinks());
    } finally {
      await input.safeDelete();
    }
  }

  Future<String> _overlayText(JsonMap? overlay) async {
    if (overlay == null || overlay.isEmpty) {
      return '';
    }
    return encodeYamlTask(overlay);
  }

  Future<T> _unsupported<T>(String method) => Future.error(
    CoreMethodException(
      code: 'not_implemented',
      message: '$method is not available on rain-core',
    ),
  );

  @override
  Future<void> init({required String home, int? sdkInt}) async {
    final initialized = await _core.init(
      InitParams(homeDir: home, version: sdkInt ?? 0),
    );
    if (!initialized) {
      throw const CoreMethodException(
        code: 'core_error',
        message: 'rain-core refused to initialize',
      );
    }
    _running = false;
  }

  @override
  Future<void> releaseMemory() async {
    await _core.forceGc();
  }

  @override
  Future<CoreStats> stats() async {
    final stats = await _core.getMemoryStats();
    return CoreStats(rss: stats?.rss ?? 0);
  }

  @override
  Future<CapabilitiesInfo> capabilities() {
    return _unsupported('core.capabilities');
  }

  @override
  Future<List<WarningInfo>> lastWarnings() async => const [];

  @override
  Future<void> debugCrash() async {
    await _core.crash();
  }

  @override
  Future<EngineStatus> engineStatus() async {
    return _engineStatus(running: _running ?? await _core.isInit);
  }

  @override
  Stream<EngineStatus> watchEngineStatus() {
    final controller = StreamController<EngineStatus>();
    final buffered = <EngineStatus>[];
    var ready = false;
    StreamSubscription<EngineStatus>? subscription;
    controller.onListen = () {
      subscription = _engine.stream.listen((status) {
        if (ready) {
          controller.add(status);
        } else {
          buffered.add(status);
        }
      }, onError: controller.addError);
      unawaited(
        engineStatus().then(
          (status) {
            if (controller.isClosed) return;
            controller.add(status);
            ready = true;
            for (final event in buffered) {
              controller.add(event);
            }
            buffered.clear();
          },
          onError: (Object error) {
            if (!controller.isClosed) {
              controller.addError(error);
              unawaited(controller.close());
            }
          },
        ),
      );
    };
    controller.onCancel = () => subscription?.cancel();
    return controller.stream;
  }

  @override
  Future<void> startEngine() async {
    if (!await startListener()) {
      throw const CoreMethodException(
        code: 'core_error',
        message: 'rain-core refused to start',
      );
    }
  }

  @override
  Future<void> stopEngine() async {
    if (!await stopListener()) {
      throw const CoreMethodException(
        code: 'core_error',
        message: 'rain-core refused to stop',
      );
    }
  }

  @override
  Future<List<WarningInfo>> applyConfig({
    String? profilePath,
    JsonMap? overlay,
    Map<String, String> selection = const {},
    required CoreOptionsArg options,
    JsonMap? host,
  }) async {
    if (host != null || options.delayTestTimeout != 0 || options.mitmCapture) {
      throw const CoreMethodException(
        code: 'not_implemented',
        message: 'rain-core does not map Concord host/apply options',
      );
    }
    Future<String> apply([String? path]) async {
      return _core.setupConfig(
        SetupParams(
          selectedMap: selection,
          testUrl: options.testUrl,
          skipCertVerify: options.skipCertVerify,
          base: path == null
              ? null
              : SetupBase(path: path, overlay: await _overlayText(overlay)),
        ),
      );
    }

    final message = profilePath == null
        ? await apply()
        : await _withInput(profilePath, (path) => apply(path));
    if (message.isNotEmpty) {
      throw CoreMethodException(code: 'core_error', message: message);
    }
    return const [];
  }

  @override
  Future<int> patchConfig(ConfigPatch patch) {
    return _unsupported('config.patch');
  }

  @override
  Future<GeneralStateDto> general() {
    return _unsupported('config.general');
  }

  @override
  Future<List<IssueInfo>> validateConfig(String profilePath) async {
    final message = await _withInput(
      profilePath,
      (path) => _core.validateConfig(path),
    );
    return message.isEmpty ? const [] : [IssueInfo(message: message)];
  }

  @override
  Future<TextOutput> decryptConfig(
    String profilePath,
    String key, {
    String? outputFile,
  }) async {
    final text = await _withInput(
      profilePath,
      (path) => _core.decryptConfig(path, key),
    );
    return TextOutput(text: text);
  }

  @override
  Future<ConfigReadOutput> readConfig(
    String profilePath, {
    String? outputFile,
  }) async {
    final config = await _withInput(
      profilePath,
      (path) => _core.getConfig(path),
    );
    return ConfigReadOutput(config: config);
  }

  @override
  Future<ProfileInspect> inspectProfile(String profilePath) async {
    final base = await _withInput(
      profilePath,
      (path) => _core.getProfileBase(path),
    );
    return ProfileInspect(
      config: base.config,
      digest: base.digest,
      matchRules: base.matchRules,
      proxies: base.proxies,
      proxyGroups: base.proxyGroups,
      rules: base.rules,
    );
  }

  @override
  Future<ProfileOutbounds> profileOutbounds(String profilePath) async {
    final data = await _withInput(
      profilePath,
      (path) => _core.getProfileOutbounds(path),
    );
    OutboundRef ref(Map item) => OutboundRef(
      name: item['name'] as String? ?? '',
      type: item['type'] as String? ?? '',
    );
    return ProfileOutbounds(
      proxies: [
        for (final item in data['proxies'] as List? ?? const [])
          if (item is Map) ref(item),
      ],
      proxyGroups: [
        for (final item in data['proxy-groups'] as List? ?? const [])
          if (item is Map) ref(item),
      ],
    );
  }

  @override
  Future<TextOutput> buildProfile(
    String profilePath,
    JsonMap overlay, {
    String? outputFile,
  }) async {
    final text = await _withInput(
      profilePath,
      (path) async => _core.buildProfile(
        SetupBase(path: path, overlay: await _overlayText(overlay)),
      ),
    );
    return TextOutput(text: text);
  }

  @override
  Future<void> clearEffect(int profileId) async {
    await _core.clearEffect(profileId);
  }

  @override
  Future<ProxyGroupsDto> proxyGroups() async =>
      proxyGroupsDtoOf(await _core.getProxies());

  @override
  Stream<ProxyUpdate> watchProxies() async* {
    final controller = StreamController<ProxyUpdate>();
    final buffered = <ProxyUpdate>[];
    var ready = false;
    final listener = _ProxyWatcher(() async {
      final update = ProxiesReset(await proxyGroups());
      if (ready) {
        _addIfOpen(controller, update);
      } else {
        buffered.add(update);
      }
    });
    coreEventManager.addListener(listener);
    try {
      final snapshot = await proxyGroups();
      ready = true;
      _addIfOpen(controller, ProxiesReset(snapshot));
      for (final update in buffered) {
        _addIfOpen(controller, update);
      }
      buffered.clear();
      yield* controller.stream;
    } finally {
      coreEventManager.removeListener(listener);
      unawaited(controller.close());
    }
  }

  @override
  Future<SelectResult> selectProxy(String group, String proxy) async {
    final result = await _core.changeProxy(
      ChangeProxyParams(groupName: group, proxyName: proxy),
    );
    return (changed: result.changed, seq: 0);
  }

  @override
  Future<JsonMap?> proxyDefinition(String name) =>
      _core.getProxyDefinition(name);

  @override
  Future<DelayResult> testDelay(
    String proxy, {
    String? url,
    int? timeout,
  }) async {
    final result = await _core.asyncTestDelay(
      url ?? '',
      proxy,
      Duration(milliseconds: timeout ?? 5000),
    );
    if (result == null) {
      throw CoreMethodException(
        code: 'delay_failed',
        message: 'rain-core did not finish the delay test for $proxy',
      );
    }
    return DelayResult(
      name: result.name,
      url: result.url,
      value: result.value ?? 0,
    );
  }

  @override
  Stream<DelayRunEvent> runDelays(
    List<String> proxies, {
    String? url,
    int? timeout,
    int? concurrency,
  }) async* {
    final controller = StreamController<DelayRunEvent>();
    var cancelled = false;
    final pending = List<String>.of(proxies);
    final limit = concurrency == null || concurrency < 1 ? 8 : concurrency;
    Future<void> worker() async {
      while (!cancelled && pending.isNotEmpty) {
        final proxy = pending.removeLast();
        try {
          final result = await testDelay(proxy, url: url, timeout: timeout);
          if (!cancelled) {
            controller.add(DelayRunResult(result));
          }
        } on Object catch (error) {
          if (!cancelled) {
            controller.addError(error);
          }
        }
      }
    }

    final workers = [for (var index = 0; index < limit; index++) worker()];
    unawaited(
      Future.wait(workers).whenComplete(() {
        if (!cancelled) {
          controller.add(const DelayRunDone());
        }
      }),
    );
    try {
      yield* controller.stream;
    } finally {
      cancelled = true;
      unawaited(controller.close());
    }
  }

  @override
  Future<Map<int, String>> validateProxies(List<JsonMap> proxies) async {
    final messages = await _core.validateProxies(proxies);
    return {
      for (var index = 0; index < messages.length; index++)
        if (messages[index].isNotEmpty) index: messages[index],
    };
  }

  @override
  Future<Map<int, String>> validateFilters(List<String> filters) async {
    final messages = await _core.validateFilters(filters);
    return {
      for (var index = 0; index < messages.length; index++)
        if (messages[index].isNotEmpty) index: messages[index],
    };
  }

  @override
  Future<List<JsonMap>> convertSubscription(String profilePath) async {
    return _withInput(profilePath, _core.convertProxies);
  }

  @override
  Future<List<String>> encodeLinks(List<JsonMap> proxies) =>
      _core.encodeShareLinks(proxies);

  @override
  Future<List<List<JsonMap>>> decodeLinks(List<String> lines) =>
      _core.decodeShareLinks(lines);

  @override
  Future<List<ProviderInfo>> providers() async {
    final providers = await _core.getExternalProviders();
    return [for (final provider in providers) providerInfoOf(provider)];
  }

  @override
  Future<ProviderInfo?> provider(String name) async {
    final provider = await _core.getExternalProvider(name);
    return provider == null ? null : providerInfoOf(provider);
  }

  @override
  Future<void> updateProvider(String name) async {
    final message = await _core.updateExternalProvider(name);
    if (message.isNotEmpty) {
      throw CoreMethodException(code: 'core_error', message: message);
    }
  }

  @override
  Future<void> sideLoadProvider(String name, String data) async {
    final message = await _core.sideLoadExternalProvider(
      providerName: name,
      data: data,
    );
    if (message.isNotEmpty) {
      throw CoreMethodException(code: 'core_error', message: message);
    }
  }

  @override
  Future<TextOutput> dumpRuleSet(
    String profilePath, {
    String? outputFile,
  }) async {
    final text = await _withInput(profilePath, _core.dumpRuleSet);
    return TextOutput(text: text);
  }

  @override
  Future<Object?> ruleList() {
    return _unsupported('rule.list');
  }

  @override
  Future<RuleSetInfoDto> compileRuleSet(String name, {String? url}) async {
    final info = await _core.compileRuleSet(name, url: url ?? '');
    return RuleSetInfoDto(
      behavior: info.behavior.name,
      format: info.format.name,
    );
  }

  @override
  Future<void> updateGeo(String kind) async {
    final message = await _core.updateGeoData(kind);
    if (message.isNotEmpty) {
      throw CoreMethodException(code: 'core_error', message: message);
    }
  }

  @override
  Stream<TrafficSample> watchTraffic({
    int? intervalMs,
    bool onlyProxy = false,
    bool changesOnly = false,
  }) async* {
    final interval = Duration(
      milliseconds: intervalMs == null || intervalMs <= 0 ? 1000 : intervalMs,
    );
    TrafficSample? previous;
    while (true) {
      final current = await _core.getTraffic(onlyProxy);
      final total = await _core.getTotalTraffic(onlyProxy);
      final sample = TrafficSample(
        up: current.up.toInt(),
        down: current.down.toInt(),
        totalUp: total.up.toInt(),
        totalDown: total.down.toInt(),
      );
      if (!changesOnly ||
          previous == null ||
          previous.up != sample.up ||
          previous.down != sample.down ||
          previous.totalUp != sample.totalUp ||
          previous.totalDown != sample.totalDown) {
        previous = sample;
        yield sample;
      }
      await Future<void>.delayed(interval);
    }
  }

  @override
  Future<void> resetTraffic() async {
    await _core.resetTraffic();
  }

  @override
  Stream<ConnectionUpdate> watchConnections({
    int? maxBatchMs,
    bool counters = true,
  }) async* {
    final controller = StreamController<ConnectionUpdate>();
    final buffered = <ConnectionUpdate>[];
    var ready = false;
    final listener = _ConnectionWatcher(
      counters: counters,
      onChange: (update) {
        if (ready) {
          _addIfOpen(controller, update);
        } else {
          buffered.add(update);
        }
      },
    );
    coreEventManager.addListener(listener);
    try {
      final snapshot = ConnectionSnapshot([
        for (final tracker in await _core.getConnections())
          connectionInfoOf(tracker),
      ]);
      ready = true;
      _addIfOpen(controller, ConnectionsReset(snapshot));
      for (final update in buffered) {
        _addIfOpen(controller, update);
      }
      buffered.clear();
      yield* controller.stream;
    } finally {
      coreEventManager.removeListener(listener);
      unawaited(controller.close());
    }
  }

  @override
  Future<void> closeConnections({List<String>? ids}) async {
    if (ids == null) {
      await _core.closeConnections();
      return;
    }
    for (final id in ids) {
      await _core.closeConnection(id);
    }
  }

  @override
  Future<void> resetNetwork() => _unsupported('network.reset');

  @override
  Future<void> updateNetwork({
    List<String>? dnsServers,
    bool interfaceChanged = false,
  }) => _unsupported('network.update');

  @override
  Future<void> clearDnsCache() async {
    if (!await _core.clearDnsCache()) {
      throw const CoreMethodException(
        code: 'core_error',
        message: 'rain-core did not clear the DNS cache',
      );
    }
  }

  Future<void> _acquireLogs() async {
    if (_logOwners++ > 0) return;
    try {
      await _core.startLog();
      _logOwned = true;
    } catch (_) {
      _logOwners--;
      rethrow;
    }
  }

  Future<void> _releaseLogs() async {
    if (--_logOwners > 0 || !_logOwned) return;
    _logOwned = false;
    await _core.stopLog();
  }

  @override
  Stream<List<LogEntry>> watchLogs({LogLevel level = LogLevel.debug}) async* {
    final controller = StreamController<List<LogEntry>>();
    final listener = _LogWatcher(level, (entries) {
      _addIfOpen(controller, entries);
    });
    var acquired = false;
    try {
      if (await _core.isInit != true) {
        throw const CoreMethodException(
          code: 'core_unavailable',
          message: 'rain-core is not initialized for logs',
        );
      }
      await _acquireLogs();
      acquired = true;
      coreEventManager.addListener(listener);
      yield* controller.stream;
    } finally {
      coreEventManager.removeListener(listener);
      try {
        if (acquired) {
          await _releaseLogs();
        }
      } finally {
        unawaited(controller.close());
      }
    }
  }

  @override
  Stream<({List<DnsEntry> entries, int dropped})> watchDns() async* {
    final controller = StreamController<List<DnsEntry>>();
    final listener = _DnsWatcher((entries) => _addIfOpen(controller, entries));
    coreEventManager.addListener(listener);
    try {
      yield* controller.stream.map((entries) => (entries: entries, dropped: 0));
    } finally {
      coreEventManager.removeListener(listener);
      unawaited(controller.close());
    }
  }

  Future<RouteSnapshot?> _acquireRoute() async {
    _routeOwners++;
    try {
      return await _core.watchRoute(true);
    } catch (_) {
      _routeOwners--;
      rethrow;
    }
  }

  Future<void> _releaseRoute() async {
    if (--_routeOwners > 0) return;
    await _core.watchRoute(false);
  }

  @override
  Stream<RouteStampDto> watchRoute() async* {
    final controller = StreamController<RouteStampDto>();
    final buffered = <RouteStampDto>[];
    var ready = false;
    final listener = _RouteWatcher((stamp) {
      if (ready) {
        _addIfOpen(controller, stamp);
      } else {
        buffered.add(stamp);
      }
    });
    coreEventManager.addListener(listener);
    var acquired = false;
    try {
      final initial = await _acquireRoute();
      if (initial == null) {
        await _releaseRoute();
        throw const CoreMethodException(
          code: 'core_unavailable',
          message: 'rain-core did not answer the route watch',
        );
      }
      acquired = true;
      ready = true;
      _addIfOpen(controller, routeStampOf(initial));
      for (final stamp in buffered) {
        _addIfOpen(controller, stamp);
      }
      buffered.clear();
      yield* controller.stream;
    } finally {
      coreEventManager.removeListener(listener);
      try {
        if (acquired) {
          await _releaseRoute();
        }
      } finally {
        unawaited(controller.close());
      }
    }
  }

  @override
  Stream<List<CoreEventDto>> watchEvents({
    bool delays = false,
    bool state = false,
  }) async* {
    final controller = StreamController<CoreEventDto>();
    final listener = _EventWatcher(
      delays: delays,
      onChange: (event) => _addIfOpen(controller, event),
    );
    coreEventManager.addListener(listener);
    try {
      yield* controller.stream.map((event) => [event]);
    } finally {
      coreEventManager.removeListener(listener);
      unawaited(controller.close());
    }
  }

  @override
  Future<RouteCheckResult> checkRoutes(
    List<List<RouteHitDto>> routes, {
    Duration? timeout,
  }) async {
    final result = await _core.checkRoutes(
      CheckRoutesParams(
        routes: [
          for (final route in routes)
            [for (final hit in route) routeHitOf(hit)],
        ],
      ),
    );
    return RouteCheckResult(
      stamp: RouteStampDto(
        epoch: result?.coreEpoch ?? 0,
        version: result?.routeVersion ?? 0,
      ),
      held: result?.held ?? const [],
    );
  }

  @override
  Future<OutboundIp> outboundIp(
    String proxy,
    List<String> urls, {
    required int timeout,
    Duration? guard,
  }) async {
    final result = await _core.outboundIp(
      OutboundIpParams(proxyName: proxy, urls: urls, timeout: timeout),
    );
    return OutboundIp(
      url: result?.url ?? '',
      body: result?.body ?? '',
      delay: result?.delay ?? 0,
      chains: result?.chains ?? const [],
      error: result?.error,
      stamp: RouteStampDto(
        epoch: result?.coreEpoch ?? 0,
        version: result?.routeVersion ?? 0,
      ),
      hits: [for (final hit in result?.hits ?? const []) routeHitDtoOf(hit)],
      nodeHits: [
        for (final hit in result?.nodeHits ?? const []) routeHitDtoOf(hit),
      ],
    );
  }

  @override
  Future<List<ServiceItem>> checkServices(
    String proxy,
    List<String> names, {
    required int timeout,
    Duration? guard,
  }) async {
    final items = await _core.serviceCheck(
      ServiceCheckParams(proxyName: proxy, names: names, timeout: timeout),
    );
    return [for (final item in items) serviceItemOf(item)];
  }

  @override
  Future<JsonMap?> mitmCertificate() => _unsupported('mitm.certificate');

  @override
  Future<JsonMap> generateMitmCertificate() =>
      _unsupported('mitm.generateCertificate');

  @override
  Future<JsonMap> validateMitm(JsonMap config) => _unsupported('mitm.validate');

  @override
  Future<String> issueMitmCertificate(String host) =>
      _unsupported('mitm.issueCertificate');

  @override
  Future<Object?> runMitmScript(String name, {Duration? guard}) =>
      _unsupported('mitm.runScript');

  @override
  Future<Object?> mitmExchanges(int connectionId) =>
      _unsupported('mitm.exchanges');

  @override
  Future<MitmQueryAnswer> mitmQuery({
    MitmFilter filter = const MitmFilter(),
    int? before,
    int? limit,
    int? since,
    bool facets = false,
    int? rateFrom,
  }) => _unsupported('mitm.query');

  @override
  Future<Object?> mitmExchange(int id) => _unsupported('mitm.exchange');

  @override
  Future<Object?> mitmBody(int id, {required bool response}) =>
      _unsupported('mitm.body');

  @override
  Future<T> readMitmModule<T>(
    String text, {
    Map<String, String> arguments = const {},
    Map<String, String> attachments = const {},
    String language = '',
    required T Function(JsonMap answer) read,
  }) => _unsupported('mitm.readModule');

  @override
  Future<JsonMap> mitmModuleStatus() => _unsupported('mitm.moduleStatus');

  @override
  Future<void> fetchMitmModule({String? name}) =>
      _unsupported('mitm.fetchModule');

  @override
  Future<bool> get isInitialized => _core.isInit;

  @override
  Future<CoreInfo?> coreInfo() => _core.getCoreInfo();

  @override
  Future<ExtensionCatalog> extensions() async =>
      extensionCatalogOf(await _core.getExtensions());

  @override
  Future<List<ExtensionDescription>> describeExtensions(
    List<String> links,
  ) async => [
    for (final item in await _core.describeExtensions(links))
      extensionDescriptionOf(item),
  ];

  @override
  Future<ExtensionCatalog> refreshExtensionCatalog() async =>
      extensionCatalogOf(await _core.refreshExtensionCatalog());

  @override
  Future<ExtensionInfo> installExtension(String id) async =>
      ExtensionInfo.fromJson(await _core.installExtension(id), installed: true);

  @override
  Future<ExtensionInfo> installLocalExtension(String path) async =>
      ExtensionInfo.fromJson(
        await _core.installLocalExtension(path),
        installed: true,
      );

  @override
  Future<void> removeExtension(String id) => _core.removeExtension(id);

  @override
  Future<void> retryExtension(String id) => _core.retryExtension(id);

  @override
  Future<ProviderGlobalNodes> providerGlobalNodes(String path) =>
      _withInput(path, _core.getProviderGlobalNodes);

  @override
  Future<List<ChainReport>> chainReport() => _core.getChainReport();

  @override
  Future<ChainInspection> inspectChain(InspectChainParams params) =>
      _core.inspectChain(params);

  @override
  Future<SubscriptionResponse> fetchSubscription(
    String requestId,
    Uri url, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 20),
    int maxBytes = subscriptionWireLimit,
    bool protected = false,
    bool bypass = false,
  }) => _core.fetchSubscription(
    requestId,
    url,
    headers: headers,
    timeout: timeout,
    maxBytes: maxBytes,
    protected: protected,
    bypass: bypass,
  );

  @override
  Future<bool> cancelSubscriptionFetch(String requestId) =>
      _core.cancelSubscriptionFetch(requestId);

  @override
  Future<ProbeResult?> probe(ProbeParams params) => _core.probe(params);

  @override
  Future<OutboundIpResult?> outboundIpResult(OutboundIpParams params) =>
      _core.outboundIp(params);

  @override
  Future<List<ServiceCheckItem>> serviceCheck(ServiceCheckParams params) =>
      _core.serviceCheck(params);

  @override
  Future<ClockSkewResult?> clockSkew(ClockSkewParams params) =>
      _core.clockSkew(params);

  @override
  Future<ReachResult?> reach(ReachParams params) => _core.reach(params);

  @override
  Future<DialDirectResult?> dialDirect(DialDirectParams params) =>
      _core.dialDirect(params);

  @override
  Future<bool> startSpeedTest(
    SpeedTestSettings settings, {
    required String requestId,
    required String proxyName,
    required bool direct,
  }) => _core.startSpeedTest(
    settings,
    requestId: requestId,
    proxyName: proxyName,
    direct: direct,
  );

  @override
  Future<Map<String, dynamic>?> getSpeedTest(String requestId) =>
      _core.getSpeedTest(requestId);

  @override
  Future<bool> cancelSpeedTest(String requestId) =>
      _core.cancelSpeedTest(requestId);

  @override
  Future<List<SpeedTestServer>> speedTestServers({
    required String requestId,
    required String proxyName,
    required bool direct,
    required bool useSystemDns,
    String search = '',
  }) => _core.speedTestServers(
    requestId: requestId,
    proxyName: proxyName,
    direct: direct,
    useSystemDns: useSystemDns,
    search: search,
  );

  @override
  Future<SiteLockReport?> setSiteLocks(
    List<SiteLock> locks, {
    String? profileScope,
  }) => _core.setSiteLocks(locks, profileScope: profileScope);

  @override
  Future<SiteLockReport?> siteLockStatus({String? profileScope}) =>
      _core.siteLockStatus(profileScope: profileScope);

  @override
  Future<SiteLockPolicy?> siteLockPolicy({String known = ''}) =>
      _core.siteLockPolicy(known: known);

  @override
  Future<List<SiteLockExitCandidate>?> siteLockExits({String? profileScope}) =>
      _core.siteLockExits(profileScope: profileScope);

  @override
  Future<RcxStatus> rcxSetPolicy(RcxUserLayer layer) =>
      _core.rcxSetPolicy(layer);

  @override
  Future<RcxStatus> rcxStatus() => _core.rcxStatus();

  @override
  Future<RcxExplanation> rcxExplain(String group) => _core.rcxExplain(group);

  @override
  Future<List<RcxJournalEntry>> rcxJournal({
    int cursor = 0,
    String? group,
    int limit = 0,
  }) => _core.rcxJournal(cursor: cursor, group: group, limit: limit);

  @override
  Future<RcxDecision> rcxAction({
    required String group,
    required RcxAction action,
    String? node,
    bool here = false,
  }) => _core.rcxAction(group: group, action: action, node: node, here: here);

  @override
  Future<bool> rcxHints(Map<String, Object?> hints) => _core.rcxHints(hints);

  @override
  Future<List<RcxProfileInfo>> rcxProfiles() => _core.rcxProfiles();

  @override
  Future<RcxStudioResult> rcxStudio(Map<String, Object?> request) =>
      _core.rcxStudio(request);

  @override
  Future<bool> startListener() async {
    final started = await _core.startListener();
    if (started) {
      _running = true;
      if (!_engine.isClosed) {
        _engine.add(_engineStatus(running: true));
      }
    }
    return started;
  }

  @override
  Future<bool> stopListener() async {
    final stopped = await _core.stopListener();
    if (stopped) {
      _running = false;
      if (!_engine.isClosed) {
        _engine.add(_engineStatus(running: false));
      }
    }
    return stopped;
  }

  @override
  Future<bool> setOnDemandPaused(bool paused, {required bool fullStop}) =>
      _core.setOnDemandPaused(paused, fullStop: fullStop);

  @override
  Future<void> setTelegramProxy(
    TelegramProxyProps props, {
    required String notificationTitle,
    required String notificationStop,
  }) => _core.setTelegramProxy(
    props,
    notificationTitle: notificationTitle,
    notificationStop: notificationStop,
  );

  @override
  Future<TelegramProxyState?> getTelegramProxy() => _core.getTelegramProxy();

  @override
  Future<String> telegramProxySelfTest(int dc) =>
      _core.telegramProxySelfTest(dc);

  @override
  Future<String> updateExternalProviderMessage(String name) =>
      _core.updateExternalProvider(name);

  @override
  Future<String> sideLoadExternalProviderMessage(String name, String data) =>
      _core.sideLoadExternalProvider(providerName: name, data: data);

  @override
  Future<String> updateGeoData(String type) => _core.updateGeoData(type);

  @override
  Future<ProxiesData> proxyData() => _core.getProxies();

  @override
  Future<ChangeProxyResult> changeProxy(ChangeProxyParams params) =>
      _core.changeProxy(params);

  @override
  Future<RouteSnapshot?> setRouteWatch(bool watch) => _core.watchRoute(watch);

  @override
  Future<RouteCheck?> checkRoutesLegacy(CheckRoutesParams params) =>
      _core.checkRoutes(params);

  @override
  Future<String> updateConfig(UpdateParams params) =>
      _core.updateConfig(params);

  @override
  Future<String> setupConfig(SetupParams params) {
    final base = params.base;
    if (base == null) {
      return _core.setupConfig(params);
    }
    return _withInput(
      base.path,
      (path) => _core.setupConfig(
        params.copyWith(
          base: SetupBase(
            path: path,
            overlay: base.overlay,
            matchTarget: base.matchTarget,
          ),
        ),
      ),
    );
  }

  @override
  Future<Traffic> traffic({required bool onlyStatisticsProxy}) async =>
      await _core.getTraffic(onlyStatisticsProxy);

  @override
  Future<Traffic> totalTraffic({required bool onlyStatisticsProxy}) async =>
      await _core.getTotalTraffic(onlyStatisticsProxy);

  @override
  Future<CoreMemoryStats?> memoryStats() async => await _core.getMemoryStats();

  @override
  Future<void> resetTrafficLegacy() async {
    await _core.resetTraffic();
  }

  @override
  Future<UsageBatch> takeUsage() => _core.takeUsage();

  @override
  Future<void> ackUsage(int id) => _core.ackUsage(id);

  @override
  Future<void> stopUsage() => _core.stopUsage();

  @override
  Future<void> startLog() async {
    await _core.startLog();
  }

  @override
  Future<void> stopLog() async {
    await _core.stopLog();
  }

  @override
  Future<int> connectionCount() async => await _core.getConnectionCount();

  @override
  Future<void> resetConnections() async {
    await _core.resetConnections();
  }

  @override
  Future<String> clearEffectMessage(int profileId) async =>
      await _core.clearEffect(profileId);

  @override
  Future<String> dumpRuleSetText(String path) =>
      _withInput(path, _core.dumpRuleSet);

  @override
  Future<String> buildProfileText(SetupBase base) async {
    final path = await _withInput(
      base.path,
      (path) => _core.buildProfile(
        SetupBase(
          path: path,
          overlay: base.overlay,
          matchTarget: base.matchTarget,
        ),
      ),
    );
    return readSpilledText(path);
  }

  @override
  Future<List<TrackerInfo>> connections() async => await _core.getConnections();

  @override
  Future<Delay?> delay(String url, String proxyName, Duration timeout) =>
      _core.asyncTestDelay(url, proxyName, timeout);
}

ConnectionInfo connectionInfoOf(TrackerInfo tracker) => ConnectionInfo(
  id: tracker.id,
  start: tracker.start.millisecondsSinceEpoch,
  network: tracker.metadata.network,
  sourceIp: tracker.metadata.sourceIP,
  sourcePort: int.tryParse(tracker.metadata.sourcePort) ?? 0,
  destinationIp: tracker.metadata.destinationIP.isEmpty
      ? null
      : tracker.metadata.destinationIP,
  destinationPort: int.tryParse(tracker.metadata.destinationPort) ?? 0,
  host: tracker.metadata.host.isEmpty ? null : tracker.metadata.host,
  inboundType: '',
  dnsMode: switch (tracker.metadata.dnsMode) {
    DnsMode.fakeIp => 'fake-ip',
    DnsMode.redirHost => 'redir-host',
    final mode? => mode.name,
    null => null,
  },
  uid: tracker.metadata.uid,
  process: tracker.metadata.process,
  processPath: tracker.metadata.processPath,
  remoteDestination: tracker.metadata.remoteDestination,
  sourceGeoIp: tracker.metadata.sourceGeoIP,
  destinationGeoIp: tracker.metadata.destinationGeoIP,
  sourceAsn: tracker.metadata.sourceIPASN,
  destinationAsn: tracker.metadata.destinationIPASN,
  specialRules: tracker.metadata.specialRules,
  specialProxy: tracker.metadata.specialProxy,
  chains: tracker.chains,
  rule: tracker.rule,
  rulePayload: tracker.rulePayload,
  ruleIndex: tracker.ruleIndex,
  upload: tracker.upload,
  download: tracker.download,
  closedAt: tracker.closedAt?.millisecondsSinceEpoch,
  failure: switch (tracker.failure) {
    final failure? => ConnectionFailureDto(
      kind: failure.kind.name,
      message: failure.message,
    ),
    null => null,
  },
  timing: switch (tracker.timing) {
    final timing? => ConnectionTimingDto(
      accepted: timing.accepted.millisecondsSinceEpoch,
      dnsStart: timing.dnsStart,
      dnsEnd: timing.dnsEnd,
      routed: timing.routed,
      dialStart: timing.dialStart,
      connected: timing.connected,
      tls: timing.tls,
      dialEnd: timing.dialEnd,
      decrypted: timing.decrypted,
    ),
    null => null,
  },
  dnsQueries: tracker.dnsQueries,
);

ProviderInfo providerInfoOf(ExternalProvider provider) => ProviderInfo(
  name: provider.name,
  type: provider.type == 'Rule' ? ProviderKindDto.rule : ProviderKindDto.proxy,
  vehicleType: provider.vehicleType,
  count: provider.count,
  path: provider.path,
  updatedAt: provider.updateAt.millisecondsSinceEpoch,
  subscriptionInfo: switch (provider.subscriptionInfo) {
    final info? => SubscriptionInfoDto(
      upload: info.upload,
      download: info.download,
      total: info.total,
      expire: info.expire,
    ),
    null => null,
  },
);

ServiceItem serviceItemOf(ServiceCheckItem item) => ServiceItem(
  name: item.name,
  status: item.status,
  region: item.region,
  ip: '',
  delay: item.delay,
  chains: item.chains,
  checkedAt: item.checkedAt,
  stamp: RouteStampDto(epoch: item.coreEpoch, version: item.routeVersion),
  hits: [for (final hit in item.hits) routeHitDtoOf(hit)],
);

RouteStampDto routeStampOf(RouteSnapshot snapshot) =>
    RouteStampDto(epoch: snapshot.coreEpoch, version: snapshot.routeVersion);

void _addIfOpen<T>(StreamController<T> controller, T value) {
  if (!controller.isClosed) {
    controller.add(value);
  }
}

class _ProxyWatcher with CoreEventListener {
  final void Function() _loaded;
  _ProxyWatcher(this._loaded);

  @override
  void onLoaded(String providerName) => _loaded();
}

class _ConnectionWatcher with CoreEventListener {
  final bool counters;
  final void Function(ConnectionUpdate) onChange;
  _ConnectionWatcher({required this.counters, required this.onChange});

  @override
  void onRequest(TrackerInfo connection) {
    onChange(
      ConnectionsChanged(
        ConnectionDelta(opened: [connectionInfoOf(connection)]),
      ),
    );
  }

  @override
  void onRequestsClosed(Set<String> ids) {
    onChange(ConnectionsChanged(ConnectionDelta(closed: ids.toList())));
  }

  @override
  void onRequestTraffic(Map<String, RequestTraffic> traffic) {
    if (!counters) {
      return;
    }
    onChange(
      ConnectionsChanged(
        ConnectionDelta(
          counters: [
            for (final entry in traffic.entries)
              ConnectionCounter(
                id: entry.key,
                upload: entry.value.upload,
                download: entry.value.download,
              ),
          ],
        ),
      ),
    );
  }
}

class _LogWatcher with CoreEventListener {
  final LogLevel level;
  final void Function(List<LogEntry>) onChange;
  _LogWatcher(this.level, this.onChange);

  @override
  void onLog(Log log) {
    if (log.logLevel.index < level.index) {
      return;
    }
    onChange([
      LogEntry(
        level: log.logLevel.name,
        time: DateTime.now().millisecondsSinceEpoch,
        text: log.payload,
      ),
    ]);
  }
}

class _DnsWatcher with CoreEventListener {
  final void Function(List<DnsEntry>) onChange;
  _DnsWatcher(this.onChange);

  @override
  void onDns(DnsQuery query) {
    onChange([
      DnsEntry(
        id: query.id,
        domain: query.domain,
        type: query.type,
        initiator: query.initiator?.name ?? '',
        upstream: query.upstream,
        cached: query.cached,
        answers: query.answers,
        rcode: query.rcode,
        error: query.error,
        delay: query.delay,
        time: query.time.millisecondsSinceEpoch,
      ),
    ]);
  }
}

class _RouteWatcher with CoreEventListener {
  final void Function(RouteStampDto) onChange;
  _RouteWatcher(this.onChange);

  @override
  void onRouteChanged(RouteSnapshot snapshot) =>
      onChange(routeStampOf(snapshot));
}

class _EventWatcher with CoreEventListener {
  final bool delays;
  final void Function(CoreEventDto) onChange;
  _EventWatcher({required this.delays, required this.onChange});

  @override
  void onDelay(Delay delay) {
    if (!delays) {
      return;
    }
    onChange(
      DelayEvent(
        DelayResult(name: delay.name, url: delay.url, value: delay.value ?? 0),
      ),
    );
  }

  @override
  void onLoaded(String providerName) {
    onChange(
      ResourceUpdateEvent(
        kind: ResourceKind.proxyProvider,
        name: providerName,
        phase: ResourcePhase.updated,
      ),
    );
  }

  @override
  void onGeoUpdate(String geoType, bool updating, bool skipped, String? error) {
    onChange(
      ResourceUpdateEvent(
        kind: ResourceKind.geo,
        name: geoType,
        phase: updating
            ? ResourcePhase.updating
            : error != null
            ? ResourcePhase.failed
            : skipped
            ? ResourcePhase.unchanged
            : ResourcePhase.updated,
        error: error ?? '',
      ),
    );
  }

  @override
  void onDialerLoop(String proxyName) => onChange(DialerLoopEvent(proxyName));
}
