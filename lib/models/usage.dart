import 'package:freezed_annotation/freezed_annotation.dart';

@immutable
class UsageEntry {
  const UsageEntry({
    required this.slot,
    required this.app,
    required this.domain,
    required this.host,
    required this.node,
    required this.direct,
    required this.up,
    required this.down,
  });

  final int slot;
  final String app;
  final String domain;
  final String host;
  final String node;
  final bool direct;
  final int up;
  final int down;

  factory UsageEntry.fromJson(Map<String, dynamic> json) => UsageEntry(
    slot: json['slot'] as int,
    app: json['app'] as String,
    domain: json['domain'] as String,
    host: json['host'] as String,
    node: json['node'] as String,
    direct: json['direct'] as bool,
    up: json['up'] as int,
    down: json['down'] as int,
  );
}

@immutable
class UsageBatch {
  const UsageBatch({this.id = 0, this.entries = const []});

  final int id;
  final List<UsageEntry> entries;

  factory UsageBatch.fromJson(Map<String, dynamic> json) => UsageBatch(
    id: json['id'] as int,
    entries: [
      for (final item in json['entries'] as List? ?? const [])
        UsageEntry.fromJson(Map<String, dynamic>.from(item as Map)),
    ],
  );
}
