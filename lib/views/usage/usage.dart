import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:prism_ui/list_leading_space.dart'
    show ListLeadingFit, ListLeadingSpace;
import 'package:prism_ui/measure.dart' show ListRowHeightContext;
import 'package:prism_ui/prism_list.dart' show PrismListView;
import 'package:prism_ui/route_motion_hold.dart' show ArrivalCacheExtentBuilder;
import 'package:prism_ui/segmented_control.dart' as prism;
import 'package:rainclash/common/common.dart';
import 'package:rainclash/database/usage.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/usage/usage_period.dart';
import 'package:rainclash/providers/action.dart';
import 'package:rainclash/providers/config.dart';
import 'package:rainclash/providers/usage.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/views/dashboard/style.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'usage_all.dart';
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
    final periods = prism.SegmentedControl<UsagePeriod>(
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
        onSelect: (index) {
          if (range == UsageRange(_period, _offset, _today)) {
            setState(() => _selected = index);
          }
        },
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
      isLoading: loading,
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
                final padding =
                    context.listInsets.page(
                      top: context.contentTopPadding,
                      bottom: 20 + context.bottomInset,
                    ) +
                    context.bodyInsets;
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
                            recognizer.onStart = (_) => _swipe = 0;
                            recognizer.onUpdate = (details) {
                              _swipe += details.delta.dx;
                            };
                            recognizer.onEnd = _swipeEnd;
                            recognizer.onCancel = () => _swipe = 0;
                          },
                        ),
                  },
                  child: ArrivalCacheExtentBuilder(
                    builder: (cacheExtent) => PrismListView(
                      controller: _controller,
                      scrollCacheExtent: cacheExtent,
                      itemCount: items.length,
                      itemBuilder: (_, index) => items[index],
                      padding: padding,
                    ),
                  ),
                );
              },
            ),
    );
  }
}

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

int usageLargest(List<UsageRank> rows) => rows.fold(
  1,
  (value, row) => value > row.up + row.down ? value : row.up + row.down,
);

String usageItemName(
  BuildContext context,
  WidgetRef ref,
  UsageDimension dimension,
  String name,
) {
  return usageShownName(
    context.appLocalizations,
    dimension,
    name,
    label: dimension == UsageDimension.app && name.isNotEmpty
        ? ref.watch(appLabelProvider(name)).value
        : null,
  );
}

class UsageRankRow extends ConsumerWidget {
  const UsageRankRow({
    super.key,
    required this.dimension,
    required this.rank,
    required this.largest,
    this.onTap,
  });

  final UsageDimension dimension;
  final UsageRank rank;
  final int largest;
  final VoidCallback? onTap;

  static const _verticalPadding = 11.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final total = rank.up + rank.down;
    final name = usageItemName(context, ref, dimension, rank.name);
    // The names folded together have no one item to open.
    final folded = rank.name.isEmpty && dimension != UsageDimension.app;
    final mark = dimension == UsageDimension.app
        ? UsageAppMark(name: rank.name, shown: name)
        : null;
    return DecorationListItem(
      minVerticalPadding: _verticalPadding,
      minHeight: mark == null
          ? null
          : math.max(
              context.listRowHeight,
              mark.visibleSize(context) + 2 * _verticalPadding,
            ),
      leading: mark,
      onPressed: folded ? null : onTap,
      title: Row(
        spacing: 12,
        children: [
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: folded
                  ? TextStyle(color: context.colorScheme.onSurfaceVariant)
                  : null,
            ),
          ),
          Text(
            dashboardTraffic(total),
            style: context.listValueStyle.toTabular,
          ),
        ],
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 7),
        child: ClipRSuperellipse(
          borderRadius: AppRadius.full,
          child: SizedBox(
            height: 4,
            child: ColoredBox(
              color: SurfaceLevel.inset.colorOf(context.colorScheme),
              child: FractionallySizedBox(
                alignment: AlignmentDirectional.centerStart,
                widthFactor: (total / largest).clamp(0.02, 1),
                child: ColoredBox(color: context.colorScheme.primary),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class UsageAppMark extends StatelessWidget implements ListLeadingSpace {
  const UsageAppMark({
    super.key,
    required this.name,
    required this.shown,
    this.size = 40,
  });

  final String name;
  final String shown;
  final double size;

  static double _bodyOf(double size) =>
      (size * _hostAppIconBody).roundToDouble();

  static double get _hostAppIconBody => switch (Platform.operatingSystem) {
    'macos' => 0.805,
    'android' || 'windows' => 1.0,
    _ => 0.875,
  };

  @override
  ListLeadingFit leadingFitIn(BuildContext context) =>
      ListLeadingFit.ink((size - _bodyOf(size)) / 2);

  /// What the icon draws of its [size], without the margin it declares.
  double visibleSize(BuildContext context) =>
      size - 2 * leadingFitIn(context).ink;

  @override
  Widget build(BuildContext context) {
    final body = _bodyOf(size);
    final fallback = Center(
      child: InsetWell(
        size: body,
        label: shown.characters.firstOrNull?.toUpperCase() ?? '',
        style: AppTextStyle.body.of(context, emphasized: true),
      ),
    );
    if (name.isEmpty) {
      return SizedBox.square(dimension: size, child: fallback);
    }
    return SizedBox.square(
      dimension: size,
      child: Stack(
        fit: StackFit.passthrough,
        alignment: Alignment.center,
        children: [
          fallback,
          PackageIcon(packageName: name, size: body),
        ],
      ),
    );
  }
}
