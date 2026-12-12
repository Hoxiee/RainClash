import 'package:flutter_test/flutter_test.dart';
import 'package:material_new_shapes/material_new_shapes.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rainclash/subscriptions/metadata/hints.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/ui/ui.dart';
import 'package:rainclash/views/dashboard/simple/egg.dart';
import 'package:rainclash/views/dashboard/simple/power_button.dart';
import 'package:rainclash/views/dashboard/widgets/card.dart';
import 'package:rainclash/widgets/icon.dart';

import '../../helpers/test_app.dart';

Widget _app({
  required ProviderPowerShape shape,
  ProviderPowerType type = ProviderPowerType.solid,
  PowerLink link = PowerLink.on,
  PowerBadge? badge,
  VoidCallback? onPressed,
  bool enabled = true,
  bool tickers = true,
  EggConfig egg = const EggConfig(),
  ValueChanged<EggStage>? onEggStage,
}) => TestApp(
  child: TickerMode(
    enabled: tickers,
    child: Scaffold(
      body: Center(
        child: PowerButton(
          key: ValueKey((shape, type)),
          link: link,
          size: 152,
          logo: '',
          images: const AppProviderImages(),
          label: 'Toggle tunnel',
          onPressed: enabled ? onPressed ?? () {} : null,
          look: (shape: shape, type: type),
          badge: badge,
          egg: egg,
          onEggStage: onEggStage,
        ),
      ),
    ),
  ),
);

