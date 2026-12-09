import 'dart:convert';
import 'dart:io';

import 'package:rainclash/common/cidr.dart';
import 'package:rainclash/models/work_network.dart';

enum WorkInputFailure {
  invalid,
  unsupported,
  missing,
  coverageRequired,
  tooLarge,
}

final class WorkInputException implements Exception {
  const WorkInputException(this.failure, this.field);

  final WorkInputFailure failure;
  final String field;

  @override
  String toString() => 'WorkInputException(${failure.name}, $field)';
}

List<int> workKeyBytes(String value, String field) {
  try {
    final bytes = base64.decode(value);
    if (bytes.length == 32 &&
        bytes.any((byte) => byte != 0) &&
        base64.encode(bytes) == value) {
      return bytes;
    }
  } on FormatException {
    // Decoder errors contain the input, which can be a private key.
  }
  throw WorkInputException(WorkInputFailure.invalid, field);
}

InternetAddress? workAddress(String value) {
  if (value.contains('%') || value.trim() != value) return null;
  final address = InternetAddress.tryParse(value);
  if (address == null) return null;
  final raw = address.rawAddress;
  if (raw.length == 16 &&
      raw.take(10).every((byte) => byte == 0) &&
      raw[10] == 255 &&
      raw[11] == 255) {
    return null;
  }
  if (!value.contains(':') && address.address != value) return null;
  return address;
}

String workSuffix(String value) {
  final name = value.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  if (name.isEmpty || name.length > 253 || workAddress(name) != null) {
    throw const WorkInputException(WorkInputFailure.invalid, 'DNS suffix');
  }
  final label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
  if (!name.split('.').every(label.hasMatch)) {
    throw const WorkInputException(WorkInputFailure.invalid, 'DNS suffix');
  }
  return name;
}

List<String> workPrefixes(Iterable<String> values, String field) {
  final list = values.toList();
  for (final value in list) {
    final host = value.split('/').first;
    if (!isCidr(value) || workAddress(host) == null) {
      throw WorkInputException(WorkInputFailure.invalid, field);
    }
  }
  return subtractCidrs(list, const []);
}

WorkCoverage normalizeWorkCoverage(WorkCoverage coverage) {
  if (coverage.addresses.length + coverage.suffixes.length > 1024) {
    throw const WorkInputException(WorkInputFailure.tooLarge, 'Work policy');
  }
  final suffixes = coverage.suffixes.map(workSuffix).toSet().toList()..sort();
  return WorkCoverage(
    addresses: workPrefixes(coverage.addresses, 'Work CIDR'),
    suffixes: suffixes,
  );
}

({String host, int port}) workEndpoint(String value) {
  try {
    final uri = Uri.tryParse('udp://$value');
    if (uri != null &&
        uri.userInfo.isEmpty &&
        uri.path.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        uri.hasPort &&
        uri.port >= 1 &&
        uri.port <= 65535) {
      final host = uri.host.replaceAll(RegExp(r'^\[|\]$'), '');
      final canonicalHost = workAddress(host)?.address ?? workSuffix(host);
      return (host: canonicalHost, port: uri.port);
    }
  } on FormatException {
    // URI errors can include the supplied endpoint.
  } on WorkInputException {
    throw const WorkInputException(WorkInputFailure.invalid, 'Endpoint');
  }
  throw const WorkInputException(WorkInputFailure.invalid, 'Endpoint');
}

void _validateProbe(WorkNetworkConfig config, WorkCoverage coverage) {
  const invalid = WorkInputException(WorkInputFailure.invalid, 'Work probe');
  if (config.probeStatus < 100 || config.probeStatus > 599) throw invalid;
  if (config.probeUrl.isEmpty) return;
  try {
    final uri = Uri.tryParse(config.probeUrl);
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.userInfo.isNotEmpty ||
        uri.host.isEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.port < 1 ||
        uri.port > 65535) {
      throw invalid;
    }
    final host = uri.host.replaceAll(RegExp(r'^\[|\]$'), '');
    final ip = workAddress(host);
    if (ip != null) {
      final prefix = '${ip.address}/${ip.rawAddress.length * 8}';
      if (subtractCidrs([prefix], coverage.addresses).isEmpty) return;
    } else {
      final name = workSuffix(host);
      if (coverage.suffixes.any(
        (suffix) => name == suffix || name.endsWith('.$suffix'),
      )) {
        return;
      }
    }
  } on FormatException {
    throw invalid;
  } on WorkInputException {
    throw invalid;
  }
  throw invalid;
}

void validateWorkConfig(WorkNetworkConfig config) {
  workKeyBytes(config.peerPublicKey, 'PublicKey');
  final endpoint = workEndpoint(config.endpoint);
  final resolver = workAddress(config.resolver);
  if (resolver == null) {
    throw const WorkInputException(WorkInputFailure.invalid, 'DNS');
  }
  if (config.localAddresses.isEmpty || config.localAddresses.length > 2) {
    throw const WorkInputException(WorkInputFailure.invalid, 'Address');
  }
  final families = <InternetAddressType>{};
  for (final value in config.localAddresses) {
    workPrefixes([value], 'Address');
    if (!families.add(workAddress(value.split('/').first)!.type)) {
      throw const WorkInputException(WorkInputFailure.unsupported, 'Address');
    }
  }
  final allowed = workPrefixes(config.allowedIPs, 'AllowedIPs');
  final resolverPrefix =
      '${resolver.address}/${resolver.rawAddress.length * 8}';
  if (subtractCidrs([resolverPrefix], allowed).isNotEmpty) {
    throw const WorkInputException(
      WorkInputFailure.invalid,
      'DNS / AllowedIPs',
    );
  }
  if (!families.contains(resolver.type)) {
    throw const WorkInputException(WorkInputFailure.missing, 'Address / DNS');
  }
  final coverage = normalizeWorkCoverage(config.coverage);
  if (coverage.isEmpty) {
    throw const WorkInputException(
      WorkInputFailure.coverageRequired,
      'Work policy',
    );
  }
  if (subtractCidrs(coverage.addresses, allowed).isNotEmpty) {
    throw const WorkInputException(
      WorkInputFailure.invalid,
      'Work CIDR / AllowedIPs',
    );
  }
  for (final prefix in coverage.addresses) {
    if (!families.contains(workAddress(prefix.split('/').first)!.type)) {
      throw const WorkInputException(
        WorkInputFailure.missing,
        'Address / Work CIDR',
      );
    }
  }
  _validateProbe(config, coverage);
  final endpointIP = workAddress(endpoint.host);
  if (endpointIP != null) {
    final prefix = '${endpointIP.address}/${endpointIP.rawAddress.length * 8}';
    if (subtractCidrs([prefix], coverage.addresses).isEmpty) {
      throw const WorkInputException(
        WorkInputFailure.invalid,
        'Endpoint / Work CIDR',
      );
    }
  } else if (coverage.suffixes.any(
    (suffix) =>
        endpoint.host.toLowerCase() == suffix ||
        endpoint.host.toLowerCase().endsWith('.$suffix'),
  )) {
    throw const WorkInputException(
      WorkInputFailure.invalid,
      'Endpoint / DNS suffix',
    );
  }
  if (config.mtu < 1280 || config.mtu > 9000) {
    throw const WorkInputException(WorkInputFailure.invalid, 'MTU');
  }
  if (config.persistentKeepalive < 0 || config.persistentKeepalive > 65535) {
    throw const WorkInputException(
      WorkInputFailure.invalid,
      'PersistentKeepalive',
    );
  }
}
