import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:rainclash/common/common.dart';
import 'package:rainclash/core/api/errors.dart' as api_errors;
import 'package:rainclash/core/api/mapping.dart';
import 'package:rainclash/core/api/rain_core_api.dart';
import 'package:rainclash/core/api/rainclash_api.dart';
import 'package:rainclash/core/core.dart';
import 'package:rainclash/core/interface.dart';
import 'package:rainclash/core/sandbox.dart';
import 'package:rainclash/core/desktop/privilege.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/models/speed_test.dart';
import 'package:rainclash/subscriptions/metadata/provider_policy.dart';
import 'package:rainclash/subscriptions/protocol/registry.dart';
import 'package:rainclash/subscriptions/transport/transport.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path/path.dart';

class CoreController {
  Future<Map<String, dynamic>?> workPolicyCall(
    CoreMethod method, {
    Map<String, Object?>? arguments,
  }) => _interface.workPolicyCall(method, arguments: arguments);
  static CoreController? _instance;
  late CoreHandlerInterface _interface;

  RainClashCoreApi? _api;

  /// The typed core API. RainClash-only operations stay on this controller; the
  /// calls that map to the core's own vocabulary go through [api].
  RainClashCoreApi get api => _api ??= _resolveApi();

  RainClashCoreApi _resolveApi() =>
      _interface.apiOverride ?? RainCoreApi(_interface);

  CoreController._internal() {
    if (system.isAndroid) {
      _interface = coreLib!;
    } else {
      _interface = coreService!;
    }
  }

  @visibleForTesting
  CoreController.test(this._interface) {
    _instance = this;
  }

  @visibleForTesting
  CoreController.scoped(this._interface);

  @visibleForTesting
  static void resetInstance() {
    _instance = null;
  }

  factory CoreController() {
    _instance ??= CoreController._internal();
    return _instance!;
  }

  /// Answers network-facing requests while a test subscription is current.
  CoreSandbox? sandbox;

  Future<CoreLifecycleResult> start() => _interface.start();

  Future<CoreLifecycleResult> restart() => _interface.restart();

  Future<CoreLifecycleResult> stop() => _interface.stop();

  Future<CoreLifecycleResult> close() async {
    try {
      return await _interface.close();
    } finally {
      final api = _api;
      _api = null;
      await api?.dispose();
    }
  }

  CoreProcessOwner? get processOwner => _interface.processOwner;

  int? get processId => _interface.processId;

  void configurePrivilege({
    required bool tunEnabled,
    bool allowPrompt = false,
  }) {
    _interface.configurePrivilege(
      tunEnabled: tunEnabled,
      allowPrompt: allowPrompt,
    );
  }

  void revokePrivilegePrompt() => _interface.revokePrivilegePrompt();

  void allowPrivilegeInstall() => _interface.allowPrivilegeInstall();

  void suspendPrivilege() => _interface.suspendPrivilege();

  Future<DesktopPrivilegeSetup> inspectPrivilege({required bool tunEnabled}) =>
      _interface.inspectPrivilege(tunEnabled: tunEnabled);

  Future<DesktopPrivilegeDecision> preparePrivilege({
    required bool tunEnabled,
    bool allowPrompt = false,
  }) => _interface.preparePrivilege(
    tunEnabled: tunEnabled,
    allowPrompt: allowPrompt,
  );

  static Future<void> ensureHomeDir() async {
    final homePath = await appPath.homeDirPath;
    final homeDir = Directory(homePath);
    final isExists = await homeDir.exists();
    if (!isExists) {
      await homeDir.create(recursive: true);
    }
  }

  static Future<void> initGeo() async {
    final homePath = await appPath.homeDirPath;
    const geoFileNameList = [MMDB, GEOIP, GEOSITE, ASN];
    try {
      for (final geoFileName in geoFileNameList) {
        final geoFile = File(join(homePath, geoFileName));
        final isExists = await geoFile.exists();
        if (isExists) {
          continue;
        }
        final data = await rootBundle.load('assets/data/$geoFileName');
        final List<int> bytes = data.buffer.asUint8List();
        await geoFile.writeAsBytes(bytes, flush: true);
      }
    } catch (e) {
      commonPrint.log(
        'Failed to initialize geo data: $e',
        logLevel: LogLevel.error,
      );
      rethrow;
    }
  }

