import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/models.dart';

import 'core_api.dart';
import 'mapping.dart';

/// [CoreApi] answers in wire types; these read them as the app's models.
extension ModelApi on CoreApi {
  Future<CoreCapabilities> getCapabilities() async =>
      capabilitiesOf(await capabilities());

  Future<CoreMemoryStats> getMemoryStats() async => memoryOf(await stats());

  Future<List<ExternalProvider>> getExternalProviders() async => [
    for (final info in await providers()) providerOf(info),
  ];

  Future<ExternalProvider?> getExternalProvider(String name) async {
    final info = await provider(name);
    return info == null ? null : providerOf(info);
  }

  Future<RuleSetInfo> compileRules(String name, {String? url}) async {
    final info = await compileRuleSet(name, url: url);
    return (
      behavior: RuleProviderBehavior.values.byName(info.behavior),
      format: RuleProviderFormat.values.byName(info.format),
    );
  }

  Future<String> dumpRules(String profilePath) async =>
      (await dumpRuleSet(profilePath)).text ?? '';

  Future<OutboundIpResult> probeOutboundIp(
    OutboundIpParams params, {
    Duration? guard,
  }) async => outboundIpResultOf(
    await outboundIp(
      params.proxyName,
      params.urls,
      timeout: params.timeout,
      guard: guard,
    ),
  );

  Future<List<ServiceCheckItem>> probeServices(
    ServiceCheckParams params, {
    Duration? guard,
  }) async => [
    for (final item in await checkServices(
      params.proxyName,
      params.names,
      timeout: params.timeout,
      guard: guard,
    ))
      serviceCheckItemOf(item),
  ];
}
