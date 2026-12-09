import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rainclash/common/common.dart';
import 'package:rainclash/core/desktop/privilege.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/doctor/environment/tunnels.dart';
import 'package:rainclash/l10n/l10n.dart';
import 'package:rainclash/manager/status_manager.dart';
import 'package:rainclash/models/state.dart';
import 'package:rainclash/models/tools.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/ui/ui.dart';
import 'package:window/window.dart';

class DesktopTunNoticeListener extends ConsumerStatefulWidget {
  const DesktopTunNoticeListener({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<DesktopTunNoticeListener> createState() =>
      _DesktopTunNoticeListenerState();
}

class _DesktopTunNoticeListenerState
    extends ConsumerState<DesktopTunNoticeListener>
    with WindowListener {
  bool _scheduled = false;
  bool _reschedule = false;

  @override
  void initState() {
    super.initState();
    desktopWindow.addListener(this);
    ref.listenManual(appVisibleProvider, (_, visible) {
      if (visible) _schedule();
    });
    ref.listenManual(desktopTunNoticesProvider, (_, notices) {
      if (notices.isNotEmpty) _schedule();
    }, fireImmediately: true);
  }

  @override
  void dispose() {
    desktopWindow.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowShow() => _schedule();

  @override
  void onWindowRestore() => _schedule();

  void _schedule() {
    if (!ref.read(appVisibleProvider) ||
        ref.read(desktopTunNoticesProvider).isEmpty) {
      return;
    }
    if (_scheduled) {
      _reschedule = true;
      return;
    }
    _scheduled = true;
    runAfterFrame(() => unawaited(_flush()));
  }

  Future<bool> _windowVisible() async {
    try {
      return await windowPort?.isVisible() ?? true;
    } catch (error) {
      commonPrint.log(
        'TUN notice window visibility: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      return true;
    }
  }

  Future<void> _flush() async {
    try {
      if (!mounted || !ref.read(appVisibleProvider)) return;
      // Flutter can report inactive while a desktop tray window is still hidden.
      final visible = await _windowVisible();
      if (!mounted || !visible || !ref.read(appVisibleProvider)) return;
      final status = context.findAncestorStateOfType<StatusManagerState>();
      if (status == null) return;
      final l = context.appLocalizations;
      final notices = ref.read(desktopTunNoticesProvider.notifier);
      final revision = notices.intentRevision;
      for (final notice in notices.take()) {
        if (notice is TunnelConflict) {
          status.message(
            _conflictMessage(l, notice),
            level: MessageLevel.warning,
          );
        } else {
          status.message(
            l.desktopTunStartFailed(userFacingErrorMessage(notice, l)),
            level: MessageLevel.error,
            actionState: MessageActionState(
              actionText: l.tunSetupOpenNetworkSettings,
              action: () {
                if (!mounted || revision != notices.intentRevision) return;
                _openNetworkSettings(ref);
              },
            ),
          );
        }
      }
    } finally {
      _scheduled = false;
      if (mounted && _reschedule) {
        _reschedule = false;
        _schedule();
      }
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

String _conflictMessage(AppLocalizations l, TunnelConflict conflict) =>
    switch (conflict.reason) {
      TunnelConflictReason.defaultRoute => l.desktopTunDefaultRouteConflict(
        conflict.adapter,
        conflict.route,
      ),
      TunnelConflictReason.splitDefault => l.desktopTunSplitDefaultConflict(
        conflict.adapter,
        conflict.route,
      ),
      TunnelConflictReason.fakeIpRange => l.desktopTunFakeIpConflict(
        conflict.adapter,
        conflict.route,
      ),
    };

void _openNetworkSettings(WidgetRef ref) {
  ref.read(currentPageLabelProvider.notifier).toPage(PageLabel.tools);
  ref
      .read(toolsSessionProvider.notifier)
      .open(const ToolRoute(ToolPage.network));
}

Future<void> showTunPrivilegeSetup({
  required WidgetRef ref,
  required DesktopPrivilegeSetup setup,
  required String platform,
}) async {
  final action = ref.read(setupActionProvider.notifier);
  final prompt = ref.read(tunPrivilegeSetupProvider.notifier);
  final promptRevision = prompt.requestRevision;
  final privilegeRevision = action.tunPrivilegeIntentRevision;
  var runRevision = action.runIntentRevision;
  bool isCurrent() =>
      ref.context.mounted &&
      prompt.requestRevision == promptRevision &&
      action.tunPrivilegeIntentRevision == privilegeRevision &&
      action.runIntentRevision == runRevision;
  Future<Object?> authorize() async {
    try {
      final result = action.authorizeTun();
      // Resuming this prompt's run advances the revision before it waits.
      runRevision = action.runIntentRevision;
      return await result;
    } catch (error) {
      return error;
    }
  }

  await windowPort?.show();
  if (!isCurrent() || ref.read(tunPrivilegeSetupProvider) != setup) return;
  final bool? openSettings;
  if (setup == DesktopPrivilegeSetup.update) {
    final failure = await authorize();
    if (!isCurrent() || failure == null || isDesktopLaunchCancelled(failure)) {
      return;
    }
    final l = ref.context.appLocalizations;
    openSettings = await dialogs.showMessage(
      message: TextSpan(text: userFacingErrorMessage(failure, l)),
      confirmText: l.tunSetupOpenNetworkSettings,
    );
  } else {
    openSettings = await dialogs.showCommonDialog<bool>(
      dismissible: false,
      child: TunPrivilegeSetupDialog(
        setup: setup,
        platform: platform,
        isCurrent: isCurrent,
        authorize: authorize,
      ),
    );
  }
  if (openSettings == true && isCurrent()) _openNetworkSettings(ref);
}

/// Explains first installation or missing system approval before authorization.
class TunPrivilegeSetupDialog extends ConsumerStatefulWidget {
  const TunPrivilegeSetupDialog({
    super.key,
    required this.setup,
    required this.platform,
    required this.isCurrent,
    required this.authorize,
  });

  final DesktopPrivilegeSetup setup;

  /// `linux`, `windows` or `macos`, as `Platform.operatingSystem` names it.
  final String platform;
  final bool Function() isCurrent;
  final Future<Object?> Function() authorize;

  @override
  ConsumerState<TunPrivilegeSetupDialog> createState() =>
      _TunPrivilegeSetupDialogState();
}

class _TunPrivilegeSetupDialogState
    extends ConsumerState<TunPrivilegeSetupDialog> {
  bool _busy = false;
  Object? _error;

  DesktopPrivilegeSetup get _setup => widget.setup;

  bool get _actionable => _setup != DesktopPrivilegeSetup.unavailable;

  bool _dismissIfSuperseded() {
    if (widget.isCurrent()) return false;
    Navigator.of(context).pop();
    return true;
  }

  Future<void> _authorize() async {
    if (_busy || _dismissIfSuperseded()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final failure = await widget.authorize();
      if (!mounted || _dismissIfSuperseded()) return;
      if (failure == null) {
        Navigator.of(context).pop();
        context.showNotifier(context.appLocalizations.tunSetupDone);
      } else if (!isDesktopLaunchCancelled(failure)) {
        setState(() => _error = failure);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _later() {
    if (_dismissIfSuperseded()) return;
    ref.read(tunPrivilegeSetupProvider.notifier).dismiss();
    Navigator.of(context).pop();
  }

  void _showNetworkSettings() {
    if (_dismissIfSuperseded()) return;
    Navigator.of(context).pop(true);
  }

  String _title(AppLocalizations l) => switch (_setup) {
    DesktopPrivilegeSetup.update => l.tunSetupUpdateTitle,
    DesktopPrivilegeSetup.approval => l.tunSetupApprovalTitle,
    DesktopPrivilegeSetup.unavailable => l.tunSetupUnavailableTitle,
    _ => l.tunSetupInstallTitle,
  };

  String _description(AppLocalizations l) {
    final update = _setup == DesktopPrivilegeSetup.update;
    return switch ((widget.platform, _setup)) {
      (_, DesktopPrivilegeSetup.unavailable) => l.desktopHelperUnavailable,
      ('macos', DesktopPrivilegeSetup.approval) =>
        l.desktopHelperApprovalRequired,
      ('macos', _) => l.tunSetupMacosInstall,
      ('windows', _) =>
        update ? l.tunSetupWindowsUpdate : l.tunSetupWindowsInstall,
      _ => update ? l.tunSetupLinuxUpdate : l.tunSetupLinuxInstall,
    };
  }

  List<(Glyph, String)> _points(AppLocalizations l) =>
      switch (widget.platform) {
        _ when !_actionable || _setup == DesktopPrivilegeSetup.update =>
          const [],
        'linux' => [
          (AppGlyphs.lock, l.tunSetupOncePassword),
          (AppGlyphs.bolt, l.tunSetupInstantStart),
          (AppGlyphs.verified, l.tunSetupLinuxScope),
        ],
        'windows' => [
          (AppGlyphs.lock, l.tunSetupOnceConfirm),
          (AppGlyphs.bolt, l.tunSetupInstantStart),
          (AppGlyphs.verified, l.tunSetupWindowsScope),
        ],
        _ => const [],
      };

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final points = _points(l);
    final footnote = AppTextStyle.footnote
        .of(context)
        .copyWith(color: colorScheme.onSurfaceVariant);
    return PopScope(
      canPop: !_busy,
      child: CommonDialog(
        title: _title(l),
        actions: [
          TextButton(
            onPressed: _busy ? null : _later,
            child: Text(_actionable ? l.tunSetupLater : l.close),
          ),
          TextButton(
            onPressed: _busy ? null : _showNetworkSettings,
            child: Text(l.tunSetupOpenNetworkSettings),
          ),
          if (_actionable)
            TextButton(
              onPressed: _busy ? null : _authorize,
              child: Text(switch (_setup) {
                _ when _error != null => l.retry,
                DesktopPrivilegeSetup.update => l.update,
                _ => l.tunSetupConfirm,
              }),
            ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_description(l)),
            if (points.isNotEmpty) ...[
              const SizedBox(height: 16),
              for (final (glyph, label) in points)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 12,
                    children: [
                      GlyphIcon(glyph, size: 20, color: colorScheme.primary),
                      Expanded(child: Text(label)),
                    ],
                  ),
                ),
            ],
            if (widget.platform == 'linux' && _actionable) ...[
              const SizedBox(height: 12),
              Text(l.tunSetupPasswordPrivacy, style: footnote),
            ],
            if (_busy) ...[
              const SizedBox(height: 20),
              const LinearProgressIndicator(),
              const SizedBox(height: 12),
              Text(l.tunSetupWaiting, style: footnote),
            ],
            if (_error case final error? when !_busy) ...[
              const SizedBox(height: 16),
              Text(
                userFacingErrorMessage(error, l),
                style: footnote.copyWith(color: colorScheme.error),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
