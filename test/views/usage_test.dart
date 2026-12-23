import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:prism_ui/segmented_control.dart' as prism;
import 'package:rainclash/database/usage.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/ui/ui.dart';
import 'package:rainclash/views/dashboard/widgets/usage_today.dart';
import 'package:rainclash/views/usage/usage.dart';
import 'package:rainclash/views/usage/usage_all.dart';
import 'package:rainclash/views/usage/usage_detail.dart';
import 'package:rainclash/views/usage/usage_summary.dart';

import '../helpers/test_app.dart';

UsageSample _sample(DateTime slot, {bool direct = false, int up = 1024}) =>
    UsageSample(
      slot: slot.toUtc(),
      app: 'browser',
      domain: 'browser.example',
      host: '',
      node: direct ? 'DIRECT' : 'HK',
      direct: direct,
      up: up,
      down: 1024,
    );

bool _shows(Finder finder) => finder.evaluate().isNotEmpty;

Future<void> _until(WidgetTester tester, bool Function() holds) async {
  for (var turn = 0; !holds(); turn++) {
    if (turn == 100) fail('the expected state never came');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  setUp(() {
    usageDatabase = UsageDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await usageDatabase.close();
  });

  testWidgets('the usage card shows today and its split', (tester) async {
    final now = DateTime.now();
    final noon = DateTime(now.year, now.month, now.day, 12);
    await tester.runAsync(
      () =>
          usageDatabase.ingest(1, [_sample(noon), _sample(noon, direct: true)]),
    );
    await tester.pumpWidget(
      const TestApp(
        wrapInProviderScope: true,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: 380, child: UsageTodayCard()),
          ),
        ),
      ),
    );
    await _until(tester, () => _shows(find.text('4 KB')));
    expect(find.text('Today'), findsWidgets);
    expect(find.byType(UsageBar), findsNWidgets(7));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the usage page ranks apps, domains and nodes', (tester) async {
    final now = DateTime.now();
    final noon = DateTime(now.year, now.month, now.day, 12);
    await tester.runAsync(() => usageDatabase.ingest(1, [_sample(noon)]));
    await tester.pumpWidget(
      const TestApp(wrapInProviderScope: true, child: UsageView()),
    );
    await _until(tester, () => _shows(find.text('Apps')));
    expect(find.text('Apps'), findsOneWidget);
    expect(find.text('browser'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Domains'), 200);
    expect(find.text('Domains'), findsOneWidget);
    expect(find.text('browser.example'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Nodes'), 200);
    expect(find.text('Nodes'), findsOneWidget);
    expect(find.text('HK'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('browser'));
    await tester.pumpAndSettle();
    expect(find.byType(UsageDetailSheet), findsOneWidget);
    expect(find.text('App details'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the usage sheet opens details as pages in the same sheet', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final now = DateTime.now();
    final noon = DateTime(now.year, now.month, now.day, 12);
    await tester.runAsync(() => usageDatabase.ingest(1, [_sample(noon)]));
    await tester.pumpWidget(
      TestApp(
        wrapInProviderScope: true,
        child: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showUsageSheet(context),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await _until(tester, () => _shows(find.text('Today')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('browser'),
      200,
      scrollable: find.descendant(
        of: find.byType(UsageView),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.ensureVisible(find.text('browser'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('browser'));
    await tester.pumpAndSettle();
    expect(find.byType(UsageDetailSheet), findsOneWidget);
    expect(
      ModalRoute.of(tester.element(find.byType(UsageDetailSheet))),
      isA<PagedSheetRoute<void>>(),
    );
    expect(find.byType(NestedPagedSheet), findsOneWidget);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byType(UsageDetailSheet), findsNothing);
    expect(find.byType(UsageView), findsOneWidget);

    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(NestedPagedSheet), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the full ranking opens as a page in the traffic sheet', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final now = DateTime.now();
    final noon = DateTime(now.year, now.month, now.day, 12);
    await tester.runAsync(
      () => usageDatabase.ingest(1, [
        for (var index = 0; index < 6; index++)
          UsageSample(
            slot: noon.toUtc(),
            app: 'app$index',
            domain: 'app$index.example',
            host: '',
            node: 'HK',
            direct: false,
            up: 1024,
            down: 1024,
          ),
      ]),
    );
    await tester.pumpWidget(
      TestApp(
        wrapInProviderScope: true,
        child: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showUsageSheet(context),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await _until(tester, () => _shows(find.text('Today')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('All apps'),
      200,
      scrollable: find.descendant(
        of: find.byType(UsageView),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.ensureVisible(find.text('All apps'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('All apps'));
    await _until(tester, () => _shows(find.text('app0')));
    await tester.pumpAndSettle();
    expect(find.byType(UsageAllView), findsOneWidget);
    expect(
      ModalRoute.of(tester.element(find.byType(UsageAllView))),
      isA<PagedSheetRoute<void>>(),
    );
    expect(find.byType(NestedPagedSheet), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byType(UsageAllView), findsNothing);
    expect(find.byType(UsageView), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(NestedPagedSheet), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a sideways swipe moves between periods', (tester) async {
    final now = DateTime.now();
    final noon = DateTime(now.year, now.month, now.day, 12);
    await tester.runAsync(() => usageDatabase.ingest(1, [_sample(noon)]));
    await tester.pumpWidget(
      const TestApp(wrapInProviderScope: true, child: UsageView()),
    );
    await _until(tester, () => _shows(find.text('Apps')));
    prism.SegmentedControl<UsagePeriod> bar() =>
        tester.widget<prism.SegmentedControl<UsagePeriod>>(
          find.byType(prism.SegmentedControl<UsagePeriod>),
        );
    expect(bar().value, UsagePeriod.day);

    await tester.timedDragFrom(
      tester.getCenter(find.byType(UsageSummary)),
      const Offset(-260, 0),
      const Duration(milliseconds: 300),
    );
    await tester.pumpAndSettle();
    expect(bar().value, UsagePeriod.week);

    await tester.timedDragFrom(
      tester.getCenter(find.byType(UsageSummary)),
      const Offset(260, 0),
      const Duration(milliseconds: 300),
    );
    await tester.pumpAndSettle();
    expect(bar().value, UsagePeriod.day);
    expect(tester.takeException(), isNull);
  });
}
