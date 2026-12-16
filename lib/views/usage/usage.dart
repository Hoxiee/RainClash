import 'dart:async';

import 'package:rainclash/common/common.dart';
import 'package:rainclash/database/usage.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/usage/usage_period.dart';
import 'package:rainclash/providers/action.dart';
import 'package:rainclash/providers/config.dart';
import 'package:rainclash/providers/usage.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:prism_ui/connected_button.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'usage_all.dart';
import 'usage_rows.dart';
import 'usage_detail.dart';
import 'usage_summary.dart';

const _dimensions = [
  UsageDimension.app,
  UsageDimension.domain,
  UsageDimension.node,
];

typedef _Shown = ({
  UsageRange range,
  int? selected,
  int from,
  int to,
  List<UsageSum> bars,
  List<UsageTop> tops,
});

Future<void> showUsageSheet(BuildContext context) {
  if (isSheetPage(context)) {
    return Navigator.of(
      context,
    ).push(PagedSheetRoute<void>(builder: (_) => const UsageView()));
  }
  return showSheet<void>(
    context: context,
    props: nestedPagedSheetProps,
    builder: (_) => NestedPagedSheet(builder: (_) => const UsageView()),
  );
}

void _push(BuildContext context, Widget view) {
  if (isSheetPage(context)) {
    unawaited(
      Navigator.of(context).push(PagedSheetRoute<void>(builder: (_) => view)),
    );
    return;
  }
  unawaited(BaseNavigator.push(context, view));
}

void turnOnUsage(WidgetRef ref) {
  ref
      .read(appSettingProvider.notifier)
      .update((state) => state.copyWith(trafficStatistics: true));
}

class UsageView extends ConsumerStatefulWidget {
  const UsageView({super.key});

  @override
  ConsumerState<UsageView> createState() => _UsageViewState();
}

