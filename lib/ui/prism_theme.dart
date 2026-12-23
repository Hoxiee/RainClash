import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' as material;
import 'package:prism_ui/color.dart' as prism_color;
import 'package:prism_ui/measure.dart' as prism;
import 'package:prism_ui/page_background.dart';
import 'package:prism_ui/surface.dart' as prism;
import 'package:prism_ui/theme_data.dart' as prism;
import 'package:rainclash/ui/color.dart';
import 'package:rainclash/ui/surface.dart' show ElevatedColorScheme;
import 'package:rainclash/ui/tooltip.dart' show appTooltipTheme;

/// The app's resolved font, which Material keeps private inside its text styles.
class PrismFont extends material.ThemeExtension<PrismFont> {
  const PrismFont({this.family, this.fallback = const []});

  final String? family;
  final List<String> fallback;

  @override
  PrismFont copyWith({String? family, List<String>? fallback}) => PrismFont(
    family: family ?? this.family,
    fallback: fallback ?? this.fallback,
  );

  @override
  PrismFont lerp(PrismFont? other, double t) => other ?? this;
}

prism.ColorScheme _prismScheme(
  material.ColorScheme scheme,
) => prism.ColorScheme(
  brightness: scheme.brightness,
  primary: scheme.primary,
  onPrimary: scheme.onPrimary,
  primaryContainer: scheme.primaryContainer,
  onPrimaryContainer: scheme.onPrimaryContainer,
  primaryFixed: scheme.primaryFixed,
  secondary: scheme.secondary,
  secondaryContainer: scheme.secondaryContainer,
  onSecondaryContainer: scheme.onSecondaryContainer,
  tertiary: scheme.tertiary,
  tertiaryContainer: scheme.tertiaryContainer,
  onTertiaryContainer: scheme.onTertiaryContainer,
  error: scheme.error,
  onError: scheme.onError,
  errorContainer: scheme.errorContainer,
  onErrorContainer: scheme.onErrorContainer,
  surface: scheme.surface,
  onSurface: scheme.onSurface,
  surfaceBright: scheme.surfaceBright,
  surfaceContainerLowest: scheme.surfaceContainerLowest,
  surfaceContainerLow: scheme.surfaceContainerLow,
  surfaceContainer: scheme.surfaceContainer,
  surfaceContainerHigh: scheme.surfaceContainerHigh,
  surfaceContainerHighest: scheme.surfaceContainerHighest,
  onSurfaceVariant: scheme.onSurfaceVariant,
  outline: scheme.outline,
  outlineVariant: scheme.outlineVariant,
  shadow: scheme.shadow,
  scrim: scheme.scrim,
  inverseSurface: scheme.inverseSurface,
  onInverseSurface: scheme.onInverseSurface,
  inversePrimary: scheme.inversePrimary,
  glyphFills: prism_color.GlyphFills(
    (tone) => switch (tone) {
      prism_color.GlyphTone.connection => (scheme.primary, scheme.onPrimary),
      prism_color.GlyphTone.data => (scheme.tertiary, scheme.onTertiary),
      prism_color.GlyphTone.settings => (scheme.secondary, scheme.onSecondary),
      prism_color.GlyphTone.system => (
        scheme.secondaryContainer,
        scheme.onSecondaryContainer,
      ),
    },
  ),
  statusFills: prism_color.StatusFills(
    success: scheme.success,
    onSuccess: scheme.onSuccess,
    warning: scheme.warning,
    onWarning: scheme.onWarning,
    error: scheme.error,
    onError: scheme.onError,
  ),
);

prism.TooltipThemeData _prismTooltipTheme(material.ThemeData theme) {
  final tooltip = appTooltipTheme(theme);
  return prism.TooltipThemeData(
    constraints: tooltip.constraints,
    padding: tooltip.padding,
    margin: tooltip.margin,
    textStyle: tooltip.textStyle,
    decoration: tooltip.decoration,
  );
}

prism.ThemeData buildPrismTheme(material.ThemeData theme) {
  final scheme = theme.colorScheme;
  final font = theme.extension<PrismFont>();
  return prism.ThemeData(
    brightness: theme.brightness,
    platform: theme.platform,
    colorScheme: _prismScheme(scheme),
    elevatedColorScheme: switch (theme.extension<ElevatedColorScheme>()) {
      final elevated? => _prismScheme(elevated.colorScheme),
      _ => null,
    },
    fontFamily: font?.family,
    fontFamilyFallback: font?.fallback,
    visualDensity: prism.VisualDensity(
      horizontal: theme.visualDensity.horizontal,
      vertical: theme.visualDensity.vertical,
    ),
    tapTargetSize: prism.TapTargetSize.shrinkWrap,
    scaffoldBackgroundColor: theme.scaffoldBackgroundColor,
    tooltipTheme: _prismTooltipTheme(theme),
  );
}

class PrismThemeBridge extends StatelessWidget {
  const PrismThemeBridge({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final themed = prism.Theme(
      data: buildPrismTheme(material.Theme.of(context)),
      child: prism.CardFillScope(
        transform: PageBackgroundScope.applyCardOpacity,
        child: child,
      ),
    );
    // A nested bridge reuses the outer measure.
    if (prism.MeasureScope.maybeOf(context) != null) return themed;
    return prism.MeasureScope(
      measure: prism.Measure.of(
        context,
        MediaQuery.textScalerOf(context).scale(1),
      ),
      child: themed,
    );
  }
}
