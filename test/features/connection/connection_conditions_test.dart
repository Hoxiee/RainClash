import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/connection/connection_filter_row.dart';
import 'package:rainclash/features/connection/connection_filters.dart';
import 'package:rainclash/l10n/l10n.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/ui/icons/icons.dart';

import '../../helpers/glyph_finders.dart';
import '../../helpers/test_app.dart';

TrackerInfo _tracker({
  required String id,
  required String host,
  String process = 'curl',
  DateTime? closedAt,
}) => TrackerInfo(
  id: id,
  start: DateTime.utc(2026),
  closedAt: closedAt,
  metadata: Metadata(
    network: 'tcp',
    host: host,
    destinationIP: '1.1.1.1',
    destinationPort: '443',
    process: process,
  ),
  chains: const ['Proxy'],
  rule: 'DOMAIN',
  rulePayload: host,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ConditionFilterController<TrackerInfo, ConnectionStatus> controller;

  setUp(() {
    controller = connectionFilters()
      ..offer([
        _tracker(id: 'a', host: 'alpha.test', process: 'curl'),
        _tracker(id: 'b', host: 'beta.test', process: 'wget'),
      ]);
  });

  tearDown(() => controller.dispose());

  Future<void> pumpRow(WidgetTester tester) async {
    await tester.pumpWidget(
      TestApp(
        child: ConditionFilterRow<TrackerInfo, ConnectionStatus>(
          controller: controller,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('adds an equals condition through the dialog', (tester) async {
    await pumpRow(tester);
    final l10n = AppLocalizations.current;

    expect(find.text(l10n.conditionRows), findsNothing);

    await tester.tap(find.byTooltip(l10n.addCondition));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.app).last);
    await tester.tap(find.text(l10n.conditionEquals));
    await tester.enterText(find.byType(TextField), 'alpha');
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, l10n.add));
    await tester.pumpAndSettle();

    expect(controller.conditions, hasLength(1));
    expect(controller.conditions.single.field, ConnectionField.app);
    expect(controller.conditions.single.match, ConditionMatch.equals);
    expect(controller.conditions.single.value, 'alpha');
    expect(find.text(l10n.conditionRows), findsOneWidget);
    expect(find.textContaining('alpha', findRichText: true), findsWidgets);
  });

  testWidgets('edits a condition and deletes it from the chip', (tester) async {
    controller.addCondition(ConnectionCondition(ConnectionField.host, 'alpha'));
    await pumpRow(tester);
    final l10n = AppLocalizations.current;

    await tester.tap(find.textContaining('alpha', findRichText: true));
    await tester.pumpAndSettle();
    expect(find.text(l10n.editCondition), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'gamma');
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, l10n.save));
    await tester.pumpAndSettle();

    expect(controller.conditions.single.value, 'gamma');
    expect(find.textContaining('gamma', findRichText: true), findsWidgets);

    await tester.tap(find.byGlyph(AppGlyphs.close));
    await tester.pumpAndSettle();

    expect(controller.conditions, isEmpty);
  });

  testWidgets('clears conditions and filters together', (tester) async {
    controller
      ..addCondition(ConnectionCondition(ConnectionField.host, 'alpha'))
      ..add(const RecordFilter(RecordFacetKind.app, 'curl'));
    await pumpRow(tester);

    await tester.tap(find.text(AppLocalizations.current.clearAll));
    await tester.pumpAndSettle();

    expect(controller.conditions, isEmpty);
    expect(controller.filters, isEmpty);
    expect(find.text(AppLocalizations.current.conditionRows), findsNothing);
  });

  testWidgets('the status menu narrows the controller', (tester) async {
    await pumpRow(tester);

    await tester.tap(find.text(ConnectionStatus.all.label));
    await tester.pumpAndSettle();
    await tester.tap(find.text(ConnectionStatus.active.label));
    await tester.pumpAndSettle();

    expect(controller.status, ConnectionStatus.active);
    expect(find.text(ConnectionStatus.active.label), findsWidgets);
  });
}