  Future<bool> init(int version) async {
    await ensureHomeDir();
    await initGeo();
    final homeDirPath = await appPath.homeDirPath;
    try {
      await api.init(home: homeDirPath, sdkInt: version);
      return true;
    } on api_errors.CoreMethodException catch (error) {
      if (error.code == 'core_error') {
        return false;
      }
      rethrow;
    }
  }

  FutureOr<bool> get isInit => api.isInitialized;

  Future<CoreInfo?> getCoreInfo() => api.coreInfo();

  Future<String> getAppliedConfigContent() async {
    return File(await appPath.configFilePath).readAsString();
  }

  Future<String> validateConfig(String path) async {
    final issues = await api.validateConfig(path);
    return issues.firstOrNull?.message ?? '';
  }

  Future<Uint8List> decryptProfilePayload(
    Uint8List bytes,
    String ageSecretKey,
  ) async {
    const prefix = '-----BEGIN AGE ENCRYPTED FILE-----';
    if (bytes.length < prefix.length ||
        String.fromCharCodes(bytes.take(prefix.length)) != prefix) {
      return bytes;
    }
    if (ageSecretKey.isEmpty) {
      throw const AgeSecretKeyRequiredException();
    }
    final path = await appPath.tempFilePath;
    final file = File('$path.decrypt.${DateTime.now().microsecondsSinceEpoch}');
    await file.safeWriteAsBytes(bytes);
    try {
      final plain = Uint8List.fromList(
        utf8.encode(
          (await api.decryptConfig(file.path, ageSecretKey)).text ?? '',
        ),
      );
      if (plain.length > subscriptionPayloadLimit) {
        throw const SubscriptionException(SubscriptionFailure.oversized);
      }
      return plain;
    } finally {
      await file.safeDelete();
    }
  }

  /// An age-encrypted config is rewritten in place into its plaintext, and a
  /// share-link list into a config of its proxies.
  Future<String> validateProfile(
    String path, [
    String ageSecretKey = '',
  ]) async {
    final file = File(path);
    if (await file.isAgeEncrypted) {
      if (ageSecretKey.isEmpty) {
        throw const AgeSecretKeyRequiredException();
      }
      await file.safeWriteAsString(
        (await api.decryptConfig(path, ageSecretKey)).text ?? '',
      );
    }
    final message = await validateConfig(path);
    if (message.isEmpty) {
      return message;
    }
    final List<Map<String, dynamic>> proxies;
    try {
      proxies = await api.convertSubscription(path);
    } on Exception {
      return message;
    }
    if (proxies.isEmpty) {
      return message;
    }
    await file.safeWriteAsString(await encodeYamlTask({'proxies': proxies}));
    return validateConfig(path);
  }

  Future<List<String>> validateProxies(
    List<Map<String, dynamic>> proxies,
  ) async {
    if (proxies.isEmpty) {
      return Future.value(const []);
    }
    final issues = await api.validateProxies(proxies);
    return [
      for (var index = 0; index < proxies.length; index++) issues[index] ?? '',
    ];
  }

  Future<List<String>> validateFilters(List<String> filters) async {
    if (filters.isEmpty) {
      return Future.value(const []);
    }
    final issues = await api.validateFilters(filters);
    return [
      for (var index = 0; index < filters.length; index++) issues[index] ?? '',
    ];
  }

  Future<List<String>> encodeShareLinks(List<Map<String, dynamic>> proxies) {
    if (proxies.isEmpty) {
      return Future.value(const []);
    }
    return api.encodeLinks(proxies);
  }

  Future<List<List<Map<String, dynamic>>>> decodeShareLinks(
    List<String> lines,
  ) {
    if (lines.isEmpty) {
      return Future.value(const []);
    }
    return api.decodeLinks(lines);
  }

