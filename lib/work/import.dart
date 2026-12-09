import 'dart:convert';

import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/work/credentials.dart';
import 'package:rainclash/work/validation.dart';

final class WorkWireGuardImport {
  const WorkWireGuardImport(this.config, this.credentials);

  final WorkNetworkConfig config;
  final WorkCredentials credentials;

  @override
  String toString() => 'WorkWireGuardImport(<redacted>)';
}

WorkWireGuardImport parseWorkWireGuard(
  String source, {
  WorkCoverage? coverage,
  String probeUrl = '',
  int probeStatus = 204,
}) {
  if (source.length > 65536 || utf8.encode(source).length > 65536) {
    throw const WorkInputException(WorkInputFailure.tooLarge, 'WireGuard');
  }
  final fields = <String, String>{};
  var section = '';
  var peerCount = 0;
  var interfaceCount = 0;
  const supported = {
    'Interface': {'PrivateKey', 'Address', 'DNS', 'MTU'},
    'Peer': {
      'PublicKey',
      'PresharedKey',
      'Endpoint',
      'AllowedIPs',
      'PersistentKeepalive',
    },
  };
  for (final line in const LineSplitter().convert(source)) {
    final text = line.split('#').first.trim();
    if (text.isEmpty) continue;
    if (text.startsWith('[')) {
      if (text == '[Interface]' && ++interfaceCount == 1 && peerCount == 0) {
        section = 'Interface';
      } else if (text == '[Peer]' && ++peerCount == 1 && interfaceCount == 1) {
        section = 'Peer';
      } else {
        throw const WorkInputException(
          WorkInputFailure.unsupported,
          'WireGuard section',
        );
      }
      continue;
    }
    final separator = text.indexOf('=');
    if (separator < 1 || section.isEmpty) {
      throw const WorkInputException(WorkInputFailure.invalid, 'WireGuard');
    }
    final field = text.substring(0, separator).trim();
    if (!supported[section]!.contains(field)) {
      final safe = RegExp(r'^[A-Za-z]{1,32}$').hasMatch(field)
          ? field
          : 'WireGuard field';
      throw WorkInputException(WorkInputFailure.unsupported, safe);
    }
    final value = text.substring(separator + 1).trim();
    if (value.isEmpty) {
      throw WorkInputException(WorkInputFailure.missing, field);
    }
    if (fields.containsKey(field)) {
      if (!{'Address', 'DNS', 'AllowedIPs'}.contains(field)) {
        throw WorkInputException(WorkInputFailure.invalid, field);
      }
      fields[field] = '${fields[field]},$value';
    } else {
      fields[field] = value;
    }
  }
  if (interfaceCount != 1 || peerCount != 1) {
    throw const WorkInputException(
      WorkInputFailure.missing,
      'WireGuard section',
    );
  }
  String required(String field) {
    final value = fields[field];
    if (value == null) {
      throw WorkInputException(WorkInputFailure.missing, field);
    }
    return value;
  }

  List<String> list(String field) =>
      required(field).split(',').map((s) => s.trim()).toList();
  int number(String field, int fallback) {
    if (!fields.containsKey(field)) return fallback;
    final value = fields[field]!;
    final parsed = int.tryParse(value);
    if (parsed == null || !RegExp(r'^\d+$').hasMatch(value)) {
      throw WorkInputException(WorkInputFailure.invalid, field);
    }
    return parsed;
  }

  final credentials = WorkCredentials(
    privateKey: required('PrivateKey'),
    presharedKey: fields['PresharedKey'] ?? '',
  );
  final dns = list('DNS');
  final resolvers = dns.where((value) => workAddress(value) != null).toList();
  if (resolvers.length != 1) {
    throw const WorkInputException(WorkInputFailure.unsupported, 'DNS');
  }
  final allowed = workPrefixes(list('AllowedIPs'), 'AllowedIPs');
  final defaultPolicy = WorkCoverage(
    addresses: allowed.where((value) => !value.endsWith('/0')).toList(),
    suffixes: dns.where((value) => workAddress(value) == null).toList(),
  );
  final config = WorkNetworkConfig(
    endpoint: required('Endpoint'),
    resolver: resolvers.single,
    peerPublicKey: required('PublicKey'),
    localAddresses: list('Address'),
    allowedIPs: allowed,
    coverage: normalizeWorkCoverage(coverage ?? defaultPolicy),
    mtu: number('MTU', 1420),
    persistentKeepalive: number('PersistentKeepalive', 0),
    probeUrl: probeUrl,
    probeStatus: probeStatus,
  );
  validateWorkConfig(config);
  return WorkWireGuardImport(config, credentials);
}
