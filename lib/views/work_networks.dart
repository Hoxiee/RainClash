import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rainclash/common/common.dart';
import 'package:rainclash/core/method.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/form/form.dart';
import 'package:rainclash/l10n/l10n.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/providers/action.dart';
import 'package:rainclash/providers/app.dart';
import 'package:rainclash/providers/work.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/ui/ui.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:rainclash/work/credentials.dart';
import 'package:rainclash/work/session.dart';
import 'package:rainclash/work/validation.dart';

String workErrorLabel(AppLocalizations l, Object error) {
  if (error is WorkInputException) return l.workInputError(error.field);
  if (error is WorkKeyStoreException) return l.workKeysUnavailable;
  if (error is StateError && error.message == 'work_key_missing') {
    return l.workMissingKey;
  }
  if (error is StateError && error.message == 'work_disable_first') {
    return l.workDisableFirst;
  }
  if (error is StateError && error.message == 'work_safe_mode') {
    return l.workSafeMode;
  }
  if (error is CoreMethodException) {
    if ({
      'work_tun_required',
      'work_helper_required',
      'work_preparation_failed',
    }.contains(error.code)) {
      return l.workPrerequisites;
    }
    if (error.code == 'work_incompatible_lock') {
      final details = error.details;
      if (details is List) {
        final bindings = details
            .whereType<Map>()
            .map((problem) {
              final name = problem['name'];
              return name is String && name.isNotEmpty ? name : problem['id'];
            })
            .whereType<String>()
            .toSet();
        return '${l.workActionError}\n${bindings.join(', ')}';
      }
    }
  }
  return l.workActionError;
}

class WorkNetworksView extends ConsumerStatefulWidget {
  const WorkNetworksView({super.key});

  @override
  ConsumerState<WorkNetworksView> createState() => _WorkNetworksViewState();
}

class _WorkNetworksViewState extends ConsumerState<WorkNetworksView> {
  Timer? _timer;
  String? _error;

  WorkSessionController get _session =>
      ref.read(workSessionProvider.notifier).controller;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected ||
        ref.read(safeModeProvider)) {
      return;
    }
    await _session.refresh();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _error = null);
    try {
      await action();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = workErrorLabel(context.appLocalizations, error),
        );
      }
    }
  }

  Future<void> _import([WorkNetwork? existing]) async {
    await showFormSheet<void>(
      context: context,
      builder: (_) =>
          NestedPagedSheet(builder: (_) => _WorkImportForm(existing: existing)),
    );
  }

  Future<void> _disable() async {
    final l = context.appLocalizations;
    final confirmed = await dialogs.showMessage(
      context: context,
      title: l.workDisable,
      message: TextSpan(text: l.workDisablePrompt),
      confirmText: l.workDisable,
      destructive: true,
    );
    if (confirmed == true && mounted) await _run(_session.disable);
  }

  Future<void> _delete(WorkNetwork network) async {
    final l = context.appLocalizations;
    final confirmed = await dialogs.showMessage(
      context: context,
      title: l.delete,
      message: TextSpan(text: l.deleteTip(network.name)),
      confirmText: l.delete,
      destructive: true,
    );
    if (confirmed == true && mounted) {
      await _run(
        () => _session.edit(
          () => ref.read(workRepositoryProvider).remove(network.id),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(workSessionProvider);
    final networks = ref.watch(workNetworksProvider);
    final intent = ref.watch(workIntentProvider);
    final session = _session;
    final l = context.appLocalizations;
    final safe = ref.watch(safeModeProvider);
    final status = switch (session.report?.connection ??
        WorkConnection.unknown) {
      WorkConnection.unknown => l.workUnknown,
      WorkConnection.disabled => l.workOff,
      WorkConnection.blocked => l.workBlocked,
      WorkConnection.connecting => l.workConnecting,
      WorkConnection.ready => l.workReady,
    };
    final busy = session.busy;
    return CommonScaffold(
      title: l.workTitle,
      primaryAction: IconButtonData(
        glyph: AppGlyphs.upload,
        tooltip: l.importFile,
        onPressed: busy ? null : () => unawaited(_import()),
      ),
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.refresh,
          tooltip: l.retry,
          onPressed: () => unawaited(_refresh()),
        ),
      ],
      body: NullStatusSwitcher(
        isLoading: networks.isLoading || intent.isLoading,
        child: ListView(
          padding: const EdgeInsets.all(16).copyWith(
            top: context.sectionsTopPadding,
            bottom: 16 + context.bottomInset,
          ),
          children: [
            ErrorBanner(
              message: _error ?? (networks.hasError ? l.workActionError : null),
            ),
            if (safe) ErrorBanner(message: l.workSafeMode),
            generateSection(
              items: [
                ListItem(
                  leading: const GlyphIcon(AppGlyphs.lock),
                  title: Text(status),
                  subtitle: session.report == null
                      ? null
                      : Text(l.workGeneration(session.report!.generation)),
                  trailing: busy ? const CommonCircleLoading(size: 24) : null,
                ),
                ListItem(
                  title: Text(l.workResume),
                  onTap: busy || safe || intent.value == null
                      ? null
                      : () => unawaited(_run(session.resume)),
                ),
                ListItem(
                  title: Text(l.workDisable),
                  onTap: busy || safe ? null : () => unawaited(_disable()),
                ),
              ],
              footer: l.workDescription,
            ),
            generateSection(
              items: [
                for (final network in networks.value ?? const <WorkNetwork>[])
                  ContextMenuRegion(
                    menuItems: [
                      CommonPopupMenuItem(
                        label: l.workAttach,
                        glyph: AppGlyphs.upload,
                        onPressed: busy
                            ? null
                            : () => unawaited(_import(network)),
                      ),
                      CommonPopupMenuItem(
                        label: l.delete,
                        glyph: AppGlyphs.delete,
                        danger: true,
                        onPressed: busy
                            ? null
                            : () => unawaited(_delete(network)),
                      ),
                    ],
                    child: ListItem(
                      title: Text(network.name),
                      subtitle: Text(network.config.endpoint),
                      trailing: TextButton(
                        onPressed:
                            busy ||
                                safe ||
                                (intent.value?.networkId == network.id &&
                                    session.report?.connection ==
                                        WorkConnection.ready)
                            ? null
                            : () => unawaited(
                                _run(
                                  () => session.activate(
                                    network.id,
                                    resume:
                                        intent.value?.networkId == network.id,
                                  ),
                                ),
                              ),
                        child: Text(
                          intent.value?.networkId == network.id
                              ? session.report?.connection ==
                                        WorkConnection.ready
                                    ? l.workReady
                                    : l.workResume
                              : l.workEnable,
                        ),
                      ),
                      onTap: busy ? null : () => unawaited(_import(network)),
                    ),
                  ),
              ],
              footer: l.workImportHint,
            ),
            generateSection(
              items: [
                ListItem(
                  title: const Text('TUN'),
                  onTap: safe || busy
                      ? null
                      : () => unawaited(
                          _run(
                            () => ref
                                .read(setupActionProvider.notifier)
                                .setTunEnabled(true),
                          ),
                        ),
                ),
                ListItem(
                  title: Text(l.workRestart),
                  onTap: safe || busy
                      ? null
                      : () => unawaited(
                          _run(() async {
                            await ref
                                .read(coreActionProvider.notifier)
                                .restartCore(allowPrompt: true);
                          }),
                        ),
                ),
              ],
              footer: l.workPrerequisites,
            ),
          ],
        ),
      ),
    );
  }
}

