import 'dart:async';

import 'package:rainclash/common/common.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/l10n/l10n.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/state.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/ui/ui.dart';
import 'package:rainclash/widgets/settings/setting_target.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

class ExtensionsView extends ConsumerStatefulWidget {
  const ExtensionsView({super.key});

  @override
  ConsumerState<ExtensionsView> createState() => _ExtensionsViewState();
}

class _ExtensionsViewState extends ConsumerState<ExtensionsView> {
  final _busy = <String>{};

  Future<void> _run(String id, Future<void> Function() action) async {
    if (_busy.contains(id)) return;
    setState(() => _busy.add(id));
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy.remove(id));
    }
  }

  Future<void> _refresh() => globalState.safeRun(
    () => ref.read(extensionsProvider.notifier).refresh(),
    title: context.appLocalizations.extensionsRefresh,
    silence: false,
  );

  Future<void> _install(String id) => _run(id, () async {
    await globalState.safeRun(
      () => ref.read(extensionsProvider.notifier).install(id),
      title: context.appLocalizations.extensionsInstall,
      silence: false,
    );
  });

  Future<void> _installLocal() async {
    final file = await globalState.safeRun(picker.pickerFile);
    final path = file?.path;
    if (path == null || !mounted) return;
    await _run('local', () async {
      await globalState.safeRun(
        () => ref.read(extensionsProvider.notifier).installLocal(path),
        title: context.appLocalizations.extensionsInstallLocal,
        silence: false,
      );
    });
  }

  Future<void> _remove(ExtensionInfo info) async {
    final l = context.appLocalizations;
    final name = info.name.isEmpty ? info.id : info.name;
    final confirmed = await dialogs.showMessage(
      title: l.extensionsRemoveTitle,
      message: TextSpan(text: l.extensionsRemoveMessage(name)),
      destructive: true,
      confirmText: l.delete,
    );
    if (confirmed != true || !mounted) return;
    await _run(info.id, () async {
      await globalState.safeRun(
        () => ref.read(extensionsProvider.notifier).remove(info.id),
        title: l.extensionsRemove,
        silence: false,
      );
    });
  }

  Future<void> _retry(ExtensionInfo info) => _run(info.id, () async {
    await globalState.safeRun(
      () => ref.read(extensionsProvider.notifier).retry(info.id),
      title: context.appLocalizations.extensionsRetry,
      silence: false,
    );
  });

  String _readiness(AppLocalizations l, String readiness) =>
      switch (readiness) {
        'ready' => l.extensionsStateReady,
        'starting' => l.extensionsStateStarting,
        'backoff' => l.extensionsStateBackoff,
        'failed' => l.extensionsStateFailed,
        _ => l.extensionsStateIdle,
      };

  Widget _buildRow(
    BuildContext context,
    ExtensionInfo? installed,
    ExtensionInfo? available,
  ) {
    final l = context.appLocalizations;
    final info = installed ?? available!;
    final canInstall = installed == null && available != null;
    final canUpdate =
        installed != null &&
        available != null &&
        compareExtensionVersions(available.version, installed.version) > 0;
    final failed =
        installed != null &&
        (installed.readiness == 'failed' || installed.lastError.isNotEmpty);
    final busy = _busy.contains(info.id);
    final name = info.name.isEmpty ? info.id : info.name;
    final subtitle = <String>[
      if (available != null)
        l.extensionsVersion(available.version)
      else if (installed != null)
        l.extensionsVersion(installed.version),
      if (installed != null)
        '${_readiness(l, installed.readiness)} · ${l.extensionsProcesses(installed.processes)}',
      if (installed != null && !installed.verified) l.extensionsUnverified,
      if (info.license.isNotEmpty) l.extensionsLicense(info.license),
      if (info.maturity.isNotEmpty) l.extensionsMaturity(info.maturity),
      if (installed?.lastError.isNotEmpty == true) installed!.lastError,
    ];
    return ListItem(
      leading: const GlyphIcon(AppGlyphs.puzzle),
      title: Text(name),
      subtitle: Text(subtitle.join('\n'), maxLines: 4),
      trailing: busy
          ? const CommonCircleLoading(size: 20)
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (canInstall || canUpdate)
                  FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 36),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => _install(info.id),
                    child: Text(
                      canInstall ? l.extensionsInstall : l.extensionsUpdate,
                    ),
                  ),
                if (failed)
                  TextButton(
                    onPressed: () => _retry(info),
                    child: Text(l.extensionsRetry),
                  ),
                if (installed != null)
                  IconButton(
                    tooltip: l.extensionsRemove,
                    onPressed: () => _remove(installed),
                    icon: const GlyphIcon(AppGlyphs.delete),
                  ),
              ],
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final state = ref.watch(extensionsProvider);
    final connected = ref.watch(coreStatusProvider) == CoreStatus.connected;
    final catalog = state.value;
    final installed = {
      for (final entry in catalog?.installed ?? const <ExtensionInfo>[])
        entry.id: entry,
    };
    final available = {
      for (final entry in catalog?.available ?? const <ExtensionInfo>[])
        entry.id: entry,
    };
    final ids = {...installed.keys, ...available.keys}.toList()..sort();
    final rows = [
      for (final id in ids) _buildRow(context, installed[id], available[id]),
    ];
    final catalogFailed = catalog?.error.isNotEmpty == true;
    return CommonScaffold(
      title: l.extensions,
      primaryAction: connected
          ? IconButtonData(
              glyph: AppGlyphs.refresh,
              tooltip: l.extensionsRefresh,
              onPressed: _refresh,
            )
          : null,
      menuItems: connected
          ? [
              CommonPopupMenuItem(
                glyph: AppGlyphs.upload,
                label: l.extensionsInstallLocal,
                onPressed: _installLocal,
              ),
            ]
          : const [],
      body: !connected
          ? NullStatus(
              label: l.extensionsCoreRequired,
              illustration: NullStatusIllustration.data,
            )
          : state.hasError && catalog == null
          ? NullStatus(
              label: l.extensionsUnavailable,
              description: compactError(state.error!),
              illustration: NullStatusIllustration.error,
              action: FilledButton(
                onPressed: _refresh,
                child: Text(l.extensionsRefresh),
              ),
            )
          : NullStatusSwitcher(
              isLoading: state.isLoading && catalog == null,
              isEmpty: rows.isEmpty && !catalogFailed,
              loadingStatus: NullStatus(
                label: l.loading,
                illustration: NullStatusIllustration.data,
              ),
              nullStatus: NullStatus(
                label: l.extensionsEmpty,
                description: l.extensionsEmptyDescription,
                illustration: NullStatusIllustration.data,
                action: FilledButton.tonal(
                  onPressed: _refresh,
                  child: Text(l.extensionsRefresh),
                ),
              ),
              child: SettingsPageScroll(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                  ).copyWith(top: context.sectionsTopPadding, bottom: 16),
                  child: Column(
                    children: [
                      if (catalogFailed)
                        generateSection(
                          items: [
                            DecorationListItem(
                              leading: const GlyphIcon(AppGlyphs.warning),
                              title: Text(l.extensionsUnavailable),
                              subtitle: Text(catalog!.error),
                            ),
                          ],
                        ),
                      generateSection(title: l.extensions, items: rows),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}
