import 'package:material_ui/material_ui.dart';
import 'package:rainclash/database/usage.dart';
import 'package:rainclash/l10n/l10n.dart';
import 'package:rainclash/providers/usage.dart';
import 'package:rainclash/views/dashboard/style.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

int usageLargest(List<UsageRank> rows) => rows.fold(
  1,
  (value, row) => value > row.up + row.down ? value : row.up + row.down,
);

String usageItemName(
  BuildContext context,
  WidgetRef ref,
  UsageDimension dimension,
  String name,
) {
  return usageShownName(
    AppLocalizations.of(context),
    dimension,
    name,
    label: dimension == UsageDimension.app && name.isNotEmpty
        ? ref.watch(appLabelProvider(name)).value
        : null,
  );
}

class UsageRankRow extends ConsumerWidget {
  const UsageRankRow({
    super.key,
    required this.dimension,
    required this.rank,
    required this.largest,
    this.onTap,
  });

  final UsageDimension dimension;
  final UsageRank rank;
  final int largest;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final total = rank.up + rank.down;
    final name = usageItemName(context, ref, dimension, rank.name);
    final folded = rank.name.isEmpty && dimension != UsageDimension.app;
    return DecorationListItem(
      minVerticalPadding: 11,
      horizontalTitleGap: 12,
      leading: dimension == UsageDimension.app
          ? UsageAppMark(name: rank.name, shown: name)
          : null,
      onPressed: folded ? null : onTap,
      title: Row(
        spacing: 12,
        children: [
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: folded
                  ? TextStyle(color: context.colorScheme.onSurfaceVariant)
                  : null,
            ),
          ),
          Text(
            dashboardTraffic(total),
            style: context.listValueStyle.toTabular,
          ),
        ],
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 7),
        child: ClipRSuperellipse(
          borderRadius: AppRadius.full,
          child: SizedBox(
            height: 4,
            child: ColoredBox(
              color: SurfaceLevel.inset.colorOf(context.colorScheme),
              child: FractionallySizedBox(
                alignment: AlignmentDirectional.centerStart,
                widthFactor: (total / largest).clamp(0.02, 1),
                child: ColoredBox(color: context.colorScheme.primary),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class UsageAppMark extends StatelessWidget {
  const UsageAppMark({
    super.key,
    required this.name,
    required this.shown,
    this.size = 40,
  });

  final String name;
  final String shown;
  final double size;

  @override
  Widget build(BuildContext context) {
    final fallback = Center(
      child: InsetWell(
        size: (size * 0.72).roundToDouble(),
        label: shown.characters.firstOrNull?.toUpperCase() ?? '',
        style: AppTextStyle.body.of(context, emphasized: true),
      ),
    );
    if (name.isEmpty) {
      return SizedBox.square(dimension: size, child: fallback);
    }
    return SizedBox.square(
      dimension: size,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          fallback,
          PackageIcon(packageName: name, size: size),
        ],
      ),
    );
  }
}
