import 'package:flutter/foundation.dart';

List<String> _strings(Object? value) => value is List
    ? value.whereType<String>().toList(growable: false)
    : const [];

List<int> _ints(Object? value) => value is List
    ? value
          .whereType<num>()
          .map((value) => value.toInt())
          .toList(growable: false)
    : const [];

@immutable
class ExtensionArtifact {
  final String target;
  final String url;
  final String sha256;
  final int size;
  final String package;
  final String signingCertSha256;

  const ExtensionArtifact({
    required this.target,
    required this.url,
    this.sha256 = '',
    this.size = 0,
    this.package = '',
    this.signingCertSha256 = '',
  });

  factory ExtensionArtifact.fromJson(Map<String, Object?> json) =>
      ExtensionArtifact(
        target: json['target']?.toString() ?? '',
        url: json['url']?.toString() ?? '',
        sha256: json['sha256']?.toString() ?? '',
        size: (json['size'] as num?)?.toInt() ?? 0,
        package: json['package']?.toString() ?? '',
        signingCertSha256: json['signingCertSha256']?.toString() ?? '',
      );
}

@immutable
class ExtensionInfo {
  final String id;
  final String name;
  final String version;
  final List<int> protocol;
  final List<String> schemes;
  final bool udp;
  final String license;
  final String upstream;
  final String maturity;
  final List<ExtensionArtifact> artifacts;
  final bool installed;
  final bool verified;
  final int processes;
  final String readiness;
  final String lastError;

  const ExtensionInfo({
    required this.id,
    this.name = '',
    this.version = '',
    this.protocol = const [],
    this.schemes = const [],
    this.udp = false,
    this.license = '',
    this.upstream = '',
    this.maturity = '',
    this.artifacts = const [],
    this.installed = false,
    this.verified = false,
    this.processes = 0,
    this.readiness = 'idle',
    this.lastError = '',
  });

  factory ExtensionInfo.fromJson(
    Map<String, Object?> json, {
    bool installed = false,
  }) => ExtensionInfo(
    id: json['id']?.toString() ?? '',
    name: json['name']?.toString() ?? '',
    version: json['version']?.toString() ?? '',
    protocol: _ints(json['protocol']),
    schemes: _strings(json['schemes']),
    udp: json['udp'] as bool? ?? false,
    license: json['license']?.toString() ?? '',
    upstream: json['upstream']?.toString() ?? '',
    maturity: json['maturity']?.toString() ?? '',
    artifacts: [
      for (final item in json['artifacts'] as List? ?? const [])
        if (item is Map) ExtensionArtifact.fromJson(Map.from(item)),
    ],
    installed: installed,
    verified: json['verified'] as bool? ?? false,
    processes: (json['processes'] as num?)?.toInt() ?? 0,
    readiness: json['readiness']?.toString() ?? 'idle',
    lastError: json['lastError']?.toString() ?? '',
  );
}

@immutable
class ExtensionCatalog {
  final List<ExtensionInfo> available;
  final List<ExtensionInfo> installed;
  final bool verified;
  final String error;

  const ExtensionCatalog({
    this.available = const [],
    this.installed = const [],
    this.verified = false,
    this.error = '',
  });

  factory ExtensionCatalog.fromJson(Map<String, Object?> json) =>
      ExtensionCatalog(
        available: [
          for (final item in json['available'] as List? ?? const [])
            if (item is Map) ExtensionInfo.fromJson(Map.from(item)),
        ],
        installed: [
          for (final item in json['installed'] as List? ?? const [])
            if (item is Map)
              ExtensionInfo.fromJson(Map.from(item), installed: true),
        ],
        verified: json['verified'] as bool? ?? false,
        error: json['error']?.toString() ?? '',
      );
}

@immutable
class ExtensionDescription {
  final String link;
  final String extension;
  final String name;
  final String server;
  final bool udp;
  final String error;

  const ExtensionDescription({
    required this.link,
    this.extension = '',
    this.name = '',
    this.server = '',
    this.udp = false,
    this.error = '',
  });

  factory ExtensionDescription.fromJson(Map<String, Object?> json) =>
      ExtensionDescription(
        link: json['link']?.toString() ?? '',
        extension: json['extension']?.toString() ?? '',
        name: json['name']?.toString() ?? '',
        server: json['server']?.toString() ?? '',
        udp: json['udp'] as bool? ?? false,
        error: json['error']?.toString() ?? '',
      );

  Map<String, Object?> toJson() => {
    'link': link,
    'extension': extension,
    'name': name,
    'server': server,
    'udp': udp,
    'error': error,
  };
}

int compareExtensionVersions(String a, String b) {
  final left = a.split('.');
  final right = b.split('.');
  for (var index = 0; index < left.length || index < right.length; index++) {
    final l = index < left.length ? left[index] : '';
    final r = index < right.length ? right[index] : '';
    final ln = int.tryParse(l);
    final rn = int.tryParse(r);
    if (ln != null && rn != null && ln != rn) return ln.compareTo(rn);
    if (ln == null || rn == null) {
      final compared = l.compareTo(r);
      if (compared != 0) return compared;
    }
  }
  return 0;
}
