import 'package:flutter/widgets.dart';
import 'package:prism_ui/card.dart' show Card;
import 'package:prism_ui/list_row.dart' show ListRow;
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/ui/shape.dart';

export 'package:prism_ui/button.dart';
export 'package:prism_ui/card_surface.dart' show PressLook;
export 'package:prism_ui/press_surface.dart';

class MoreActionButton extends StatelessWidget {
  final VoidCallback? onPressed;
  final String label;
  final Widget? trailing;

  const MoreActionButton({
    super.key,
    this.onPressed,
    required this.label,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Card(
        radius: AppCorner.xl,
        onPressed: onPressed,
        child: ListRow(
          title: Text(label),
          trailing:
              trailing ?? const GlyphIcon(AppGlyphs.chevronForward, size: 18),
        ),
      ),
    );
  }
}
