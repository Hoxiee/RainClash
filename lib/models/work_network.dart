import 'package:freezed_annotation/freezed_annotation.dart';

part 'generated/work_network.freezed.dart';
part 'generated/work_network.g.dart';

@freezed
abstract class WorkCoverage with _$WorkCoverage {
  const WorkCoverage._();

  const factory WorkCoverage({
    @Default([]) List<String> addresses,
    @Default([]) List<String> suffixes,
  }) = _WorkCoverage;

  factory WorkCoverage.fromJson(Map<String, Object?> json) =>
      _$WorkCoverageFromJson(json);

  bool get isEmpty => addresses.isEmpty && suffixes.isEmpty;
}

@freezed
abstract class WorkNetworkConfig with _$WorkNetworkConfig {
  const factory WorkNetworkConfig({
    required String endpoint,
    required String resolver,
    required String peerPublicKey,
    required List<String> localAddresses,
    required List<String> allowedIPs,
    required WorkCoverage coverage,
    @Default(1420) int mtu,
    @Default(0) int persistentKeepalive,
    @Default('') String probeUrl,
    @Default(204) int probeStatus,
  }) = _WorkNetworkConfig;

  factory WorkNetworkConfig.fromJson(Map<String, Object?> json) =>
      _$WorkNetworkConfigFromJson(json);
}

@freezed
abstract class WorkNetwork with _$WorkNetwork {
  const factory WorkNetwork({
    required String id,
    required String name,
    required WorkNetworkConfig config,
    required int createdAtMillis,
    @Default(1) int revision,
  }) = _WorkNetwork;

  factory WorkNetwork.fromJson(Map<String, Object?> json) =>
      _$WorkNetworkFromJson(json);
}

@freezed
abstract class WorkDeviceRegistration with _$WorkDeviceRegistration {
  const factory WorkDeviceRegistration({
    required String id,
    required String networkId,
    required String publicKey,
    required String secretRef,
    required int createdAtMillis,
  }) = _WorkDeviceRegistration;

  factory WorkDeviceRegistration.fromJson(Map<String, Object?> json) =>
      _$WorkDeviceRegistrationFromJson(json);
}

@freezed
abstract class WorkTransition with _$WorkTransition {
  const factory WorkTransition({
    required int generation,
    required String tun,
    required int interfaceId,
    required String resolver,
    required WorkCoverage a,
    required WorkCoverage b,
    @Default('') String peerDigest,
  }) = _WorkTransition;

  factory WorkTransition.fromJson(Map<String, Object?> json) =>
      _$WorkTransitionFromJson(json);
}

@freezed
abstract class WorkIntent with _$WorkIntent {
  const factory WorkIntent({
    required WorkTransition transition,
    required int requestedAtMillis,
    String? networkId,
    String? deviceId,
    int? networkRevision,
    @Default('') String endpoint,
  }) = _WorkIntent;

  factory WorkIntent.fromJson(Map<String, Object?> json) =>
      _$WorkIntentFromJson(json);
}