  Future<String> validateConfigWithData(List<int> data) async {
    final path =
        '${await appPath.tempFilePath}.validate.'
        '${DateTime.now().microsecondsSinceEpoch}';
    final file = File(path);
    await file.safeWriteAsBytes(data);
    try {
      return await validateConfig(path);
    } finally {
      await file.safeDelete();
    }
  }

  Future<ProviderGlobalNodes> getProviderGlobalNodes(List<int> data) async {
    final path =
        '${await appPath.tempFilePath}.nodes.'
        '${DateTime.now().microsecondsSinceEpoch}';
    final file = File(path);
    await file.safeWriteAsBytes(data);
    try {
      return await api.providerGlobalNodes(path);
    } finally {
      await file.safeDelete();
    }
  }

  Future<String> updateConfig(UpdateParams updateParams) async {
    return api.updateConfig(updateParams);
  }

  Future<String> setupConfig({
    required SetupParams params,
    Future<void> Function()? preloadInvoke,
  }) async {
    if (preloadInvoke == null) {
      return api.setupConfig(params);
    }
    final (result, _) = await (api.setupConfig(params), preloadInvoke()).wait;
    return result;
  }

  Future<List<Group>> getProxiesGroups({
    required ProxiesSortType sortType,
    required DelayMap delayMap,
    required Map<String, String> selectedMap,
    required String defaultTestUrl,
    bool requireData = false,
  }) async {
    final proxiesData = await api.proxyData();
    if (requireData && proxiesData.all.isEmpty && proxiesData.proxies.isEmpty) {
      throw StateError('Core returned no proxy data');
    }
    return toGroupsTask(
      ComputeGroupsState(
        proxiesData: proxiesData,
        sortType: sortType,
        delayMap: delayMap,
        selectedMap: selectedMap,
        defaultTestUrl: defaultTestUrl,
      ),
    );
  }

  Future<ChangeProxyResult> changeProxy(ChangeProxyParams changeProxyParams) {
    return api.changeProxy(changeProxyParams);
  }

  Future<RouteSnapshot?> watchRoute(bool watch) {
    return api.setRouteWatch(watch);
  }

  Future<RouteCheck?> checkRoutes(CheckRoutesParams params) {
    return api.checkRoutesLegacy(params);
  }

  Future<RcxStatus> rcxSetPolicy(RcxUserLayer layer) {
    return api.rcxSetPolicy(layer);
  }

  Future<RcxStatus> rcxStatus() {
    return api.rcxStatus();
  }

  Future<RcxExplanation> rcxExplain(String group) {
    return api.rcxExplain(group);
  }

  Future<List<RcxJournalEntry>> rcxJournal({String? group, int limit = 0}) {
    return api.rcxJournal(group: group, limit: limit);
  }

  Future<RcxDecision> rcxAction({
    required String group,
    required RcxAction action,
    String? node,
    bool here = false,
  }) {
    return api.rcxAction(group: group, action: action, node: node, here: here);
  }

  Future<bool> rcxHints(Map<String, Object?> hints) {
    return api.rcxHints(hints);
  }

  Future<List<RcxProfileInfo>> rcxProfiles() {
    return api.rcxProfiles();
  }

  Future<RcxStudioResult> rcxStudio(Map<String, Object?> request) {
    return api.rcxStudio(request);
  }

  Future<List<TrackerInfo>> getConnections() async {
    return sandbox?.connections() ?? await api.connections();
  }

  Future<int> getConnectionCount() async {
    return sandbox?.connections().length ?? await api.connectionCount();
  }

  Future<void> closeConnection(String id) async {
    if (sandbox case final sandbox?) return sandbox.closeConnection(id);
    await api.closeConnections(ids: [id]);
  }

  Future<void> closeConnections() async {
    if (sandbox case final sandbox?) return sandbox.closeConnections();
    await api.closeConnections();
  }

  Future<void> resetConnections() async {
    await api.resetConnections();
  }