void main() {
  group('egg', () {
    const hold = Duration(milliseconds: 600);
    const config = EggConfig(hold: hold);

    testWidgets('holding a running button fires without toggling', (
      tester,
    ) async {
      var taps = 0;
      final stages = <EggStage>[];
      await tester.pumpWidget(
        _app(
          shape: ProviderPowerShape.cookie,
          egg: config,
          onPressed: () => taps++,
          onEggStage: stages.add,
        ),
      );
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(PowerButton)),
      );
      await tester.pump(eggPressDuration + const Duration(milliseconds: 50));
      expect(stages, [EggStage.holding]);
      await tester.pump();
      await tester.pump(hold);
      await tester.pump(hold);
      expect(stages.last, EggStage.fired);
      await gesture.up();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(eggTextDuration);
      expect(stages.last, EggStage.idle);
      expect(taps, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('releasing early cancels without a burst', (tester) async {
      final stages = <EggStage>[];
      await tester.pumpWidget(
        _app(
          shape: ProviderPowerShape.cookie,
          egg: config,
          onEggStage: stages.add,
        ),
      );
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(PowerButton)),
      );
      await tester.pump(eggPressDuration + const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 200));
      await gesture.up();
      await tester.pump(const Duration(seconds: 2));
      expect(stages, [EggStage.holding, EggStage.idle]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a long press does nothing while the tunnel is off', (
      tester,
    ) async {
      var taps = 0;
      final stages = <EggStage>[];
      await tester.pumpWidget(
        _app(
          shape: ProviderPowerShape.cookie,
          link: PowerLink.off,
          egg: config,
          onPressed: () => taps++,
          onEggStage: stages.add,
        ),
      );
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(PowerButton)),
      );
      await tester.pump(const Duration(seconds: 1));
      await gesture.up();
      await tester.pump(const Duration(seconds: 2));
      expect(stages, isEmpty);
      expect(taps, 1);
    });

    testWidgets('losing the connection mid-hold resets the egg', (
      tester,
    ) async {
      final stages = <EggStage>[];
      await tester.pumpWidget(
        _app(
          shape: ProviderPowerShape.cookie,
          egg: config,
          onEggStage: stages.add,
        ),
      );
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(PowerButton)),
      );
      await tester.pump(eggPressDuration + const Duration(milliseconds: 50));
      await tester.pumpWidget(
        _app(
          shape: ProviderPowerShape.cookie,
          link: PowerLink.off,
          egg: config,
          onEggStage: stages.add,
        ),
      );
      await tester.pump();
      expect(stages.last, EggStage.idle);
      await gesture.up();
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    });
  });

  for (final type in ProviderPowerType.values) {
    testWidgets('every $type shape renders each connection state', (
      tester,
    ) async {
      for (final shape in ProviderPowerShape.values) {
        for (final link in [
          PowerLink.off,
          PowerLink.connecting,
          PowerLink.on,
          PowerLink.paused,
          PowerLink.off,
        ]) {
          await tester.pumpWidget(_app(shape: shape, type: type, link: link));
          await tester.pump(const Duration(milliseconds: 500));
          expect(tester.takeException(), isNull, reason: '$shape/$type/$link');
          expect(find.byType(PowerButton), findsOneWidget);
        }
      }
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('burst stays soft and sharpBurst uses the sharp polygon', (
    tester,
  ) async {
    for (final entry in {
      ProviderPowerShape.burst: MaterialShapes.softBurst,
      ProviderPowerShape.sharpBurst: MaterialShapes.burst,
      ProviderPowerShape.pixelCircle: MaterialShapes.pixelCircle,
      ProviderPowerShape.softBoom: MaterialShapes.softBoom,
      ProviderPowerShape.boom: MaterialShapes.boom,
    }.entries) {
      await tester.pumpWidget(_app(shape: entry.key));
      final halos = tester.widgetList<ShapeBadge>(find.byType(ShapeBadge));
      expect(halos, hasLength(2));
      for (final halo in halos) {
        expect(halo.shape, same(entry.value));
      }
    }
  });

  testWidgets('new shapes remain tappable and honor disabled controls', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      _app(shape: ProviderPowerShape.pixelCircle, onPressed: () => taps++),
    );
    await tester.tap(find.byType(PowerButton));
    expect(taps, 1);
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.pixelCircle,
        enabled: false,
        onPressed: () => taps++,
      ),
    );
    await tester.tap(find.byType(PowerButton));
    expect(taps, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a spinner badge turns while a check runs', (tester) async {
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge.spinner(PowerTone.attention),
      ),
    );
    await tester.pump();
    final rotation = find.ancestor(
      of: find.byWidgetPredicate(
        (widget) =>
            widget is CustomPaint &&
            widget.painter.runtimeType.toString() == '_BadgeArcPainter',
      ),
      matching: find.byType(RotationTransition),
    );
    final first = tester.widget<RotationTransition>(rotation).turns.value;
    await tester.pump(const Duration(milliseconds: 250));
    final next = tester.widget<RotationTransition>(rotation).turns.value;
    expect(next, isNot(first));
  });

  testWidgets('the badge follows the body through a press', (tester) async {
    for (final shape in [
      ProviderPowerShape.circle,
      ProviderPowerShape.cookie,
    ]) {
      await tester.pumpWidget(
        _app(
          shape: shape,
          badge: const PowerBadge(AppGlyphs.check, PowerTone.normal),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      final body = find.byWidgetPredicate(
        (widget) =>
            widget is CustomPaint &&
            widget.painter.runtimeType.toString() == '_BodyPainter',
      );
      final badge = find.byWidgetPredicate(
        (widget) => widget is GlyphIcon && widget.glyph == AppGlyphs.check,
      );
      Rect painted(Finder finder) {
        final box = tester.renderObject<RenderBox>(finder);
        return MatrixUtils.transformRect(
          box.getTransformTo(null),
          ElasticPress.paintBoundsOf(box),
        );
      }

      Offset anchor() =>
          (painted(badge).center - painted(body).center) / painted(body).width;

      final rest = anchor();
      final restWidth = painted(body).width;
      expect(rest.dx, greaterThan(0.2), reason: '$shape');
      expect(rest.dy, greaterThan(0.2), reason: '$shape');

      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(PowerButton)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(painted(body).width, greaterThan(restWidth), reason: '$shape');
      expect((anchor() - rest).distance, lessThan(0.005), reason: '$shape');
      await gesture.up();
      await tester.pump(const Duration(seconds: 1));
    }
  });

  testWidgets('the success check clears after a short hold', (tester) async {
    final check = find.byWidgetPredicate(
      (widget) => widget is GlyphIcon && widget.glyph == AppGlyphs.check,
    );
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.check, PowerTone.normal),
      ),
    );
    await tester.pump();
    expect(check, findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(check, findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 300));
    expect(check, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an offscreen check starts its hold when seen', (tester) async {
    final check = find.byWidgetPredicate(
      (widget) => widget is GlyphIcon && widget.glyph == AppGlyphs.check,
    );
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        tickers: false,
        badge: const PowerBadge(AppGlyphs.check, PowerTone.normal),
      ),
    );
    await tester.pump(const Duration(seconds: 10));
    expect(check, findsOneWidget);
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.check, PowerTone.normal),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(check, findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 300));
    expect(check, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a new tone does not restart or revive the check', (
    tester,
  ) async {
    final check = find.byWidgetPredicate(
      (widget) => widget is GlyphIcon && widget.glyph == AppGlyphs.check,
    );
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.check, PowerTone.normal),
      ),
    );
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.check, PowerTone.quiet),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 300));
    expect(check, findsNothing);
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.check, PowerTone.normal),
      ),
    );
    await tester.pump();
    expect(check, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the egg leaves a cleared check alone', (tester) async {
    final check = find.byWidgetPredicate(
      (widget) => widget is GlyphIcon && widget.glyph == AppGlyphs.check,
    );
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.check, PowerTone.normal),
      ),
    );
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 300));
    expect(check, findsNothing);
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(PowerButton)),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 4));
    await gesture.up();
    await tester.pump(const Duration(seconds: 2));
    expect(check, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('other badges stay on the rim', (tester) async {
    final cross = find.byWidgetPredicate(
      (widget) => widget is GlyphIcon && widget.glyph == AppGlyphs.close,
    );
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.close, PowerTone.failure),
      ),
    );
    await tester.pump(const Duration(seconds: 12));
    expect(cross, findsOneWidget);
  });

  testWidgets('a later check shows again after the hold', (tester) async {
    final check = find.byWidgetPredicate(
      (widget) => widget is GlyphIcon && widget.glyph == AppGlyphs.check,
    );
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.check, PowerTone.normal),
      ),
    );
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 300));
    expect(check, findsNothing);
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.close, PowerTone.failure),
      ),
    );
    await tester.pump();
    await tester.pumpWidget(
      _app(
        shape: ProviderPowerShape.cookie,
        badge: const PowerBadge(AppGlyphs.check, PowerTone.normal),
      ),
    );
    await tester.pump();
    expect(check, findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
