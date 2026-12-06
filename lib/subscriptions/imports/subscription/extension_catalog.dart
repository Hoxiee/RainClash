library;

import 'package:rainclash/models/models.dart'
    show ExtensionDescription, ExtensionInfo;

class ExtensionEntry {
  const ExtensionEntry({
    required this.id,
    required this.name,
    required this.schemes,
    this.udp = false,
    this.nameInFragment = true,
  });

  final String id;
  final String name;
  final List<String> schemes;
  final bool udp;
  final bool nameInFragment;

  factory ExtensionEntry.fromJson(Map<String, Object?> json) => ExtensionEntry(
    id: json['id']?.toString() ?? '',
    name: json['name']?.toString() ?? '',
    schemes: [
      for (final scheme in json['schemes'] as List? ?? const [])
        if (scheme is String) scheme,
    ],
    udp: json['udp'] as bool? ?? false,
    nameInFragment: json['nameInFragment'] as bool? ?? true,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'schemes': schemes,
    'udp': udp,
    'nameInFragment': nameInFragment,
  };
}

const bundledExtensions = [
  ExtensionEntry(
    id: 'openflux',
    name: 'OpenFlux',
    schemes: ['openflux'],
    udp: true,
  ),
  ExtensionEntry(id: 'qwdtt', name: 'qWDTT', schemes: ['qwdtt'], udp: true),
  ExtensionEntry(id: 'naive', name: 'NaiveProxy', schemes: ['naive+https']),
  ExtensionEntry(
    id: 'olcrtc',
    name: 'olcRTC',
    schemes: ['olcrtc'],
    nameInFragment: false,
  ),
];

final _bundledByID = {for (final entry in bundledExtensions) entry.id: entry};

List<ExtensionEntry> _catalog = bundledExtensions;

/// The runtime catalog, with the bundled snapshot as the offline fallback.
List<ExtensionEntry> get extensionCatalog => _catalog;

void updateExtensionCatalog(Iterable<ExtensionEntry> entries) {
  final merged = {..._bundledByID};
  for (final entry in entries) {
    merged[entry.id] = entry;
  }
  _catalog = List.unmodifiable(merged.values);
}

void resetExtensionCatalog() {
  _catalog = bundledExtensions;
}

List<ExtensionEntry> extensionEntriesOf({
  required Iterable<ExtensionInfo> installed,
  required Iterable<ExtensionInfo> available,
}) {
  final local = {for (final entry in installed) entry.id: entry};
  final catalog = {for (final entry in available) entry.id: entry};
  final ids = {...local.keys, ...catalog.keys};
  return [
    for (final id in ids)
      if ((catalog[id] ?? local[id]) case final entry?)
        ExtensionEntry(
          id: id,
          name: entry.name.isNotEmpty
              ? entry.name
              : local[id]?.name.isNotEmpty == true
              ? local[id]!.name
              : id,
          schemes: entry.schemes.isNotEmpty
              ? entry.schemes
              : local[id]?.schemes ?? const [],
          udp: catalog[id]?.udp ?? local[id]?.udp ?? false,
          nameInFragment: _bundledByID[id]?.nameInFragment ?? true,
        ),
  ];
}

String _fragmentName(String link) {
  final hash = link.indexOf('#');
  return hash < 0 ? '' : _decodeName(link.substring(hash + 1));
}

String _decodeName(String value) {
  try {
    return Uri.decodeComponent(value).trim();
  } on ArgumentError {
    return value.trim();
  }
}

/// The protocol a node shows as its type: an extension node names the
/// protocol it runs instead of the generic `extension` type.
String proxyTypeLabel(
  String type,
  String? extension, {
  List<ExtensionEntry>? catalog,
}) {
  if (extension == null || extension.isEmpty) return type;
  for (final entry in catalog ?? _catalog) {
    if (entry.id == extension) return entry.name;
  }
  return extension;
}

ExtensionEntry? extensionForScheme(
  String? scheme, {
  List<ExtensionEntry>? catalog,
}) {
  if (scheme == null) return null;
  for (final entry in catalog ?? _catalog) {
    if (entry.schemes.contains(scheme)) return entry;
  }
  return null;
}

/// [count] numbers unnamed nodes of this extension within one import.
Map<String, Object?> extensionNode(
  ExtensionEntry extension,
  String link,
  int count, {
  ExtensionDescription? description,
}) {
  final described = description?.name.trim() ?? '';
  final name = described.isNotEmpty
      ? described
      : extension.nameInFragment
      ? _fragmentName(link)
      : '';
  final udp = description?.extension == extension.id
      ? description!.udp
      : extension.udp;
  return {
    'name': name.isEmpty ? '${extension.name} $count' : name,
    'type': 'extension',
    'extension': extension.id,
    if (udp) 'udp': true,
    'link': link,
  };
}
