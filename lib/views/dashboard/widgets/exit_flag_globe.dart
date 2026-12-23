import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rainclash/ui/ui.dart';

const _tilt = 16 * math.pi / 180;
const _gloss = 0.7;
const _lift = 0.12;
const _bounce = 0.35;

const _minTexturePixels = 1;

class GlobeMotion {
  GlobeMotion._();

  // Where both springs have come to rest.
  static const duration = Duration(milliseconds: 1008);

  static const _delay = 0.08;
  static final _turn = _spring(9, 1 - 0.42 * _bounce, 0, 1, 0);
  static final _rise = _spring(16.25, 0.9, 0, 1, 0);
  static final double _fallAt = () {
    var t = _delay;
    while (turn(t) < 0.78) {
      t += 0.001;
    }
    return t;
  }();
  static final _fall = _spring(
    16.25,
    1 - 0.6 * _bounce,
    _rise.x(_fallAt),
    0,
    _rise.dx(_fallAt),
  );

  static SpringSimulation _spring(
    double frequency,
    double ratio,
    double start,
    double end,
    double velocity,
  ) => SpringSimulation(
    SpringDescription.withDampingRatio(
      mass: 1,
      stiffness: frequency * frequency,
      ratio: ratio,
    ),
    start,
    end,
    velocity,
  );

  static double turn(double seconds) =>
      seconds <= _delay ? 0 : _turn.x(seconds - _delay);

  static double swell(double seconds) =>
      seconds < _fallAt ? _rise.x(seconds) : _fall.x(seconds - _fallAt);
}

class FlagGlobe {
  FlagGlobe._(this._shader, this._from, this._to);

  final ui.FragmentShader _shader;
  final ui.Image _from;
  final ui.Image _to;

  /// Null when the shader or either flag cannot be had.
  static Future<FlagGlobe?> load({
    required AssetBundle bundle,
    required String from,
    required String to,
    required int pixels,
  }) async {
    final images = <ui.Image>[];
    ui.FragmentShader? shader;
    try {
      final program = await ui.FragmentProgram.fromAsset(
        'shaders/flag_globe.frag',
      );
      for (final code in [from, to]) {
        images.add(await _texture(bundle, code.toLowerCase(), pixels));
      }
      shader = program.fragmentShader();
      return FlagGlobe._(shader, images[0], images[1]);
    } catch (_) {
      shader?.dispose();
      for (final image in images) {
        image.dispose();
      }
      return null;
    }
  }

