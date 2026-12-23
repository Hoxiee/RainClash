import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rainclash/views/dashboard/widgets/exit_flag_globe.dart';

import '../../helpers/test_app.dart';

class _HeldFlags extends CachingAssetBundle {
  var release = Completer<void>();

  @override
  Future<ByteData> load(String key) async {
    if (key.startsWith('assets/images/flags/')) {
      await release.future;
    }
    return rootBundle.load(key);
  }

  @override
  Future<String> loadString(String key, {bool cache = true}) =>
      rootBundle.loadString(key, cache: false);
}

class _SphereFlags extends CachingAssetBundle {
  var release = Completer<void>()..complete();
  String? missing;
  var loads = 0;

  @override
  Future<ByteData> load(String key) => rootBundle.load(key);

  @override
  Future<String> loadString(String key, {bool cache = true}) async {
    loads++;
    await release.future;
    if (key.endsWith('/$missing.svg')) {
      throw FlutterError('no asset $key');
    }
    return rootBundle.loadString(key, cache: false);
  }
}

class _GlobeHost extends StatefulWidget {
  const _GlobeHost({super.key, this.initial = 'GB', this.size = 48});

  final String? initial;
  final double size;

  @override
  State<_GlobeHost> createState() => _GlobeHostState();
}

class _GlobeHostState extends State<_GlobeHost> {
  String? _code;

  @override
  void initState() {
    super.initState();
    _code = widget.initial;
  }

  void moveTo(String? code) => setState(() => _code = code);

  @override
  Widget build(BuildContext context) {
    return Center(
      child: CountryFlagGlobe(
        code: _code,
        size: widget.size,
        fallback: SizedBox.square(
          dimension: widget.size,
          child: const Center(child: Text('?')),
        ),
      ),
    );
  }
}

Finder _flag(String code) => find.byWidgetPredicate(
  (widget) => widget is SvgPicture && widget.semanticsLabel == code,
);

Finder _globe() => find.byWidgetPredicate(
  (widget) => widget is CustomPaint && widget.painter is FlagGlobePainter,
);

double _turned(WidgetTester tester) =>
    (tester.widget<CustomPaint>(_globe()).painter! as FlagGlobePainter)
        .progress
        .value;

double _flagOpacity(WidgetTester tester, String code) => tester
    .widget<FadeTransition>(
      find
          .ancestor(of: _flag(code), matching: find.byType(FadeTransition))
          .first,
    )
    .opacity
    .value;

Future<void> _load(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 20)),
  );
  await tester.pump();
}

