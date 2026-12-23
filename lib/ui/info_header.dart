import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:prism_ui/card.dart' show Info;
import 'package:prism_ui/icons/icons.dart' show Glyph, GlyphIcon;
import 'package:prism_ui/measure.dart' show MeasureScope;
import 'package:prism_ui/metrics.dart'
    show AdaptiveSizeExt, baseInfoEdgeInsetsOf;
import 'package:prism_ui/scaffold.dart' show appBarActionSpace;
import 'package:prism_ui/text.dart' show TooltipText;
import 'package:rainclash/ui/context.dart';

/// A section's title over its card, with trailing widgets of the app's own.
class InfoHeader extends StatelessWidget {
  final Info info;
  final List<Widget> actions;
  final EdgeInsets? padding;
  final double? space;

  const InfoHeader({
    super.key,
    required this.info,
    this.padding,
    this.space,
    List<Widget>? actions,
  }) : actions = actions ?? const [];

  @override
  Widget build(BuildContext context) {
    final actionInset = 8.mAp(context);
    EdgeInsetsGeometry nextPadding = padding ?? baseInfoEdgeInsetsOf(context);
    if (actions.isNotEmpty) {
      nextPadding = nextPadding.subtract(
        EdgeInsets.symmetric(vertical: actionInset),
      );
    }
    final lineHeight = MeasureScope.of(context).cardHeaderHeight;
    final rowHeight = info.glyph == null
        ? lineHeight
        : math.max(lineHeight, IconTheme.of(context).size ?? Glyph.size);
    return Padding(
      padding: nextPadding,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            flex: 1,
            child: Row(
              mainAxisSize: MainAxisSize.max,
              children: [
                if (info.glyph case final glyph?) ...[
                  GlyphIcon(
                    glyph,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 12),
                ],
                Flexible(
                  flex: 1,
                  child: TooltipText(
                    text: Text(
                      info.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.cardHeaderStyle,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (actions.isNotEmpty)
            SizedBox(
              height: rowHeight + actionInset * 2,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: space ?? appBarActionSpace,
                children: [...actions],
              ),
            ),
        ],
      ),
    );
  }
}