  static Future<ui.Image> _texture(
    AssetBundle bundle,
    String code,
    int pixels,
  ) async {
    final side = math.max(pixels, _minTexturePixels);
    final svg = await bundle.loadString(
      'assets/images/flags/$code.svg',
      cache: false,
    );
    final info = await vg.loadPicture(SvgStringLoader(svg), null);
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder)
      ..scale(side / info.size.width, side / info.size.height)
      ..drawPicture(info.picture);
    final picture = recorder.endRecording();
    final ui.Image rendered;
    try {
      rendered = await picture.toImage(side, side);
    } finally {
      picture.dispose();
      info.picture.dispose();
    }
    // Uploaded from pixels: Impeller's OpenGL ES backend hands a shader a
    // rendered image upside down.
    final ByteData? bytes;
    try {
      bytes = await rendered.toByteData(format: ui.ImageByteFormat.rawRgba);
    } finally {
      rendered.dispose();
    }
    if (bytes == null) {
      throw StateError('Flag $code could not be read back');
    }
    return _upload(bytes.buffer.asUint8List(), side);
  }

  static Future<ui.Image> _upload(Uint8List rgba, int side) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
    try {
      final descriptor = ui.ImageDescriptor.raw(
        buffer,
        width: side,
        height: side,
        pixelFormat: ui.PixelFormat.rgba8888,
      );
      try {
        final codec = await descriptor.instantiateCodec();
        try {
          return (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  void dispose() {
    _shader.dispose();
    _from.dispose();
    _to.dispose();
  }
}

class FlagGlobePainter extends CustomPainter {
  FlagGlobePainter({
    required this.globe,
    required this.progress,
    required this.shadows,
    required this.devicePixelRatio,
  }) : super(repaint: progress);

  final FlagGlobe globe;
  final Animation<double> progress;
  final List<BoxShadow> shadows;
  final double devicePixelRatio;

  @override
  void paint(Canvas canvas, Size size) {
    final seconds = progress.value * GlobeMotion.duration.inMilliseconds / 1000;
    final turned = GlobeMotion.turn(seconds);
    final swell = GlobeMotion.swell(seconds);
    final lit = swell.clamp(0.0, 1.0);
    final scale = 1 + _lift * swell;
    final side = size.shortestSide;
    final center = size.center(Offset.zero);

    for (final (index, shadow) in shadows.indexed) {
      final raised = index == shadows.length - 1 ? lit : 0.0;
      final lifted = BoxShadow(
        color: shadow.color.withValues(
          alpha: shadow.color.a * (1 + raised / 4),
        ),
        blurRadius: shadow.blurRadius + raised * 4 / 0.57735,
      );
      canvas.drawCircle(
        center + (shadow.offset + Offset(0, 5 * raised)) * scale,
        side / 2 * scale,
        lifted.toPaint(),
      );
    }

    final past = turned >= 1;
    final shader = globe._shader
      ..setFloat(0, side)
      ..setFloat(1, side * devicePixelRatio)
      ..setFloat(2, (past ? turned - 1 : turned) * math.pi)
      ..setFloat(3, _tilt)
      ..setFloat(4, lit)
      ..setFloat(5, _gloss)
      ..setFloat(6, scale)
      ..setImageSampler(
        0,
        past ? globe._to : globe._from,
        filterQuality: FilterQuality.medium,
      )
      ..setImageSampler(1, globe._to, filterQuality: FilterQuality.medium);
    canvas.drawRect(
      (Offset.zero & size).inflate(side / 4),
      Paint()..shader = shader,
    );
  }

  @override
  bool shouldRepaint(FlagGlobePainter oldDelegate) =>
      globe != oldDelegate.globe ||
      shadows != oldDelegate.shadows ||
      devicePixelRatio != oldDelegate.devicePixelRatio;
}

final _countryCode = RegExp(r'^[a-z]{2}$');

String? _normalizeCode(String? code) {
  final normalized = code?.trim().toLowerCase();
  if (normalized == null || !_countryCode.hasMatch(normalized)) {
    return null;
  }
  return normalized;
}

/// Halfway between the flag's colors and their luminance.
const _halfGrey = <double>[
  0.6063,
  0.3576,
  0.0361,
  0,
  0,
  0.1063,
  0.8576,
  0.0361,
  0,
  0,
  0.1063,
  0.3576,
  0.5361,
  0,
  0,
  0,
  0,
  0,
  1,
  0,
];

List<BoxShadow> _markShadows(BuildContext context) {
  final shadow = context.colorScheme.shadow;
  final dark = context.colorScheme.brightness == Brightness.dark;
  return [
    BoxShadow(
      color: shadow.withValues(alpha: dark ? 0.21 : 0.08),
      offset: const Offset(0, 1),
      blurRadius: 1,
    ),
    BoxShadow(
      color: shadow.withValues(alpha: dark ? 0.36 : 0.14),
      offset: const Offset(0, 4),
      blurRadius: 8,
    ),
  ];
}

/// A circular country flag that turns on a sphere when its [code] changes.
class CountryFlagGlobe extends StatefulWidget {
  const CountryFlagGlobe({
    super.key,
    required this.code,
    required this.size,
    required this.fallback,
    this.dimmed = false,
    this.placeholder,
  });

  final String? code;
  final double size;

  /// Shown when [code] is absent, malformed, or has no flag asset.
  final Widget fallback;

  /// Reads as where traffic would go, not where it goes.
  final bool dimmed;

  /// Shown while the flag itself loads; [fallback] when omitted.
  final Widget? placeholder;

  @override
  State<CountryFlagGlobe> createState() => _CountryFlagGlobeState();
}

class _CountryFlagGlobeState extends State<CountryFlagGlobe>
    with SingleTickerProviderStateMixin {
  // Above zero, or the incoming flag is not painted and so not rasterized.
  static const _primed = AlwaysStoppedAnimation(1 / 255);

  late final AnimationController _swap =
      AnimationController(vsync: this, duration: GlobeMotion.duration)
        ..addStatusListener((status) {
          if (status.isCompleted) {
            setState(_land);
          }
        });
  String? _shown;
  _Change? _change;
  var _drawn = false;

  @override
  void initState() {
    super.initState();
    _shown = _normalizeCode(widget.code);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (context.disableAnimations && _change is _Turning) {
      _land();
    }
  }

  @override
  void didUpdateWidget(CountryFlagGlobe oldWidget) {
    super.didUpdateWidget(oldWidget);
    final code = _normalizeCode(widget.code);
    if (code == null) {
      if (_shown != null || _change != null) {
        _swap.reset();
        _dropChange();
        _shown = null;
        _drawn = false;
      }
    } else if (_change is! _Turning) {
      _take(code);
    }
  }

  void _take(String code) {
    if (code == _shown) {
      _change = null;
    } else if (_shown == null || !_drawn) {
      _shown = code;
      _change = null;
      _drawn = false;
    } else if (code != _change?.to) {
      _change = _Drawing(code);
    }
  }

  void _dropChange() {
    if (_change case _Turning(:final globe)) {
      globe.dispose();
    }
    _change = null;
  }

  void _land() {
    _shown = _change?.to;
    _dropChange();
    _swap.reset();
    final code = _normalizeCode(widget.code);
    if (code == null) {
      _shown = null;
      _drawn = false;
      return;
    }
    _take(code);
  }

  @override
  void dispose() {
    _dropChange();
    _swap.dispose();
    super.dispose();
  }

  void _onReady(String code) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      if (code == _shown) {
        _drawn = true;
      } else if (_change case _Drawing(:final to) when to == code) {
        if (context.disableAnimations) {
          setState(_land);
        } else {
          unawaited(_turnTo(code));
        }
      }
    });
  }

  Future<void> _turnTo(String code) async {
    final preparing = _Preparing(
      code,
      FlagGlobe.load(
        bundle: DefaultAssetBundle.of(context),
        from: _shown!,
        to: code,
        pixels: (widget.size * MediaQuery.devicePixelRatioOf(context) * 2)
            .ceil(),
      ),
    );
    _change = preparing;
    final globe = await preparing.globe;
    if (!mounted || !identical(_change, preparing)) {
      globe?.dispose();
      return;
    }
    if (globe == null || context.disableAnimations) {
      globe?.dispose();
      setState(_land);
      return;
    }
    final turning = _Turning(code, globe);
    setState(() => _change = turning);
    // One still frame first: it compiles the pipeline and uploads the flags.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_change, turning)) {
        _swap.forward(from: 0);
      }
    });
  }

  Widget _buildFlag(String code, Widget fallback, List<BoxShadow> shadows) {
    final incoming = code == _change?.to;
    final opacity = _change is _Turning
        ? kAlwaysDismissedAnimation
        : incoming
        ? _primed
        : kAlwaysCompleteAnimation;
    return ExcludeSemantics(
      key: ValueKey(code),
      excluding: incoming,
      child: FadeTransition(
        opacity: opacity,
        alwaysIncludeSemantics: !incoming,
        child: _CircleFlag(
          code: code,
          size: widget.size,
          dimmed: widget.dimmed,
          fallback: fallback,
          placeholder: incoming
              ? SizedBox.square(dimension: widget.size)
              : widget.placeholder ?? fallback,
          shadows: shadows,
          onReady: () => _onReady(code),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final shadows = _markShadows(context);
    final fallback = widget.fallback;
    final shown = _shown;
    if (shown == null) {
      return _MarkShadow(shadows: shadows, child: fallback);
    }
    final size = widget.size;
    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          if (_change?.to case final to?) _buildFlag(to, fallback, shadows),
          _buildFlag(shown, fallback, shadows),
          if (_change case _Turning(:final globe))
            Positioned.fill(
              key: const ValueKey(FlagGlobe),
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: FlagGlobePainter(
                    globe: globe,
                    progress: _swap,
                    shadows: shadows,
                    devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

sealed class _Change {
  const _Change(this.to);

  final String to;
}

class _Drawing extends _Change {
  const _Drawing(super.to);
}

class _Preparing extends _Change {
  const _Preparing(super.to, this.globe);

  final Future<FlagGlobe?> globe;
}

class _Turning extends _Change {
  const _Turning(super.to, this.globe);

  final FlagGlobe globe;
}

class _CircleFlag extends StatelessWidget {
  const _CircleFlag({
    required this.code,
    required this.size,
    required this.dimmed,
    required this.fallback,
    required this.placeholder,
    required this.shadows,
    required this.onReady,
  });

  final String code;
  final double size;
  final bool dimmed;
  final Widget fallback;
  final Widget placeholder;
  final List<BoxShadow> shadows;
  final VoidCallback onReady;

  Widget _dim(Widget child) => dimmed
      ? ColorFiltered(
          colorFilter: const ColorFilter.matrix(_halfGrey),
          child: child,
        )
      : child;

  Widget _circle(Widget child) =>
      ClipPath(clipper: const _CircleClipper(), child: child);

  @override
  Widget build(BuildContext context) {
    return SvgPicture.asset(
      'assets/images/flags/$code.svg',
      width: size,
      height: size,
      fit: BoxFit.cover,
      semanticsLabel: code.toUpperCase(),
      placeholderBuilder: (_) => _dim(placeholder),
      imageBuilder: (_, flag) {
        onReady();
        return _MarkShadow(shadows: shadows, child: _dim(_circle(flag)));
      },
      errorBuilder: (_, _, _) {
        onReady();
        return _MarkShadow(shadows: shadows, child: _dim(_circle(fallback)));
      },
    );
  }
}

class _MarkShadow extends StatelessWidget {
  const _MarkShadow({required this.shadows, required this.child});

  final List<BoxShadow> shadows;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: ShapeDecoration(shape: AppShape.circle, shadows: shadows),
      child: child,
    );
  }
}

class _CircleClipper extends CustomClipper<Path> {
  const _CircleClipper();

  @override
  Path getClip(Size size) => AppShape.circle.getOuterPath(Offset.zero & size);

  @override
  bool shouldReclip(_CircleClipper oldClipper) => false;
}
