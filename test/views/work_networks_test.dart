import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rainclash/l10n/l10n.dart';
import 'package:rainclash/views/work_networks.dart';
import 'package:rainclash/work/session.dart';

import '../helpers/preferences.dart';
import '../helpers/test_app.dart';
import '../work/presentation_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late WorkPresentation fixture;
  setUpAll(mockPreferences);
  setUp(() async {
    fixture = WorkPresentation();
    await fixture.prepare();
  });
  tearDown(() => fixture.database.close());

  Future<AppLocalizations> mount(
    WidgetTester tester, {
    WorkConnection connection = WorkConnection.disabled,
    bool safe = false,
    bool empty = false,
  }) async {
    tester.view.physicalSize = const Size(1100, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TestApp(
        overrides: fixture.overrides(
          connection: connection,
          safe: safe,
          empty: empty,
        ),
        child: const WorkNetworksView(),
      ),
    );
    await tester.pumpAndSettle();
    return AppLocalizations.of(tester.element(find.byType(WorkNetworksView)));
  }

  testWidgets('empty definitions retain import and prerequisite actions', (
    tester,
  ) async {
    final l = await mount(tester, empty: true);
    expect(find.text(l.workOff), findsOneWidget);
    expect(find.text('Acme Work'), findsNothing);
    await tester.tap(find.byTooltip(l.importFile));
    await tester.pumpAndSettle();
    expect(find.text(l.workCoverage), findsOneWidget);
    expect(find.byType(TextField), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Safe Mode permits import and disables protection changes', (
    tester,
  ) async {
    final l = await mount(tester, safe: true);
    expect(find.text(l.workSafeMode), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, l.workEnable))
          .onPressed,
      isNull,
    );
    await tester.tap(find.byTooltip(l.importFile));
    await tester.pumpAndSettle();
    expect(find.text(l.workCoverage), findsOneWidget);
    expect(fixture.calls, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'activation failure restores controls and displays prerequisites',
    (tester) async {
      final l = await mount(tester);
      await tester.tap(find.widgetWithText(TextButton, l.workEnable));
      await tester.pumpAndSettle();
      expect(fixture.session!.busy, false);
      expect(find.text(l.workPrerequisites), findsWidgets);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, l.workEnable))
            .onPressed,
        isNotNull,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('readiness and closed admission have separate visible states', (
    tester,
  ) async {
    final l = await mount(tester, connection: WorkConnection.blocked);
    expect(find.text(l.workBlocked), findsOneWidget);
    expect(find.text(l.workReady), findsNothing);
    fixture.session!.report = WorkReport(fixture.report(WorkConnection.ready));
    fixture.session!.changed();
    await tester.pump();
    expect(find.text(l.workReady), findsOneWidget);
    expect(find.text(l.workBlocked), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
    expect(tester.takeException(), isNull);
  });
}