Future<void> _awaitGlobe(WidgetTester tester) async {
  for (var i = 0; i < 100 && _globe().evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  expect(_globe(), findsOneWidget);
}

Future<GlobalKey<_GlobeHostState>> _pumpHost(
  WidgetTester tester, {
  AssetBundle? bundle,
  String? initial = 'GB',
  double size = 48,
}) async {
  final key = GlobalKey<_GlobeHostState>();
  final host = TestApp(
    child: _GlobeHost(key: key, initial: initial, size: size),
  );
  await tester.pumpWidget(
    bundle == null ? host : DefaultAssetBundle(bundle: bundle, child: host),
  );
  await _load(tester);
  await tester.pumpAndSettle();
  return key;
}

void main() {
  const midway = Duration(milliseconds: 400);

  testWidgets('turns to a drawn flag of another country on a sphere', (
    tester,
  ) async {
    final flags = _HeldFlags()..release.complete();
    final key = await _pumpHost(tester, bundle: flags);
    expect(_flag('GB'), findsOneWidget);
    expect(_flagOpacity(tester, 'GB'), 1);

    final next = flags.release = Completer<void>();
    key.currentState!.moveTo('KR');
    await tester.pump();
    expect(_globe(), findsNothing);
    expect(_flagOpacity(tester, 'GB'), 1);
    expect(_flagOpacity(tester, 'KR'), lessThan(0.01));

    next.complete();
    await _awaitGlobe(tester);
    expect(_flagOpacity(tester, 'GB'), 0);
    expect(_flagOpacity(tester, 'KR'), 0);

    await tester.pump();
    await tester.pump(midway);
    expect(_turned(tester), inExclusiveRange(0, 1));

    await tester.pumpAndSettle();
    expect(_globe(), findsNothing);
    expect(_flag('KR'), findsOneWidget);
    expect(_flagOpacity(tester, 'KR'), 1);
  });

  testWidgets('draws its sphere still for a frame before it turns', (
    tester,
  ) async {
    final key = await _pumpHost(tester);

    key.currentState!.moveTo('NL');
    await _awaitGlobe(tester);
    expect(_turned(tester), 0);
    await tester.pump(midway);
    expect(_turned(tester), 0);
    await tester.pump(midway);
    expect(_turned(tester), inExclusiveRange(0, 1));
    await tester.pumpAndSettle();
  });

  testWidgets('keeps its flag still for its country in another case', (
    tester,
  ) async {
    final key = await _pumpHost(tester);

    key.currentState!.moveTo('gb');
    await tester.pump();

    expect(_flag('GB'), findsOneWidget);
    expect(_globe(), findsNothing);
    expect(_flagOpacity(tester, 'GB'), 1);
  });

  testWidgets('finishes a turn before it starts the next', (tester) async {
    final key = await _pumpHost(tester);

    key.currentState!.moveTo('DE');
    await _awaitGlobe(tester);
    await tester.pump();
    await tester.pump(midway);
    final reached = _turned(tester);
    expect(reached, inExclusiveRange(0, 1));

    key.currentState!.moveTo('FR');
    await tester.pump();
    expect(_turned(tester), reached);
    expect(_flag('FR'), findsNothing);

    await tester.pump(GlobeMotion.duration);
    await _awaitGlobe(tester);
    expect(_turned(tester), 0);
    expect(_flag('DE'), findsOneWidget);
    expect(_flag('FR'), findsOneWidget);

    await tester.pump();
    await tester.pumpAndSettle();
    expect(_globe(), findsNothing);
    expect(_flag('FR'), findsOneWidget);
    expect(_flagOpacity(tester, 'FR'), 1);
  });

  testWidgets('lands a turn once animations are turned off', (tester) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final key = await _pumpHost(tester);

    key.currentState!.moveTo('IT');
    await _awaitGlobe(tester);
    await tester.pump();
    await tester.pump(midway);

    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    await tester.pump();

    expect(_globe(), findsNothing);
    expect(_flag('IT'), findsOneWidget);
    expect(_flagOpacity(tester, 'IT'), 1);
  });

  testWidgets('cuts to another country without animations', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final flags = _SphereFlags();
    final key = await _pumpHost(tester, bundle: flags);

    key.currentState!.moveTo('SE');
    await _load(tester);
    await tester.pump();

    expect(flags.loads, 0);
    expect(_globe(), findsNothing);
    expect(_flag('SE'), findsOneWidget);
    expect(_flagOpacity(tester, 'SE'), 1);
  });

  testWidgets('cuts to another country when its sphere cannot load', (
    tester,
  ) async {
    final flags = _SphereFlags()..missing = 'pt';
    final key = await _pumpHost(tester, bundle: flags);

    key.currentState!.moveTo('PT');
    for (var i = 0; i < 10 && _flag('GB').evaluate().isNotEmpty; i++) {
      await _load(tester);
    }

    expect(flags.loads, 2);
    expect(_globe(), findsNothing);
    expect(_flag('PT'), findsOneWidget);
    expect(_flagOpacity(tester, 'PT'), 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a sphere that cannot load releases the flag it had', (
    tester,
  ) async {
    final created = <ui.Image>[];
    final onCreate = ui.Image.onCreate;
    ui.Image.onCreate = created.add;
    try {
      final globe = await tester.runAsync(
        () => FlagGlobe.load(
          bundle: _SphereFlags()..missing = 'pt',
          from: 'gb',
          to: 'pt',
          pixels: 8,
        ),
      );
      expect(globe, isNull);
    } finally {
      ui.Image.onCreate = onCreate;
    }
    expect(created, isNotEmpty);
    expect(created.where((image) => !image.debugDisposed), isEmpty);
  });

  testWidgets('a sphere holds just the two flags it uploaded', (tester) async {
    final created = <ui.Image>[];
    final onCreate = ui.Image.onCreate;
    ui.Image.onCreate = created.add;
    final FlagGlobe? globe;
    try {
      globe = await tester.runAsync<FlagGlobe?>(
        () => FlagGlobe.load(
          bundle: _SphereFlags(),
          from: 'gb',
          to: 'pt',
          pixels: 8,
        ),
      );
    } finally {
      ui.Image.onCreate = onCreate;
    }
    final held = created.where((image) => !image.debugDisposed).toList();
    expect(held.map((image) => (image.width, image.height)), [(8, 8), (8, 8)]);
    expect(created.length, greaterThan(held.length));

    globe!.dispose();
    expect(held.where((image) => !image.debugDisposed), isEmpty);
  });

  testWidgets('uploads globe textures at twice the badge pixel size', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final key = await _pumpHost(tester, size: 48);
    const badgePx = 48 * 2;
    const expectedSide = badgePx * 2;
    final created = <ui.Image>[];
    final onCreate = ui.Image.onCreate;
    ui.Image.onCreate = created.add;
    try {
      key.currentState!.moveTo('KR');
      await _awaitGlobe(tester);
    } finally {
      ui.Image.onCreate = onCreate;
    }

    final globeTextures = created
        .where(
          (image) =>
              !image.debugDisposed &&
              (image.width != badgePx || image.height != badgePx),
        )
        .toList();
    expect(globeTextures.map((image) => (image.width, image.height)), [
      (expectedSide, expectedSide),
      (expectedSide, expectedSide),
    ]);
    await tester.pumpAndSettle();
    expect(created.where((image) => !image.debugDisposed), isEmpty);
  });

  testWidgets('drops a turn still loading once the country returns', (
    tester,
  ) async {
    final flags = _SphereFlags();
    final key = await _pumpHost(tester, bundle: flags);

    final held = flags.release = Completer<void>();
    key.currentState!.moveTo('KR');
    await _load(tester);
    expect(flags.loads, 1);

    key.currentState!.moveTo('GB');
    await tester.pump();
    held.complete();
    for (var i = 0; i < 5; i++) {
      await _load(tester);
    }

    expect(_globe(), findsNothing);
    expect(_flag('GB'), findsOneWidget);
    expect(_flagOpacity(tester, 'GB'), 1);
  });

  testWidgets('shows its fallback for an invalid country code', (tester) async {
    await _pumpHost(tester, initial: 'T1');

    expect(find.text('?'), findsOneWidget);
    expect(find.byType(SvgPicture), findsNothing);
    expect(_globe(), findsNothing);
  });
}
