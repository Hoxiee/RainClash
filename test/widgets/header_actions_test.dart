import 'package:prism_ui/metrics.dart' show listLeadingGlyphInkInset;
import 'package:rainclash/state.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

void _noop() {}

const _width = 520.0;

List<Widget> _actions() => const [
  CommonMinIconButtonTheme(
    child: IconButton.filledTonal(
      tooltip: 'Delete',
      onPressed: _noop,
      icon: GlyphIcon(AppGlyphs.delete, fill: 1),
    ),
  ),
  CommonMinIconButtonTheme(
    child: IconButton.filledTonal(
      tooltip: 'Select all',
      onPressed: _noop,
      icon: GlyphIcon(AppGlyphs.selectAll),
    ),
  ),
];

const _data = [
  IconButtonData(glyph: AppGlyphs.delete, tooltip: 'Delete', onPressed: _noop),
  IconButtonData(
    glyph: AppGlyphs.selectAll,
    tooltip: 'Select all',
    onPressed: _noop,
  ),
];

Future<void> _pumpHeader(WidgetTester tester, Widget header) async {
  tester.view.physicalSize = const Size(_width, 200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    TestApp(
      child: Builder(
        builder: (context) {
          globalState.measure = Measure.of(context, 1);
          return Material(
            child: Align(alignment: Alignment.topCenter, child: header),
          );
        },
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a list header ends its last glyph ink at its inner inset', (
    tester,
  ) async {
    await _pumpHeader(
      tester,
      const ListHeader(title: 'Exclude SSIDs', actions: _data),
    );
    final context = tester.element(find.byType(ListHeader));
    final glyph = tester.getRect(
      find.byWidgetPredicate(
        (widget) => widget is GlyphIcon && widget.glyph == AppGlyphs.selectAll,
      ),
    );
    final ink = listLeadingGlyphInkInset * glyph.width / Glyph.size;
    final first = tester.getRect(find.byTooltip('Delete'));
    final second = tester.getRect(find.byTooltip('Select all'));

    expect(
      _width - (glyph.right - ink),
      closeTo(listHeaderPaddingOf(context).right, 0.001),
    );
    expect(second.left, first.right);
  });

  testWidgets('a header spaces its actions like an app bar', (tester) async {
    await _pumpHeader(
      tester,
      InfoHeader(
        info: const Info(label: 'Added rules'),
        actions: _actions(),
      ),
    );
    final first = tester.getRect(find.byTooltip('Delete'));
    final second = tester.getRect(find.byTooltip('Select all'));

    expect(second.left - first.right, appBarActionSpace);
  });

  testWidgets('actions stand bare beside a list header title', (tester) async {
    Offset titleInHeader() =>
        tester.getTopLeft(find.text('Rules')) -
        tester.getTopLeft(find.byType(ListHeader));
    await _pumpHeader(tester, const ListHeader(title: 'Rules'));
    final bare = titleInHeader();
    final bareSize = tester.getSize(find.byType(ListHeader));
    await _pumpHeader(tester, const ListHeader(title: 'Rules', actions: _data));
    final title = tester.getRect(find.text('Rules'));
    final glyphFinder = find.byWidgetPredicate(
      (widget) => widget is GlyphIcon && widget.glyph == AppGlyphs.delete,
    );
    final glyph = tester.getRect(glyphFinder);
    final context = tester.element(glyphFinder);

    expect(titleInHeader(), bare);
    expect(tester.getSize(find.byType(ListHeader)), bareSize);
    expect(glyph.center.dy, closeTo(title.center.dy, 0.5));
    expect(tester.widget<GlyphIcon>(glyphFinder).fill, 0);
    expect(IconTheme.of(context).color, context.colorScheme.primary);
  });
}
