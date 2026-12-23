import 'dart:async';

import 'package:rainclash/common/common.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/connection/connection_filter_row.dart';
import 'package:rainclash/features/connection/connection_filters.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/state.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/views/doctor/report/report_sheet.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

class LogListController extends ValueNotifier<LogsState> {
  LogListController() : super(const LogsState());

  void search(String query) {
    value = value.copyWith(query: query);
  }

  void updateKeywords(List<String> keywords) {
    value = value.copyWith(keywords: keywords);
  }

  void setLogs(List<Log> logs) {
    if (identical(logs, value.logs)) {
      return;
    }
    value = value.copyWith(
      logs: value.autoScrollToEnd
          ? logs
          : retainTrimmedHead(value.logs, logs, pausedMaxLogsLength),
    );
  }

  void setAutoScrollToEnd(bool autoScrollToEnd) {
    value = value.copyWith(autoScrollToEnd: autoScrollToEnd);
  }

  void resumeAutoScrollToEnd(List<Log> logs) {
    value = value.copyWith(autoScrollToEnd: true, logs: logs);
  }
}

enum _LogStatus { all, error, warning, info, debug }

extension on _LogStatus {
  LogLevel? get level => switch (this) {
    _LogStatus.all => null,
    _LogStatus.error => LogLevel.error,
    _LogStatus.warning => LogLevel.warning,
    _LogStatus.info => LogLevel.info,
    _LogStatus.debug => LogLevel.debug,
  };

  bool holds(Log log) => level == null || log.logLevel == level;

  String get label => level?.name ?? currentAppLocalizations.connectionsAll;
}

_LogStatus? _logStatusOf(LogLevel level) => switch (level) {
  LogLevel.error => _LogStatus.error,
  LogLevel.warning => _LogStatus.warning,
  LogLevel.info => _LogStatus.info,
  LogLevel.debug => _LogStatus.debug,
  LogLevel.silent => null,
};

ConditionFilterController<Log, _LogStatus> _logFilters() =>
    ConditionFilterController(
      facets: const [],
      statuses: _LogStatus.values,
      fields: const [],
      labelOf: (status) => status.label,
      statusHolds: (status, log) => status.holds(log),
      showsText: (count) => count,
      valuesInText: (field) => field,
      conditionTip: () => '',
    );

class LogsView extends ConsumerStatefulWidget {
  const LogsView({super.key});

  @override
  ConsumerState<LogsView> createState() => _LogsViewState();
}

