import 'package:rainclash/common/common.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/state.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'common.dart';

void selectGroupProxy(
  WidgetRef ref, {
  required String groupName,
  required GroupType groupType,
  required String proxyName,
}) {
  final isComputedSelected = groupType.isComputedSelected;
  if (isComputedSelected || groupType == GroupType.Selector) {
    final currentProxyName = ref.read(proxyNameProvider(groupName));
    final nextProxyName = switch (isComputedSelected) {
      true => currentProxyName == proxyName ? '' : proxyName,
      false => proxyName,
    };
    ref
        .read(proxiesActionProvider.notifier)
        .changeProxyDebounce(groupName, nextProxyName);
    return;
  }
  dialogs.showNotifier(
    currentAppLocalizations.notSelectedTip,
    level: MessageLevel.warning,
  );
}

/// Built-ins and groups have no definition, and a custom profile's own proxies
/// are the local proxies already.
bool _isAddableToLocal(Proxy proxy, {required bool isCustomProfile}) {
  return (proxy.providerName != null || !isCustomProfile) &&
      !reservedCustomProxyNames.contains(proxy.name) &&
      GroupTypeExtension.getGroupType(proxy.type) == null;
}

class ProxyCard extends ConsumerWidget {
  final String groupName;
  final Proxy proxy;
  final GroupType groupType;
  final ProxyCardType type;
  final String? testUrl;

  /// Stands in for the proxy's name.
  final String? title;

  /// Stands in for the proxy's type line.
  final Widget? detail;

  /// Stands in for the delay when the proxy can't work at all.
  final String? failure;
  final List<CommonPopupMenuItem> extraMenuItems;

  const ProxyCard({
    super.key,
    required this.groupName,
    required this.testUrl,
    required this.proxy,
    required this.groupType,
    required this.type,
    this.title,
    this.detail,
    this.failure,
    this.extraMenuItems = const [],
  });

  Measure get measure => globalState.measure;

  Widget _buildProxyNameText(BuildContext context) {
    if (type == ProxyCardType.compact || type == ProxyCardType.oneline) {
      return SizedBox(
        height: measure.textHeight(AppTextStyle.subheadline) * 1,
        child: EmojiText(
          title ?? proxy.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppTextStyle.subheadline.of(context),
        ),
      );
    } else {
      return SizedBox(
        height: measure.textHeight(AppTextStyle.subheadline) * 2,
        child: EmojiText(
          title ?? proxy.name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AppTextStyle.subheadline.of(context),
        ),
      );
    }
  }

  void _handleSelect(WidgetRef ref) {
    selectGroupProxy(
      ref,
      groupName: groupName,
      groupType: groupType,
      proxyName: proxy.name,
    );
  }

  void _handleAddToLocalProxies(WidgetRef ref) {
    final proxiesAction = ref.read(proxiesActionProvider.notifier);
    globalState.safeRun(() => proxiesAction.addToLocalProxies(proxy.name));
  }

