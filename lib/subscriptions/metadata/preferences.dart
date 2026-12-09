import 'package:collection/collection.dart';

import '../compatibility/clients.dart';
import '../transport/header_policy.dart';

class SubscriptionPreferences {
  const SubscriptionPreferences({
    this.headers = const {},
    this.intervalOverride = false,
    this.deviceLimitReached = false,
    this.trustedOrigins = const [],
    this.client = const SubscriptionClientSettings(),
  });

  final Map<String, String> headers;
  final bool intervalOverride;
  final bool deviceLimitReached;
  final List<String> trustedOrigins;
  final SubscriptionClientSettings client;

  SubscriptionPreferences copyWith({
    Map<String, String>? headers,
    bool? intervalOverride,
    bool? deviceLimitReached,
    List<String>? trustedOrigins,
    SubscriptionClientSettings? client,
  }) => SubscriptionPreferences(
    headers: headers ?? this.headers,
    intervalOverride: intervalOverride ?? this.intervalOverride,
    deviceLimitReached: deviceLimitReached ?? this.deviceLimitReached,
    trustedOrigins: trustedOrigins ?? this.trustedOrigins,
    client: client ?? this.client,
  );

  Map<String, Object?> toJson() => {
    'headers': headers,
    'intervalOverride': intervalOverride,
    if (deviceLimitReached) 'deviceLimitReached': true,
    'trustedOrigins': trustedOrigins,
    'client': client.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is SubscriptionPreferences &&
      const MapEquality<String, String>().equals(headers, other.headers) &&
      intervalOverride == other.intervalOverride &&
      deviceLimitReached == other.deviceLimitReached &&
      const ListEquality<String>().equals(
        trustedOrigins,
        other.trustedOrigins,
      ) &&
      client.preset == other.client.preset &&
      client.customUserAgent == other.client.customUserAgent &&
      const DeepCollectionEquality().equals(
        client.importPolicy.toJson(),
        other.client.importPolicy.toJson(),
      );

  @override
  int get hashCode => Object.hash(
    const MapEquality<String, String>().hash(headers),
    intervalOverride,
    deviceLimitReached,
    const ListEquality<String>().hash(trustedOrigins),
    client.preset,
    client.customUserAgent,
    const DeepCollectionEquality().hash(client.importPolicy.toJson()),
  );

  factory SubscriptionPreferences.safeFromJson(Object? json) {
    if (json is! Map) return const SubscriptionPreferences();
    Map<String, String> headers;
    List<String> trustedOrigins;
    try {
      headers = validateSubscriptionHeaders(
        Map<String, String>.from(json['headers'] as Map? ?? const {}),
      );
    } on Object {
      headers = const {};
    }
    try {
      trustedOrigins = (json['trustedOrigins'] as List? ?? const [])
          .whereType<String>()
          .take(64)
          .toList(growable: false);
    } on Object {
      trustedOrigins = const [];
    }
    return SubscriptionPreferences(
      headers: headers,
      intervalOverride: json['intervalOverride'] as bool? ?? false,
      deviceLimitReached: json['deviceLimitReached'] == true,
      trustedOrigins: trustedOrigins,
      client: SubscriptionClientSettings.safeFromJson(json['client']),
    );
  }
}