class _WorkImportForm extends ConsumerStatefulWidget {
  const _WorkImportForm({this.existing});
  final WorkNetwork? existing;

  @override
  ConsumerState<_WorkImportForm> createState() => _WorkImportFormState();
}

class _WorkImportFormState extends ConsumerState<_WorkImportForm> {
  final _name = TextEditingController();
  final _coverage = TextEditingController();
  String _source = '';
  String? _fileName;
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    if (existing != null) {
      _name.text = existing.name;
      _coverage.text = [
        ...existing.config.coverage.addresses,
        ...existing.config.coverage.suffixes,
      ].join('\n');
    }
  }

  @override
  void dispose() {
    _source = '';
    _name.dispose();
    _coverage.dispose();
    super.dispose();
  }

  Future<void> _pick() async {
    try {
      final file = await picker.pickerFile();
      if (file == null) return;
      if (file.uri.scheme != 'file') {
        throw const WorkInputException(
          WorkInputFailure.unsupported,
          'WireGuard file',
        );
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in file.readAsByteStream()) {
        if (bytes.length + chunk.length > 65536) {
          throw const WorkInputException(
            WorkInputFailure.tooLarge,
            'WireGuard file',
          );
        }
        bytes.add(chunk);
      }
      final source = utf8.decode(bytes.takeBytes());
      if (!mounted) return;
      setState(() {
        _source = source;
        _fileName = file.name;
        if (_name.text.isEmpty) {
          _name.text = file.name.replaceFirst(
            RegExp(r'\.conf$', caseSensitive: false),
            '',
          );
        }
        _error = null;
      });
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = workErrorLabel(context.appLocalizations, error),
        );
      }
    }
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (_source.isEmpty) {
        throw const WorkInputException(
          WorkInputFailure.missing,
          'WireGuard file',
        );
      }
      final values = _coverage.text
          .split(RegExp(r'[\n,]'))
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList();
      final coverage = values.isEmpty
          ? null
          : WorkCoverage(
              addresses: values.where((value) => value.contains('/')).toList(),
              suffixes: values.where((value) => !value.contains('/')).toList(),
            );
      await ref
          .read(workSessionProvider.notifier)
          .controller
          .edit(
            () => ref
                .read(workRepositoryProvider)
                .importWireGuard(
                  name: _name.text,
                  source: _source,
                  coverage: coverage,
                  existingId: widget.existing?.id,
                  probeUrl: widget.existing?.config.probeUrl ?? '',
                  probeStatus: widget.existing?.config.probeStatus ?? 204,
                ),
          );
      if (mounted) Navigator.of(context).pop();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = workErrorLabel(context.appLocalizations, error),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    return FormPage(
      title: widget.existing == null ? l.importFile : l.workAttach,
      onSave: _source.isEmpty ? null : () => unawaited(_save()),
      saving: _saving,
      error: _error,
      children: [
        generateSection(
          items: [
            FormRow(
              title: l.name,
              trailing: FormRowTextField(
                controller: _name,
                inputFormatters: TextInputLimits.limit(256),
              ),
            ),
            ListItem(
              title: Text(_fileName ?? l.importFile),
              leading: const GlyphIcon(AppGlyphs.upload),
              onTap: _saving ? null : () => unawaited(_pick()),
            ),
          ],
          footer: l.workImportHint,
        ),
        generateSection(
          title: l.workCoverage,
          items: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: TextField(
                controller: _coverage,
                maxLines: null,
                autocorrect: false,
                inputFormatters: TextInputLimits.limit(65536),
                decoration: InputDecoration(hintText: l.workCoverageHint),
              ),
            ),
          ],
          footer: l.workCoverageHint,
        ),
      ],
    );
  }
}
