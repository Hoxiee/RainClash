import 'package:rainclash/common/common.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:prism_ui/segmented_control.dart';
import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart' show NumberFormat;

import 'connection_condition_form.dart';
import 'connection_conditions.dart';
import 'connection_filters.dart';

final _grouped = NumberFormat.decimalPattern('en');

/// A list's status and its add and context actions, over the conditions set.
class ConditionFilterRow<T extends Object, S extends Enum>
    extends StatelessWidget {
  final ConditionFilterController<T, S> controller;
  final bool statusTabs;
  final bool addsConditions;
  final IconButtonData? contextAction;

  const ConditionFilterRow({
    super.key,
    required this.controller,
    this.statusTabs = false,
    this.addsConditions = true,
    this.contextAction,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => Padding(
        padding: EdgeInsets.symmetric(horizontal: context.listInsets.margin),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              spacing: 8,
              children: [
                Flexible(
                  child: statusTabs
                      ? _StatusTabs<T, S>(controller: controller)
                      : _StatusMenuButton<T, S>(controller: controller),
                ),
                if (addsConditions || contextAction != null)
                  SizedBox(
                    height: TonalButtonSize.section.button,
                    child: TonalButtonGroup(
                      size: TonalButtonSize.section,
                      children: [
                        if (addsConditions)
                          AppBarActionButton(
                            data: IconButtonData(
                              glyph: AppGlyphs.add,
                              tooltip: context.appLocalizations.addCondition,
                              onPressed: () => showConditionDialog<T>(
                                context,
                                controller: controller,
                              ),
                            ),
                          ),
                        if (contextAction case final action?)
                          AppBarActionButton(data: action),
                      ],
                    ),
                  ),
              ],
            ),
            if (addsConditions && ConditionBlock.showsFor(controller))
              ConditionBlock<T>(controller: controller),
          ],
        ),
      ),
    );
  }
}

class _StatusTabs<T extends Object, S extends Enum> extends StatelessWidget {
  static const _tabWidth = 104.0;

  final ConditionFilterController<T, S> controller;

  const _StatusTabs({required this.controller});

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: controller.statuses.length * _tabWidth,
      ),
      child: ListenableBuilder(
        listenable: controller.counted,
        builder: (context, _) => SegmentedControl<S>(
          segments: [
            for (final status in controller.statuses)
              (
                status,
                '${controller.labelOf(status)} '
                    '${_grouped.format(controller.countOf(status))}',
              ),
          ],
          value: controller.status,
          onChanged: (status) => controller.status = status,
        ),
      ),
    );
  }
}

/// The status shown, with its count, opening a menu of the others.
class _StatusMenuButton<T extends Object, S extends Enum>
    extends StatelessWidget {
  final ConditionFilterController<T, S> controller;

  const _StatusMenuButton({required this.controller});

  String _countOf(S status) => _grouped.format(controller.countOf(status));

  @override
  Widget build(BuildContext context) {
    final secondary = context.colorScheme.onSurfaceVariant;
    final style = AppTextStyle.subheadline.of(context).toTabular;
    return CommonPopupBox(
      placement: PopupPlacement.overAnchorStart,
      targetBuilder: (open) => SizedBox(
        height: TonalButtonSize.section.button,
        child: CommonCard(
          shape: AppShape.full,
          padding: const EdgeInsetsDirectional.only(
            start: 14,
            end: 10,
          ).resolve(Directionality.of(context)),
          onPressed: open,
          child: ListenableBuilder(
            listenable: controller.counted,
            builder: (context, _) => Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6,
              children: [
                Flexible(
                  child: Text(
                    controller.labelOf(controller.status),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyle.subheadline
                        .of(context, emphasized: true)
                        .copyWith(color: context.colorScheme.onSurface),
                  ),
                ),
                Text(
                  _countOf(controller.status),
                  maxLines: 1,
                  style: style.copyWith(color: secondary),
                ),
                GlyphIcon(AppGlyphs.picker, size: 16, color: secondary),
              ],
            ),
          ),
        ),
      ),
      popupBuilder: (_) => ListenableBuilder(
        listenable: Listenable.merge([controller, controller.counted]),
        builder: (_, _) => CommonPopupMenu(
          items: [
            for (final status in controller.statuses)
              CommonPopupMenuItem(
                label: controller.labelOf(status),
                detail: _countOf(status),
                checked: status == controller.status,
                onPressed: () => controller.status = status,
              ),
          ],
        ),
      ),
    );
  }
}