  ExtensionInfo? _extensionInfo(String? id, ExtensionCatalog? catalog) {
    if (id == null || id.isEmpty || catalog == null) return null;
    for (final entry in catalog.installed) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  ExtensionInfo? _availableExtension(String? id, ExtensionCatalog? catalog) {
    if (id == null || id.isEmpty || catalog == null) return null;
    for (final entry in catalog.available) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  bool _extensionFailed(ExtensionInfo info) =>
      info.readiness == 'failed' || info.lastError.isNotEmpty;

  void _installExtension(BuildContext context, WidgetRef ref, String id) {
    globalState.safeRun(
      () => ref.read(extensionsProvider.notifier).install(id),
      title: context.appLocalizations.extensionsInstallAction,
      silence: false,
    );
  }

  void _retryExtension(BuildContext context, WidgetRef ref, String id) {
    globalState.safeRun(
      () => ref.read(extensionsProvider.notifier).retry(id),
      title: context.appLocalizations.extensionsRetryAction,
      silence: false,
    );
  }

  String? _extensionFailure(
    BuildContext context,
    ExtensionCatalog? catalog, {
    required bool unavailable,
  }) {
    final id = proxy.extension;
    if (id == null || id.isEmpty) return null;
    if (unavailable) return context.appLocalizations.extensionsUnavailable;
    if (catalog == null) return null;
    final installed = _extensionInfo(id, catalog);
    if (installed == null) {
      return _availableExtension(id, catalog) == null
          ? context.appLocalizations.extensionsUnavailable
          : context.appLocalizations.extensionsMissing(id);
    }
    if (!_extensionFailed(installed)) return null;
    return installed.lastError.isNotEmpty
        ? installed.lastError
        : context.appLocalizations.extensionsStateFailed;
  }

  List<CommonPopupMenuItem> _menuItems(
    BuildContext context,
    WidgetRef ref, {
    required bool inUse,
    required bool pinned,
    required bool favorite,
    required bool addable,
    required ExtensionInfo? extension,
    required ExtensionInfo? available,
  }) {
    final appLocalizations = context.appLocalizations;
    return [
      if (groupType == GroupType.Selector)
        CommonPopupMenuItem(
          glyph: AppGlyphs.checkCircle,
          label: appLocalizations.select,
          checked: inUse,
          onPressed: () => _handleSelect(ref),
        )
      else if (groupType.isComputedSelected)
        CommonPopupMenuItem(
          glyph: AppGlyphs.pin,
          label: appLocalizations.preferred,
          checked: pinned,
          onPressed: () => _handleSelect(ref),
        ),
      CommonPopupMenuItem(
        glyph: AppGlyphs.star,
        label: appLocalizations.favorite,
        checked: favorite,
        onPressed: () =>
            ref.read(proxiesActionProvider.notifier).toggleFavorite(proxy.name),
      ),
      if (addable)
        CommonPopupMenuItem(
          glyph: AppGlyphs.listAdd,
          label: appLocalizations.addToLocalProxies,
          onPressed: () => _handleAddToLocalProxies(ref),
        ),
      if (proxy.extension != null && proxy.extension!.isNotEmpty) ...[
        if (system.isDesktop && extension == null && available != null)
          CommonPopupMenuItem(
            glyph: AppGlyphs.cloudDownload,
            label: appLocalizations.extensionsInstallAction,
            onPressed: () => _installExtension(context, ref, available.id),
          )
        else if (extension != null && _extensionFailed(extension))
          CommonPopupMenuItem(
            glyph: AppGlyphs.refresh,
            label: appLocalizations.extensionsRetryAction,
            onPressed: () => _retryExtension(context, ref, extension.id),
          ),
      ],
      ...extraMenuItems,
    ];
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final measure = globalState.measure;
    final isLoose = type == ProxyCardType.loose;
    final isOneline = type == ProxyCardType.oneline;
    final hasExtension = proxy.extension?.isNotEmpty == true;
    final extensions = hasExtension
        ? ref.watch(extensionsProvider)
        : const AsyncData(ExtensionCatalog());
    final catalog = extensions.value;
    final extensionId = proxy.extension;
    final extension = _extensionInfo(extensionId, catalog);
    final available = _availableExtension(extensionId, catalog);
    final failure =
        this.failure ??
        _extensionFailure(context, catalog, unavailable: extensions.hasError);
    final Widget delayText = failure != null
        ? Text(
            failure,
            maxLines: 1,
            style: AppTextStyle.caption2
                .of(context, emphasized: true)
                .copyWith(
                  overflow: TextOverflow.ellipsis,
                  color: context.colorScheme.error,
                ),
          )
        : _DelayText(
            proxy: proxy,
            testUrl: testUrl,
            alignment: isLoose ? Alignment.centerLeft : Alignment.centerRight,
          );
    final proxyNameText = _buildProxyNameText(context);
    final extensionAction =
        system.isDesktop && extension == null && available != null
        ? IconButton(
            tooltip: context.appLocalizations.extensionsInstallAction,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            onPressed: () => _installExtension(context, ref, available.id),
            icon: const GlyphIcon(AppGlyphs.cloudDownload),
          )
        : null;
    final typeStyle = AppTextStyle.footnote
        .of(context)
        .copyWith(
          overflow: TextOverflow.ellipsis,
          color: context.colorScheme.onSurface.opacity80,
        );
    final details = isLoose
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                height: measure.textHeight(AppTextStyle.footnote),
                child: detail ?? _ProxyDesc(proxy: proxy, style: typeStyle),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Flexible(child: delayText),
                  ?extensionAction,
                ],
              ),
            ],
          )
        : SizedBox(
            height: measure.textHeight(AppTextStyle.footnote),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Flexible(
                  flex: 1,
                  child:
                      detail ?? _ProxyTypeText(proxy: proxy, style: typeStyle),
                ),
                if (failure != null) Flexible(child: delayText) else delayText,
                ?extensionAction,
              ],
            ),
          );
    return Consumer(
      builder: (context, ref, _) {
        final inUse = ref.watch(
          selectedProxyNameProvider(
            groupName,
          ).select((name) => name == proxy.name),
        );
        final pinned =
            groupType.isComputedSelected &&
            ref.watch(
              proxyNameProvider(groupName).select((name) => name == proxy.name),
            );
        final favorite = ref.watch(
          favoriteSetProvider.select((set) => set.contains(proxy.name)),
        );
        final isCustomProfile = ref.watch(
          currentProfileProvider.select(
            (profile) => profile?.type == ProfileType.custom,
          ),
        );
        return ContextMenuRegion(
          menuItems: _menuItems(
            context,
            ref,
            inUse: inUse,
            pinned: pinned,
            favorite: favorite,
            addable: _isAddableToLocal(proxy, isCustomProfile: isCustomProfile),
            extension: extension,
            available: available,
          ),
          child: CommonCard(
            radius: isOneline
                ? AppCorner.fit(getItemHeight(type))
                : AppCorner.lg,
            enterActionsOnRight: true,
            key: key,
            onPressed: () => _handleSelect(ref),
            isSelected: inUse,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Container(
              alignment: Alignment.centerLeft,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: isOneline
                        ? CrossAxisAlignment.center
                        : CrossAxisAlignment.start,
                    spacing: isOneline ? 8 : 4,
                    children: [
                      Expanded(child: proxyNameText),
                      if (isOneline) delayText,
                      if (isOneline) ?extensionAction,
                      if (favorite)
                        GlyphIcon(
                          AppGlyphs.star,
                          size: 16,
                          fill: 1,
                          color: context.colorScheme.primary,
                        ),
                      if (pinned)
                        SelectionBadge.preferred(inUse: inUse)
                      else if (inUse)
                        const SelectionBadge(),
                    ],
                  ),
                  if (!isOneline) ...[const SizedBox(height: 8), details],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ProxyDesc extends ConsumerWidget {
  const _ProxyDesc({required this.proxy, required this.style});

  final Proxy proxy;
  final TextStyle style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isGroup = GroupType.values.any((type) => type.name == proxy.type);
    final nodeName = isGroup
        ? ref.watch(
            realSelectedProxyStateProvider(
              proxy.name,
            ).select((state) => state.proxyName),
          )
        : proxy.name;
    return EmojiText(
      nodeName == proxy.name ? proxy.detailLabel : '${proxy.type}($nodeName)',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }
}

class _ProxyTypeText extends ConsumerWidget {
  const _ProxyTypeText({required this.proxy, required this.style});

  final Proxy proxy;
  final TextStyle style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isGroup = GroupType.values.any((type) => type.name == proxy.type);
    final nodeName = isGroup
        ? ref.watch(
            realSelectedProxyStateProvider(
              proxy.name,
            ).select((state) => state.proxyName),
          )
        : proxy.name;
    final label = nodeName.isEmpty || nodeName == proxy.name
        ? proxy.detailLabel
        : nodeName;
    return TooltipText(text: Text(label, maxLines: 1, style: style));
  }
}

class _DelayText extends ConsumerStatefulWidget {
  const _DelayText({
    required this.proxy,
    required this.testUrl,
    required this.alignment,
  });

  final Proxy proxy;
  final String? testUrl;
  final Alignment alignment;

  @override
  ConsumerState<_DelayText> createState() => _DelayTextState();
}

class _DelayTextState extends ConsumerState<_DelayText> {
  final FocusNode _focusNode = SkipTraversalFocusNode();
  bool _isFocused = false;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_handleFocusChange);
  }

  @override
  void dispose() {
    _focusNode.removeListener(_handleFocusChange);
    _focusNode.dispose();
    super.dispose();
  }

  void _handleFocusChange() {
    final isFocused = _focusNode.hasPrimaryFocus;
    if (isFocused == _isFocused) {
      return;
    }
    setState(() {
      _isFocused = isFocused;
    });
  }

  void _handleTestCurrentDelay() {
    ref
        .read(proxiesActionProvider.notifier)
        .proxyDelayTest(widget.proxy, widget.testUrl);
  }

  Widget _withFocusRing(BuildContext context, Widget child) {
    if (!_isFocused) {
      return child;
    }
    return Stack(
      clipBehavior: Clip.none,
      children: [
        child,
        Positioned(
          top: -2,
          right: -3,
          bottom: -2,
          left: -3,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: ShapeDecoration(
                shape: AppShape.xs.copyWith(
                  side: focusRingSide(context.colorScheme),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final measure = globalState.measure;
    final delay = ref.watch(
      delayProvider(proxyName: widget.proxy.name, testUrl: widget.testUrl),
    );
    final phase = ref.watch(
      delayTestPhaseProvider(
        proxyName: widget.proxy.name,
        testUrl: widget.testUrl,
      ),
    );
    return Actions(
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            _handleTestCurrentDelay();
            return null;
          },
        ),
      },
      child: Focus(
        focusNode: _focusNode,
        child: SizedBox(
          height: measure.textHeight(AppTextStyle.caption2),
          child: FadeBox(
            alignment: widget.alignment,
            child: phase != null || delay == null
                ? SizedBox(
                    height: measure.textHeight(AppTextStyle.caption2),
                    width: measure.textHeight(AppTextStyle.caption2),
                    child: _withFocusRing(context, switch (phase) {
                      DelayTestPhase.running => CommonCircleLoading(
                        size: measure.textHeight(AppTextStyle.caption2),
                      ),
                      DelayTestPhase.queued => GlyphIcon(
                        AppGlyphs.clock,
                        size: measure.textHeight(AppTextStyle.caption2),
                        color: context.colorScheme.onSurfaceVariant.opacity38,
                      ),
                      null => Tooltip(
                        message: context.appLocalizations.delayTest,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: _handleTestCurrentDelay,
                          child: GlyphIcon(
                            AppGlyphs.bolt,
                            size: measure.textHeight(AppTextStyle.caption2),
                          ),
                        ),
                      ),
                    }),
                  )
                : GestureDetector(
                    onTap: _handleTestCurrentDelay,
                    child: _withFocusRing(
                      context,
                      Text(
                        delay > 0
                            ? '$delay ms'
                            : delayFailureText(delay, context.appLocalizations),
                        maxLines: 1,
                        style: AppTextStyle.caption2
                            .of(context, emphasized: true)
                            .copyWith(
                              overflow: TextOverflow.ellipsis,
                              color: context.colorScheme.delayColor(delay),
                            ),
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
