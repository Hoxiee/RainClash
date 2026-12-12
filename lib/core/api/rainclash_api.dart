import 'package:rainclash/models/models.dart';
import 'package:rainclash/models/speed_test.dart';
import 'package:rainclash/subscriptions/metadata/provider_policy.dart';
import 'package:rainclash/subscriptions/transport/transport.dart';

import 'dto.dart';
import 'core_api.dart';

/// The operations rain-core offers beyond Concord's JSON-RPC surface.
///
/// They stay typed in the app's models because the Rust core is being brought
/// to parity method by method; each one moves to [CoreApi] once both cores
/// answer it.
abstract interface class RainClashCoreApi implements CoreApi {
  Future<void> dispose();
  Future<bool> get isInitialized;

  Future<CoreInfo?> coreInfo();

  Future<ExtensionCatalog> extensions();

  Future<List<ExtensionDescription>> describeExtensions(List<String> links);

  Future<ExtensionCatalog> refreshExtensionCatalog();

  Future<ExtensionInfo> installExtension(String id);

  Future<ExtensionInfo> installLocalExtension(String path);

  Future<void> removeExtension(String id);

  Future<void> retryExtension(String id);

  Future<ProviderGlobalNodes> providerGlobalNodes(String path);

  Future<List<ChainReport>> chainReport();

  Future<ChainInspection> inspectChain(InspectChainParams params);

  Future<SubscriptionResponse> fetchSubscription(
    String requestId,
    Uri url, {
    Map<String, String> headers,
    Duration timeout,
    int maxBytes,
    bool protected,
    bool bypass,
  });

  Future<bool> cancelSubscriptionFetch(String requestId);

  Future<ProbeResult?> probe(ProbeParams params);

  Future<OutboundIpResult?> outboundIpResult(OutboundIpParams params);

  Future<List<ServiceCheckItem>> serviceCheck(ServiceCheckParams params);

  Future<ClockSkewResult?> clockSkew(ClockSkewParams params);

  Future<ReachResult?> reach(ReachParams params);

  Future<DialDirectResult?> dialDirect(DialDirectParams params);

  Future<bool> startSpeedTest(
    SpeedTestSettings settings, {
    required String requestId,
    required String proxyName,
    required bool direct,
  });

  Future<Map<String, dynamic>?> getSpeedTest(String requestId);

  Future<bool> cancelSpeedTest(String requestId);

  Future<List<SpeedTestServer>> speedTestServers({
    required String requestId,
    required String proxyName,
    required bool direct,
    required bool useSystemDns,
    String search,
  });

  Future<SiteLockReport?> setSiteLocks(
    List<SiteLock> locks, {
    String? profileScope,
  });

  Future<SiteLockReport?> siteLockStatus({String? profileScope});

  Future<SiteLockPolicy?> siteLockPolicy({String known});

  Future<List<SiteLockExitCandidate>?> siteLockExits({String? profileScope});

  Future<RcxStatus> rcxSetPolicy(RcxUserLayer layer);

  Future<RcxStatus> rcxStatus();

  Future<RcxExplanation> rcxExplain(String group);

  Future<List<RcxJournalEntry>> rcxJournal({
    int cursor,
    String? group,
    int limit,
  });

  Future<RcxDecision> rcxAction({
    required String group,
    required RcxAction action,
    String? node,
    bool here,
  });

  Future<bool> rcxHints(Map<String, Object?> hints);

  Future<List<RcxProfileInfo>> rcxProfiles();

  Future<RcxStudioResult> rcxStudio(Map<String, Object?> request);

  Future<bool> startListener();

  Future<bool> stopListener();

  Future<bool> setOnDemandPaused(bool paused, {required bool fullStop});

  Future<void> setTelegramProxy(
    TelegramProxyProps props, {
    required String notificationTitle,
    required String notificationStop,
  });

  Future<TelegramProxyState?> getTelegramProxy();

  Future<String> telegramProxySelfTest(int dc);

  Future<String> updateExternalProviderMessage(String name);

  Future<String> sideLoadExternalProviderMessage(String name, String data);

  Future<String> updateGeoData(String type);

  Future<ProxiesData> proxyData();

  Future<ChangeProxyResult> changeProxy(ChangeProxyParams params);

  Future<RouteSnapshot?> setRouteWatch(bool watch);

  Future<RouteCheck?> checkRoutesLegacy(CheckRoutesParams params);

  Future<String> updateConfig(UpdateParams params);

  Future<String> setupConfig(SetupParams params);

  Future<Traffic> traffic({required bool onlyStatisticsProxy});

  Future<Traffic> totalTraffic({required bool onlyStatisticsProxy});

  Future<CoreMemoryStats?> memoryStats();

  Future<void> resetTrafficLegacy();

  Future<UsageBatch> takeUsage();

  Future<void> ackUsage(int id);

  Future<void> stopUsage();

  Future<void> startLog();

  Future<void> stopLog();

  Future<int> connectionCount();

  Future<void> resetConnections();

  Future<String> clearEffectMessage(int profileId);

  Future<String> dumpRuleSetText(String path);

  Future<String> buildProfileText(SetupBase base);

  Future<List<TrackerInfo>> connections();

  Future<Delay?> delay(String url, String proxyName, Duration timeout);
}
