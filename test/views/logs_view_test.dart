import 'dart:math';

import 'package:rainclash/common/common.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/state.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/views/views.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/segmented_control.dart';

import '../helpers/glyph_finders.dart';
import '../helpers/scrollbar.dart';
import '../helpers/test_app.dart';

const _wide = Size(1400, 1000);
const _phone = Size(420, 900);

void main() {
  const logCount = 200;

  late ProviderContainer container;

  List<Log> seedLogs() => List.generate(
    logCount,
    (i) => Log(payload: 'log $i', dateTime: '2024-01-01 12:00:$i'),
  );

  Future<void> pumpLogsView(
    WidgetTester tester, {
    Size size = _wide,
    List<Log>? logs,
    bool withStatusManager = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    container = ProviderContainer();
    addTearDown(container.dispose);
    globalState.container = container;
    container.read(viewSizeProvider.notifier).value = size;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          withStatusManager: withStatusManager,
          child: const LogsView(),
        ),
      ),
    );
    final notifier = container.read(logsProvider.notifier);
    for (final log in logs ?? seedLogs()) {
      notifier.add(log);
    }
    await tester.pump(const Duration(milliseconds: 301));
    await tester.pumpAndSettle();
  }

  const hintKey = ValueKey('scrollbarHintPill');

  Finder hintFinder() => find.byKey(hintKey);

  testWidgets('holding the scrollbar thumb floats the time hint beside it', (
    tester,
  ) async {
    await pumpLogsView(tester);
    expect(hintFinder(), findsNothing);

    final thumb = await revealScrollbarThumb(tester);
    final gesture = await tester.startGesture(thumb);
    await gesture.moveBy(const Offset(0, -1));
    await tester.pump();

    expect(hintFinder(), findsOneWidget);
    final label = tester.widget<Text>(
      find.descendant(of: find.byKey(hintKey), matching: find.byType(Text)),
    );
    expect(seedLogs().map((log) => log.dateTime), contains(label.data));

    final scrollableRect = tester.getRect(find.byType(Scrollable).first);
    // The list starts below the filter row, so the scrollbar track starts at
    // its top. The minimum thumb length is 48, so at the newest end the thumb
    // center rests 24 dp below the track's top edge.
    final trackTop = scrollableRect.top;
    expect(tester.getCenter(find.byKey(hintKey)).dy, closeTo(trackTop + 24, 6));

    await gesture.moveBy(const Offset(0, 2000));
    await tester.pump();
    // Nothing floats over the foot, so the pill follows the thumb all the
    // way down and rests centred on it, the thumb being the track's share of
    // the content.
    final position = tester
        .widget<Scrollable>(find.byType(Scrollable).first)
        .controller!
        .position;
    final thumbExtent = max(
      48.0,
      (scrollableRect.bottom - trackTop) *
          position.viewportDimension /
          (position.maxScrollExtent + position.viewportDimension),
    );
    expect(
      tester.getCenter(find.byKey(hintKey)).dy,
      closeTo(scrollableRect.bottom - thumbExtent / 2, 2),
    );

    await gesture.up();
    // The pill outlives the gesture briefly so letting go and grabbing again
    // does not blink it.
    await tester.pump(const Duration(milliseconds: 100));
    expect(hintFinder(), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(hintFinder(), findsNothing);
  });

  testWidgets('auto scroll-to-end on new logs keeps the hint hidden', (
    tester,
  ) async {
    await pumpLogsView(tester);
    expect(hintFinder(), findsNothing);

    container
        .read(logsProvider.notifier)
        .add(const Log(payload: 'log new', dateTime: '2024-01-01 12:00:new'));
    await tester.pump(const Duration(milliseconds: 301));
    await tester.pumpAndSettle();

    expect(hintFinder(), findsNothing);
  });

  testWidgets('a one-line log is only as tall as its content', (tester) async {
    await tester.pumpWidget(
      const TestApp(
        child: Scaffold(
          body: Column(
            children: [
              LogItem(
                log: Log(payload: 'short', dateTime: '2024-01-01 12:00:00'),
              ),
            ],
          ),
        ),
      ),
    );

    final item = tester.getRect(find.byType(LogItem));
    final header = tester.getRect(find.byType(RecordHeader));
    final body = tester.getRect(find.byType(SelectableText));
    expect(header.top - item.top, 10);
    expect(item.bottom - body.bottom, 12);
  });

  testWidgets('tapping the level reports it for filtering', (tester) async {
    String? clicked;
    await tester.pumpWidget(
      TestApp(
        child: Scaffold(
          body: LogItem(
            log: const Log(
              logLevel: LogLevel.warning,
              payload:
                  '[TCP] dial Proxy 10.0.0.2:1 --> a.example:443 error: EOF',
              dateTime: '2024-01-01 12:00:00',
            ),
            onClick: (value) => clicked = value,
          ),
        ),
      ),
    );

    await tester.tap(find.text('warning'));

    expect(clicked, 'warning');
  });

  testWidgets('wide status tabs filter logs and update their counts', (
    tester,
  ) async {
    await pumpLogsView(
      tester,
      logs: const [
        Log(
          logLevel: LogLevel.error,
          payload: 'boom',
          dateTime: '2024-01-01 12:00:01',
        ),
        Log(
          logLevel: LogLevel.warning,
          payload: 'warn',
          dateTime: '2024-01-01 12:00:02',
        ),
        Log(payload: 'info log', dateTime: '2024-01-01 12:00:03'),
      ],
    );

    final tabs = find.byWidgetPredicate((widget) => widget is SegmentedControl);
    expect(tabs, findsOneWidget);
    expect(find.text('All 3'), findsOneWidget);
    expect(find.text('error 1'), findsOneWidget);
    expect(find.text('warning 1'), findsOneWidget);
    expect(find.text('info 1'), findsOneWidget);
    expect(find.text('debug 0'), findsOneWidget);
    expect(find.text('boom'), findsOneWidget);
    expect(find.text('warn'), findsOneWidget);
    expect(find.text('info log'), findsOneWidget);

    await tester.tap(find.text('error 1'));
    await tester.pumpAndSettle();
    expect(find.text('boom'), findsOneWidget);
    expect(find.text('warn'), findsNothing);
    expect(find.text('info log'), findsNothing);

    container
        .read(logsProvider.notifier)
        .add(
          const Log(
            logLevel: LogLevel.error,
            payload: 'boom again',
            dateTime: '2024-01-01 12:00:04',
          ),
        );
    await tester.pump(const Duration(milliseconds: 301));
    await tester.pumpAndSettle();
    expect(find.text('All 4'), findsOneWidget);
    expect(find.text('error 2'), findsOneWidget);
    expect(find.text('boom again'), findsOneWidget);
  });

  testWidgets('phone status picker narrows the list by level', (tester) async {
    await pumpLogsView(
      tester,
      size: _phone,
      logs: const [
        Log(
          logLevel: LogLevel.error,
          payload: 'boom',
          dateTime: '2024-01-01 12:00:01',
        ),
        Log(
          logLevel: LogLevel.warning,
          payload: 'warn',
          dateTime: '2024-01-01 12:00:02',
        ),
        Log(payload: 'info log', dateTime: '2024-01-01 12:00:03'),
      ],
    );

    expect(
      find.byWidgetPredicate((widget) => widget is SegmentedControl),
      findsNothing,
    );
    expect(find.text('All'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);

    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    Finder inMenu(Finder finder) =>
        find.descendant(of: find.byType(CommonPopupMenu), matching: finder);
    await tester.tap(inMenu(find.text('warning')));
    await tester.pumpAndSettle();

    expect(find.text('warn'), findsOneWidget);
    expect(find.text('boom'), findsNothing);
    expect(find.text('info log'), findsNothing);
  });

  testWidgets('phone app bar menu offers export and sets the log level', (
    tester,
  ) async {
    await pumpLogsView(tester, size: _phone, logs: const []);
    final appLocalizations = currentAppLocalizations;
    expect(
      container.read(patchClashConfigProvider).logLevel,
      isNot(LogLevel.warning),
    );

    await tester.tap(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.byGlyph(AppGlyphs.more),
      ),
    );
    await tester.pumpAndSettle();
    Finder inMenu(Finder finder) =>
        find.descendant(of: find.byType(CommonPopupMenu), matching: finder);
    expect(inMenu(find.text(appLocalizations.exportLogs)), findsOneWidget);
    expect(inMenu(find.text(appLocalizations.logLevel)), findsOneWidget);

    await tester.tap(inMenu(find.text(appLocalizations.logLevel)).last);
    await tester.pumpAndSettle();
    await tester.tap(inMenu(find.text(LogLevel.warning.name)));
    await tester.pumpAndSettle();

    expect(container.read(patchClashConfigProvider).logLevel, LogLevel.warning);
    final scaffold = tester.widget<CommonScaffold>(find.byType(CommonScaffold));
    final levelItem = scaffold.menuItems.firstWhere(
      (item) => item.label == appLocalizations.logLevel,
    );
    expect(levelItem.subtitle, LogLevel.warning.name);
    expect(
      scaffold.iconActions.any((action) => action.glyph == AppGlyphs.export),
      isFalse,
    );
    expect(
      scaffold.iconActions.any((action) => action.glyph == AppGlyphs.support),
      isTrue,
    );
  });

  testWidgets('phone taps a log into a selectable detail sheet and copies it', (
    tester,
  ) async {
    const log = Log(
      logLevel: LogLevel.error,
      payload: '[TCP] dial Proxy 10.0.0.2:1 --> a.example:443 error: EOF',
      dateTime: '2024-01-01 12:00:00',
    );
    final appLocalizations = currentAppLocalizations;
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await pumpLogsView(
      tester,
      size: _phone,
      logs: const [log],
      withStatusManager: true,
    );
    expect(find.byType(SelectableText), findsNothing);

    await tester.tap(find.byType(RecordTimestamp));
    await tester.pumpAndSettle();

    expect(
      find.text(appLocalizations.details(appLocalizations.log)),
      findsOneWidget,
    );
    expect(find.byType(SelectableText), findsOneWidget);
    expect(find.text(log.payload), findsOneWidget);

    await tester.tap(find.byTooltip(appLocalizations.copy));
    await tester.pumpAndSettle();

    expect(copied, '${log.dateTime} [${log.logLevel.name}] ${log.payload}');
    expect(find.text(appLocalizations.copySuccess), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  group('LogListController', () {
    final logs = seedLogs();

    test('keeps trimmed logs while auto scroll is off', () {
      final controller = LogListController();
      addTearDown(controller.dispose);
      controller.setLogs(logs.sublist(0, 100));
      controller.setAutoScrollToEnd(false);

      controller.setLogs(logs.sublist(10, 110));

      expect(controller.value.logs, logs.sublist(0, 110));
    });

    test('resume replaces the retained logs and follows the end', () {
      final controller = LogListController();
      addTearDown(controller.dispose);
      controller.setLogs(logs.sublist(0, 100));
      controller.setAutoScrollToEnd(false);
      controller.setLogs(logs.sublist(10, 110));

      final latest = logs.sublist(20, 120);
      controller.resumeAutoScrollToEnd(latest);

      expect(controller.value.autoScrollToEnd, isTrue);
      expect(controller.value.logs, latest);
      controller.setLogs(logs.sublist(30, 130));
      expect(controller.value.logs, logs.sublist(30, 130));
    });
  });
}