class _LogsViewState extends ConsumerState<LogsView>
    with RouteMotionHoldMixin<LogsView> {
  final _listController = LogListController();
  final _filters = _logFilters();
  late final ScrollController _scrollController;
  late final _physics = FollowEndScrollPhysics(
    isFollowing: () => _listController.value.autoScrollToEnd,
  );

  @override
  void initState() {
    super.initState();
    _scrollController = sheetScrollController(
      context,
      initialScrollOffset: double.maxFinite,
    );
    _setLogs(ref.read(logsProvider).list);
    ref.listenManual(logsProvider.select((state) => state.revision), (_, _) {
      updateLogsThrottler();
    });
  }

  List<IconButtonData> _buildActions() {
    return [
      IconButtonData(
        glyph: AppGlyphs.support,
        tooltip: context.appLocalizations.reportProblem,
        onPressed: () => unawaited(showReportSheet(context)),
      ),
    ];
  }

  List<CommonPopupMenuItem> _buildMenuItems(
    BuildContext context,
    LogLevel logLevel,
  ) {
    final appLocalizations = context.appLocalizations;
    return [
      CommonPopupMenuItem(
        glyph: AppGlyphs.export,
        label: appLocalizations.exportLogs,
        onPressed: _handleExport,
      ),
      CommonPopupMenuItem(
        glyph: AppGlyphs.sliders,
        label: appLocalizations.logLevel,
        subtitle: logLevel.name,
        subItems: [
          for (final option in LogLevel.values)
            CommonPopupMenuItem(
              label: option.name,
              checked: option == logLevel,
              onPressed: () => ref
                  .read(patchClashConfigProvider.notifier)
                  .update((state) => state.copyWith(logLevel: option)),
            ),
        ],
      ),
    ];
  }

  @override
  void dispose() {
    _listController.dispose();
    _filters.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _setLogs(List<Log> logs) {
    _listController.setLogs(logs);
    _filters.offer(_listController.value.logs);
  }

  Future<void> _handleExport() async {
    final appLocalizations = context.appLocalizations;
    final res = await globalState.safeRun<bool>(() async {
      return ref.read(logsProvider.notifier).exportLogs();
    }, title: appLocalizations.exportLogs);
    if (res != true) return;
    unawaited(
      dialogs.showAlert(
        title: appLocalizations.tip,
        message: TextSpan(text: appLocalizations.exportSuccess),
      ),
    );
  }

  void updateLogsThrottler() {
    throttler.call(FunctionTag.logs, () {
      if (!mounted) {
        return;
      }
      updateWhenRouteSettled(() => _setLogs(ref.read(logsProvider).list));
    }, duration: renderThrottleDuration);
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final logLevel = ref.watch(
      patchClashConfigProvider.select((state) => state.logLevel),
    );
    final mobile = ViewScope.isMobileOf(context);
    final selectable = !mobile;
    return CommonScaffold(
      iconActions: _buildActions(),
      menuItems: _buildMenuItems(context, logLevel),
      onKeywordsUpdate: _listController.updateKeywords,
      searchState: AppBarSearchState(onSearch: _listController.search),
      title: appLocalizations.logs,
      header: Padding(
        padding: context.bodyInsets.copyWith(bottom: 4),
        child: ConditionFilterRow(
          controller: _filters,
          statusTabs: !mobile,
          addsConditions: false,
        ),
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge([_listController, _filters]),
        builder: (context, _) {
          final state = _listController.value;
          final logs = _filters.apply(state.list);
          return NullStatusSwitcher(
            isEmpty: logs.isEmpty,
            isSearching: state.isSearching || _filters.narrowsPastStatus,
            nullStatus: NullStatus(
              illustration: NullStatusIllustration.logs,
              label: appLocalizations.nullTip(appLocalizations.logs),
            ),
            child: Align(
              alignment: Alignment.topCenter,
              child: FloatingScrollbar(
                controller: _scrollController,
                hintBuilder: (fraction) {
                  final index = (fraction * (logs.length - 1)).round();
                  return logs[index].dateTime;
                },
                child: ScrollToEndBox(
                  onCancelToEnd: () {
                    _listController.setAutoScrollToEnd(false);
                  },
                  onResumeToEnd: () {
                    _listController.resumeAutoScrollToEnd(
                      ref.read(logsProvider).list,
                    );
                    _filters.offer(_listController.value.logs);
                  },
                  controller: _scrollController,
                  enable: state.autoScrollToEnd,
                  child: SuperListView.separated(
                    physics: _physics,
                    reverse: true,
                    shrinkWrap: true,
                    controller: _scrollController,
                    padding:
                        EdgeInsets.only(
                          top: context.contentTopPadding,
                          bottom: 16 + context.bottomInset,
                        ) +
                        context.bodyInsets,
                    itemCount: logs.length,
                    extentEstimation: recordListExtentEstimation,
                    separatorBuilder: (_, _) =>
                        const SizedBox(height: recordListGap),
                    itemBuilder: (_, index) {
                      final log = logs[index];
                      return LogItem(
                        log: log,
                        selectable: selectable,
                        onClick: (_) {
                          _filters.status =
                              _logStatusOf(log.logLevel) ?? _LogStatus.all;
                        },
                      );
                    },
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class LogItem extends StatelessWidget {
  final Log log;
  final Function(String)? onClick;
  final bool selectable;

  const LogItem({
    super.key,
    required this.log,
    this.onClick,
    this.selectable = true,
  });

  @override
  Widget build(BuildContext context) {
    final tone = switch (log.logLevel) {
      LogLevel.warning => RecordTone.warning,
      LogLevel.error => RecordTone.error,
      LogLevel.info || LogLevel.debug || LogLevel.silent => RecordTone.neutral,
    };
    final payload = LogPayload.parse(log.payload);
    return RecordListItem(
      onTap: selectable ? () {} : () => _showLogDetail(context, log),
      header: RecordHeader(
        children: [
          RecordTimestamp(log.dateTime),
          RecordLabel(
            label: log.logLevel.name,
            tone: tone,
            onPressed: () => onClick?.call(log.logLevel.name),
          ),
        ],
      ),
      body: _LogBody(
        payload: payload,
        errorColor: tone.accentColor(context),
        selectable: selectable,
      ),
    );
  }
}

class _LogBody extends StatelessWidget {
  final LogPayload payload;
  final Color? errorColor;
  final bool selectable;

  const _LogBody({
    required this.payload,
    this.errorColor,
    this.selectable = true,
  });

  String get _sourceText => [
    payload.tag,
    if (payload.route case final route?) ...[route.source, route.sourceDetail],
  ].where((text) => text.isNotEmpty).join('  ·  ');

  @override
  Widget build(BuildContext context) {
    final styles = RecordTextStyles.of(context);
    final route = payload.route;
    if (route == null) {
      final message = selectable
          ? SelectableText(payload.message, style: styles.primary)
          : Text(payload.message, style: styles.primary);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          message,
          if (payload.tag.isNotEmpty)
            Text(payload.tag, style: styles.secondary),
        ],
      );
    }
    final span = TextSpan(
      children: [
        TextSpan(text: route.destination, style: styles.title),
        if (route.error.isNotEmpty)
          TextSpan(
            text: '\n${route.error}',
            style: styles.secondary.copyWith(color: errorColor),
          ),
        const TextSpan(text: '\n'),
        if (route.rule.isNotEmpty) ...[
          TextSpan(text: route.rule, style: styles.secondary),
          TextSpan(text: ' \u2192 ', style: styles.secondary.toJetBrainsMono),
        ],
        TextSpan(
          text: route.proxy,
          style: AppTextStyle.footnote
              .of(context, emphasized: true)
              .copyWith(color: context.colorScheme.primary),
        ),
        TextSpan(text: '\n$_sourceText', style: styles.secondary),
      ],
    );
    return selectable ? SelectableText.rich(span) : Text.rich(span);
  }
}

String _copyText(Log log) =>
    '${log.dateTime} [${log.logLevel.name}] ${log.payload}';

Future<void> _showLogDetail(BuildContext context, Log log) {
  return showInSheet<void>(
    context,
    builder: (context) {
      final appLocalizations = context.appLocalizations;
      return CommonScaffold(
        title: appLocalizations.details(appLocalizations.log),
        iconActions: [
          IconButtonData(
            glyph: AppGlyphs.copy,
            tooltip: appLocalizations.copy,
            onPressed: () => _copyLog(context, log),
          ),
        ],
        body: _LogDetailView(log: log),
      );
    },
  );
}

Future<void> _copyLog(BuildContext context, Log log) async {
  final copySuccess = context.appLocalizations.copySuccess;
  await Clipboard.setData(ClipboardData(text: _copyText(log)));
  if (context.mounted) {
    context.showNotifier(copySuccess, level: MessageLevel.success);
  }
}

class _LogDetailView extends StatelessWidget {
  final Log log;

  const _LogDetailView({required this.log});

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final payload = LogPayload.parse(log.payload);
    final route = payload.route;
    return ListView(
      padding: context.listInsets.page(
        top: context.contentTopPadding,
        bottom: 20 + context.bottomInset,
      ),
      children: [
        generateSection(
          title: appLocalizations.basicInfo,
          items: [
            DetailRow.text(title: appLocalizations.time, value: log.dateTime),
            DetailRow.text(
              title: appLocalizations.logLevel,
              value: log.logLevel.name,
            ),
            if (payload.tag.isNotEmpty)
              DetailRow.text(
                title: appLocalizations.source,
                value: payload.tag,
              ),
          ],
        ),
        generateSection(
          title: appLocalizations.content,
          items: [
            CommonCard(
              shape: AppShape.xl,
              padding: const EdgeInsets.all(16),
              child: SelectableText(
                log.payload,
                style: AppTextStyle.body
                    .of(context)
                    .copyWith(color: context.colorScheme.onSurface),
              ),
            ),
          ],
        ),
        if (route != null)
          generateSection(
            title: appLocalizations.connections,
            items: [
              DetailRow.text(
                title: appLocalizations.target,
                value: route.destination,
              ),
              if (route.sourceDetail.isNotEmpty)
                DetailRow.text(
                  title: appLocalizations.app,
                  value: route.sourceDetail,
                ),
              if (route.rule.isNotEmpty)
                DetailRow.text(title: appLocalizations.rule, value: route.rule),
              DetailRow.text(
                title: appLocalizations.outboundExit,
                value: route.proxy,
              ),
              if (route.error.isNotEmpty)
                DetailRow.text(
                  title: appLocalizations.error,
                  value: route.error,
                ),
            ],
          ),
      ],
    );
  }
}