class _UsageViewState extends ConsumerState<UsageView>
    with WidgetsBindingObserver, ActivePollingMixin<UsageView> {
  static const _columnsFrom = 840.0;
  static const _periodsWidth = 300.0;

  late final ScrollController _controller;
  late var _period = ref.read(appSettingProvider).usagePeriod;
  var _offset = 0;
  var _today = _currentDay();
  int? _selected;
  _Shown? _shown;
  var _error = false;
  var _swipe = 0.0;

  static DateTime _currentDay() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  @override
  Duration get pollInterval => const Duration(minutes: 1);

  @override
  Future<void> poll(PollGuard isCurrent) async {
    await ref.read(usageActionProvider.notifier).collect();
    if (!isCurrent()) return;
    if (_currentDay() != _today) {
      setState(() {
        _today = _currentDay();
        _selected = null;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    // No design library is imported to load these.
    unawaited(initializeDateFormatting());
    _controller = sheetScrollController(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(ref.read(usageActionProvider.notifier).collect());
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _show(UsagePeriod period, int offset) {
    setState(() {
      _period = period;
      _offset = offset;
      _selected = null;
    });
  }

  void _selectPeriod(UsagePeriod period) {
    if (period == _period) return;
    _show(period, 0);
    ref
        .read(appSettingProvider.notifier)
        .update((state) => state.copyWith(usagePeriod: period));
  }

  void _swipeEnd(DragEndDetails details) {
    final distance = _swipe;
    _swipe = 0;
    final velocity = details.primaryVelocity ?? 0;
    if (distance.abs() < 48 && velocity.abs() < 160) return;
    final forward = distance < 0 || velocity < 0;
    const periods = UsagePeriod.values;
    final next = periods.indexOf(_period) + (forward ? 1 : -1);
    if (next < 0 || next >= periods.length) return;
    _selectPeriod(periods[next]);
  }

  /// The last period read in full, so a switch never empties the page.
  _Shown? _read() {
    final range = UsageRange(_period, _offset, _today);
    // An hour has only its total stored, so the rankings stay on its day.
    final day = _period == UsagePeriod.day || _selected == null
        ? null
        : usageDay(range.dateOfBar(_selected!));
    final from = day ?? range.from;
    final to = day ?? range.to;
    final barState = ref.watch(usageBarsProvider(range));
    final tops = [
      for (final dimension in _dimensions)
        ref.watch(usageTopProvider(dimension, from, to)),
    ];
    _error = barState.hasError || tops.any((top) => top.hasError);
    final bars = barState.value;
    if (!_error && bars != null && tops.every((top) => top.hasValue)) {
      _shown = (
        range: range,
        selected: _selected,
        from: from,
        to: to,
        bars: bars,
        tops: [
          for (final top in tops)
            top.value ?? (rows: const <UsageRank>[], count: 0),
        ],
      );
    }
    return _shown;
  }

  List<Widget> _items(
    _Shown shown, {
    required bool recording,
    required bool wide,
  }) {
    final l = context.appLocalizations;
    final (:range, :selected, :from, :to, :bars, :tops) = shown;
    final hour = range.period == UsagePeriod.day && selected != null;
    final note = hour ? l.usageAllDay(usageRangeTitle(context, range)) : null;
    final scope =
        note ??
        (selected == null
            ? usageRangeTitle(context, range)
            : usageBarName(context, range, selected));
    final periods = ConnectedButtonBar<UsagePeriod>(
      segments: [
        (UsagePeriod.day, l.usageDay),
        (UsagePeriod.week, l.usageWeek),
        (UsagePeriod.month, l.usageMonth),
      ],
      value: _period,
      onChanged: _selectPeriod,
    );
    final sections = [
      for (final (index, dimension) in _dimensions.indexed)
        _Ranking(
          dimension: dimension,
          top: tops[index],
          note: note,
          scope: scope,
          range: range,
          from: from,
          to: to,
        ),
    ];
    return [
      if (!recording) ...const [_OffNotice(), SizedBox(height: 12)],
      if (wide)
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: SizedBox(width: _periodsWidth, child: periods),
        )
      else
        periods,
      const SizedBox(height: 12),
      UsageSummary(
        range: range,
        bars: bars,
        selected: selected,
        wide: wide,
        onSelect: (index) => setState(() => _selected = index),
        onOlder: () => _show(_period, _offset + 1),
        onNewer: _offset == 0 ? null : () => _show(_period, _offset - 1),
      ),
      if (wide)
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 16,
          children: [for (final section in sections) Expanded(child: section)],
        )
      else
        ...sections,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final shown = _read();
    final recording = ref.watch(
      appSettingProvider.select((state) => state.trafficStatistics),
    );
    final history = recording ? null : ref.watch(usageRecordedProvider);
    final recorded = history == null || history.hasError ? true : history.value;
    final loading = recorded == null || (recorded && shown == null && !_error);
    return CommonScaffold(
      title: l.trafficUsage,
      body: loading
          ? const SizedBox.expand()
          : recorded && shown == null
          ? NullStatus(
              label: l.error,
              description: l.usageNoTraffic,
              illustration: NullStatusIllustration.data,
            )
          : !recorded
          ? NullStatus(
              label: l.usageOff,
              description: l.usageOffDesc,
              illustration: NullStatusIllustration.data,
              action: TonalButton(
                size: TonalButtonSize.bar,
                label: l.turnOn,
                onPressed: () => turnOnUsage(ref),
              ),
            )
          : LayoutBuilder(
              builder: (context, constraints) {
                final items = _items(
                  shown!,
                  recording: recording,
                  wide: constraints.maxWidth >= _columnsFrom,
                );
                return RawGestureDetector(
                  behavior: HitTestBehavior.translucent,
                  gestures: {
                    _PeriodSwipeRecognizer:
                        GestureRecognizerFactoryWithHandlers<
                          _PeriodSwipeRecognizer
                        >(
                          () => _PeriodSwipeRecognizer(
                            canGoBack: () => _period != UsagePeriod.day,
                            backSign: () =>
                                Directionality.of(context) == TextDirection.rtl
                                ? -1
                                : 1,
                          ),
                          (recognizer) {
                            recognizer.onStart = (_) {
                              _swipe = 0;
                            };
                            recognizer.onUpdate = (details) {
                              _swipe += details.delta.dx;
                            };
                            recognizer.onEnd = _swipeEnd;
                            recognizer.onCancel = () {
                              _swipe = 0;
                            };
                          },
                        ),
                  },
                  child: ListView.builder(
                    controller: _controller,
                    itemCount: items.length,
                    itemBuilder: (_, index) => items[index],
                    padding: context.listInsets.page(
                      top: context.contentTopPadding,
                      bottom: 20 + context.bottomInset,
                    ),
                  ),
                );
              },
            ),
    );
  }
}

/// A period swipe that lets a swipe toward the previous page win at the first
/// period, so the route's drag back can follow the finger instead.
class _PeriodSwipeRecognizer extends HorizontalDragGestureRecognizer {
  _PeriodSwipeRecognizer({required this.canGoBack, required this.backSign});

  final bool Function() canGoBack;
  final int Function() backSign;

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) {
    if (!canGoBack() && globalDistanceMoved * backSign() > 0) {
      return false;
    }
    return super.hasSufficientGlobalDistanceToAccept(
      pointerDeviceKind,
      deviceTouchSlop,
    );
  }
}

class _OffNotice extends ConsumerWidget {
  const _OffNotice();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.appLocalizations;
    return generateGroup([
      DecorationListItem(
        title: Text(l.usageOff),
        subtitle: Text(l.usageOffNotice),
        trailing: TonalButton(
          label: l.turnOn,
          onPressed: () => turnOnUsage(ref),
        ),
      ),
    ]);
  }
}

class _Ranking extends StatelessWidget {
  const _Ranking({
    required this.dimension,
    required this.top,
    required this.note,
    required this.scope,
    required this.range,
    required this.from,
    required this.to,
  });

  final UsageDimension dimension;
  final UsageTop top;
  final String? note;
  final String scope;
  final UsageRange range;
  final int from;
  final int to;

  @override
  Widget build(BuildContext context) {
    final rows = top.rows;
    if (rows.isEmpty) {
      return const SizedBox.shrink();
    }
    final largest = usageLargest(rows);
    final note = this.note;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListHeader(
          title: usageDimensionTitle(context, dimension),
          trailing: note == null
              ? null
              : Text(note, style: context.listCaptionStyle),
        ),
        generateGroup([
          for (final row in rows)
            MemoBuilder(
              inputs: [dimension, row, largest, scope, range, from, to],
              builder: (context) => UsageRankRow(
                dimension: dimension,
                rank: row,
                largest: largest,
                onTap: () => showUsageDetail(
                  context,
                  dimension: dimension,
                  name: row.name,
                  scope: scope,
                  range: range,
                  from: from,
                  to: to,
                ),
              ),
            ),
          if (top.count > rows.length) _buildAll(context),
        ]),
      ],
    );
  }

  Widget _buildAll(BuildContext context) {
    final l = context.appLocalizations;
    return DecorationListItem(
      title: Text(switch (dimension) {
        UsageDimension.app => l.usageAllApps,
        UsageDimension.domain || UsageDimension.host => l.usageAllDomains,
        UsageDimension.node => l.usageAllNodes,
      }),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 8,
        children: [
          Text('${top.count}', style: context.listValueStyle.toTabular),
          GlyphIcon(
            AppGlyphs.chevronForward,
            size: 16,
            color: context.colorScheme.onSurfaceVariant,
          ),
        ],
      ),
      onPressed: () => _push(
        context,
        UsageAllView(
          dimension: dimension,
          scope: scope,
          range: range,
          from: from,
          to: to,
        ),
      ),
    );
  }
}