  Future<bool> clearDnsCache() async {
    try {
      await api.clearDnsCache();
      return true;
    } on api_errors.CoreMethodException catch (error) {
      if (error.code == 'core_error') {
        return false;
      }
      rethrow;
    }
  }

  Future<List<ExternalProvider>> getExternalProviders() async => [
    for (final info in await api.providers()) providerOf(info),
  ];

  Future<ExternalProvider?> getExternalProvider(
    String externalProviderName,
  ) async {
    final info = await api.provider(externalProviderName);
    return info == null ? null : providerOf(info);
  }

  Future<String> updateGeoData(String type) {
    return api.updateGeoData(type);
  }

  Future<String> sideLoadExternalProvider({
    required String providerName,
    required String data,
  }) {
    return api.sideLoadExternalProviderMessage(providerName, data);
  }

  Future<String> dumpRuleSet(String path) {
    return api.dumpRuleSetText(path);
  }

  Future<RuleSetInfo> compileRuleSet(
    String name, {
    String url = '',
    Map<String, String> headers = const {},
  }) {
    return _interface.compileRuleSet(name, url: url, headers: headers);
  }

  Future<SubscriptionResponse> fetchSubscription(
    String requestId,
    Uri url, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 20),
    int maxBytes = subscriptionWireLimit,
    bool protected = false,
    bool bypass = false,
  }) => api.fetchSubscription(
    requestId,
    url,
    headers: headers,
    timeout: timeout,
    maxBytes: maxBytes,
    protected: protected,
    bypass: bypass,
  );

  Future<bool> cancelSubscriptionFetch(String requestId) =>
      api.cancelSubscriptionFetch(requestId);

  Future<String> updateExternalProvider({required String providerName}) async {
    return api.updateExternalProviderMessage(providerName);
  }

  Future<bool> startListener() async {
    return api.startListener();
  }

  Future<bool> setOnDemandPaused(bool paused, {required bool fullStop}) =>
      api.setOnDemandPaused(paused, fullStop: fullStop);

  Future<bool> stopListener() async {
    return api.stopListener();
  }

  Future<Delay?> getDelay(
    String url,
    String proxyName,
    Duration timeout,
  ) async {
    return sandbox?.delay(url, proxyName) ?? api.delay(url, proxyName, timeout);
  }

  Future<ProbeResult?> probe(ProbeParams params) => api.probe(params);

  Future<OutboundIpResult?> outboundIp(OutboundIpParams params) async =>
      sandbox?.outboundIp(params) ?? await api.outboundIpResult(params);

  Future<SiteLockReport?> setSiteLocks(
    List<SiteLock> locks, {
    String? profileScope,
  }) => api.setSiteLocks(locks, profileScope: profileScope);

  Future<SiteLockReport?> siteLockStatus({String? profileScope}) =>
      api.siteLockStatus(profileScope: profileScope);

  Future<SiteLockPolicy?> siteLockPolicy({String known = ''}) =>
      api.siteLockPolicy(known: known);

  Future<List<SiteLockExitCandidate>?> siteLockExits({String? profileScope}) =>
      api.siteLockExits(profileScope: profileScope);

  Future<List<ServiceCheckItem>> serviceCheck(
    ServiceCheckParams params,
  ) async => sandbox?.serviceCheck(params) ?? await api.serviceCheck(params);

  Future<bool> startSpeedTest(
    SpeedTestSettings settings, {
    required String requestId,
    required String proxyName,
    required bool direct,
  }) => api.startSpeedTest(
    settings,
    requestId: requestId,
    proxyName: proxyName,
    direct: direct,
  );

  Future<Map<String, dynamic>?> getSpeedTest(String requestId) =>
      api.getSpeedTest(requestId);

  Future<bool> cancelSpeedTest(String requestId) =>
      api.cancelSpeedTest(requestId);

  Future<List<SpeedTestServer>> speedTestServers({
    required String requestId,
    required String proxyName,
    required bool direct,
    required bool useSystemDns,
    String search = '',
  }) => api.speedTestServers(
    requestId: requestId,
    proxyName: proxyName,
    direct: direct,
    useSystemDns: useSystemDns,
    search: search,
  );

  Future<ClockSkewResult?> clockSkew(ClockSkewParams params) =>
      api.clockSkew(params);

  Future<ReachResult?> reach(ReachParams params) => api.reach(params);

  Future<DialDirectResult?> dialDirect(DialDirectParams params) =>
      api.dialDirect(params);

  Future<Map<String, dynamic>> getConfig(int id) async {
    return _readConfig(await appPath.getProfilePath(id.toString()));
  }

  Future<Map<String, dynamic>> _readConfig(String path) async {
    final data = Map<String, dynamic>.from(
      (await api.readConfig(path)).config ?? const {},
    );
    data['rules'] = data['rule'];
    data.remove('rule');
    return data;
  }

  Future<Map<String, dynamic>> getProfileOutbounds(int id) async {
    final outbounds = await api.profileOutbounds(
      await appPath.getProfilePath(id.toString()),
    );
    return {
      'proxies': [
        for (final item in outbounds.proxies)
          {'name': item.name, 'type': item.type},
      ],
      'proxy-groups': [
        for (final item in outbounds.proxyGroups)
          {'name': item.name, 'type': item.type},
      ],
    };
  }

  Future<Map<String, dynamic>?> getProxyDefinition(String name) {
    return api.proxyDefinition(name);
  }

  Future<List<ChainReport>> getChainReport() => api.chainReport();

  Future<ChainInspection> inspectChain(InspectChainParams params) =>
      api.inspectChain(params);

  Future<String> buildProfile(SetupBase base) async {
    return api.buildProfileText(base);
  }

  Future<({ProfileBase base, String path})> getProfileBase(int id) async {
    final path = await appPath.getProfilePath(id.toString());
    final base = profileBaseOf(await api.inspectProfile(path));
    final config = Map<String, dynamic>.from(base.config)..remove('rule');
    return (base: base.copyWith(config: config), path: path);
  }

  Future<Traffic> getTraffic(bool onlyStatisticsProxy) async {
    return sandbox?.traffic() ??
        await api.traffic(onlyStatisticsProxy: onlyStatisticsProxy);
  }

  Future<Traffic> getTotalTraffic(bool onlyStatisticsProxy) async {
    return sandbox?.totalTraffic() ??
        api.totalTraffic(onlyStatisticsProxy: onlyStatisticsProxy);
  }

  Future<void> setTelegramProxy(
    TelegramProxyProps props, {
    required String notificationTitle,
    required String notificationStop,
  }) => api.setTelegramProxy(
    props,
    notificationTitle: notificationTitle,
    notificationStop: notificationStop,
  );

  Future<TelegramProxyState?> getTelegramProxy() => api.getTelegramProxy();

  Future<String> telegramProxySelfTest(int dc) => api.telegramProxySelfTest(dc);

  Future<CoreMemoryStats?> getMemoryStats() async {
    return api.memoryStats();
  }

  Future<ExtensionCatalog> getExtensions() => api.extensions();

  Future<List<ExtensionDescription>> describeExtensions(List<String> links) =>
      api.describeExtensions(links);

  Future<ExtensionCatalog> refreshExtensionCatalog() =>
      api.refreshExtensionCatalog();

  Future<ExtensionInfo> installExtension(String id) => api.installExtension(id);

  Future<ExtensionInfo> installLocalExtension(String path) =>
      api.installLocalExtension(path);

  Future<void> removeExtension(String id) => api.removeExtension(id);

  Future<void> retryExtension(String id) => api.retryExtension(id);

  void resetTraffic() {
    api.resetTrafficLegacy();
  }

  void startLog() {
    api.startLog();
  }

  void stopLog() {
    api.stopLog();
  }

  Future<void> requestGc() async {
    await api.releaseMemory();
  }

  Future<void> crash() async {
    await api.debugCrash();
  }

  Future<String> clearEffect(int profileId) async {
    return api.clearEffectMessage(profileId);
  }
}

final coreController = CoreController();
