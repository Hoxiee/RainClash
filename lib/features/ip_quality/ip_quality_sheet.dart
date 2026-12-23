import 'dart:async';

import 'package:prism_ui/list.dart' as prism_list;
import 'package:prism_ui/list_text.dart';
import 'package:prism_ui/metrics.dart' show infoSectionContentGap;
import 'package:rainclash/common/common.dart';
import 'package:rainclash/common/ip_quality.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/config.dart';
import 'package:rainclash/providers/ip_quality.dart';
import 'package:rainclash/ui/icons/icons.dart';
import 'package:rainclash/widgets/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'ip_quality_text.dart';
import 'ip_score.dart';
import 'ip_source_manage_view.dart';
import 'labels.dart';

Future<T?> _showNestedSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
}) {
  if (isSheetPage(context)) {
    return Navigator.of(context).push(PagedSheetRoute<T>(builder: builder));
  }
  return showSheet<T>(
    context: context,
    props: nestedPagedSheetProps,
    builder: (_) => NestedPagedSheet(builder: builder),
  );
}

Future<void> showIpQualitySheet(BuildContext context, {required String ip}) {
  return _showNestedSheet<void>(
    context,
    builder: (_) => _IpQualitySheet(ip: ip),
  );
}

void _openSourceSheet(BuildContext context) {
  unawaited(
    _showNestedSheet<void>(context, builder: (_) => const IpSourceManageView()),
  );
}

class _IpQualitySheet extends ConsumerWidget {
  const _IpQualitySheet({required this.ip});

  final String ip;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final localizations = context.appLocalizations;
    final isLoading = ref.watch(
      ipQualityProvider(ip).select((result) => result.isLoading),
    );
    return CommonScaffold(
      title: localizations.outboundIp,
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.sliders,
          tooltip: localizations.ipSources,
          onPressed: () => _openSourceSheet(context),
        ),
        IconButtonData(
          glyph: AppGlyphs.refresh,
          tooltip: localizations.ipQualityRetry,
          isLoading: isLoading,
          onPressed: () => ref.invalidate(ipQualityProvider(ip)),
        ),
      ],
      body: ListTextScope(
        scale: ListTextScale.compact,
        child: _IpQualityDetail(ip: ip),
      ),
    );
  }
}

class _HideIpItem extends ConsumerWidget {
  const _HideIpItem();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hideIp = ref.watch(
      appSettingProvider.select((state) => state.hideIp),
    );
    void update(bool value) => ref
        .read(appSettingProvider.notifier)
        .update((state) => state.copyWith(hideIp: value));
    return DecorationListItem(
      title: Text(context.appLocalizations.hideIp),
      onPressed: () => update(!hideIp),
      trailing: CommonSwitch(value: hideIp, onChanged: update),
    );
  }
}

class _IpQualityDetail extends ConsumerWidget {
  const _IpQualityDetail({required this.ip});

  final String ip;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final localizations = context.appLocalizations;
    final result = ref.watch(ipQualityProvider(ip));
    final quality = result.value;
    final error = result.error;
    final failed = quality == null && !result.isLoading;
    return ListView(
      shrinkWrap: true,
      padding: context.listInsets.page(
        top: context.contentTopPadding,
        bottom: 20 + context.bottomInset,
      ),
      children: [
        const SizedBox(height: infoSectionContentGap),
        IpScoreDial(quality: quality, failed: failed),
        if (!failed) IpScoreBreakdown(quality: quality),
        generateSection(
          title: localizations.network,
          items: [
            DetailRow(
              title: localizations.ipAddress,
              copyText: ip,
              value: IpQualityText(ip: ip),
            ),
            if (!failed) ..._networkRows(context, quality),
          ],
        ),
        if (failed && error is IpQualityLookupException)
          generateSection(
            title: localizations.ipQualitySources,
            items: [
              for (final failure in error.failures)
                DetailRow(
                  title: failure.source.label,
                  value: Text(failure.status.label(context)),
                ),
            ],
          ),
        generateSection(
          title: localizations.other,
          items: const [_HideIpItem()],
        ),
        prism_list.ListFooter(text: localizations.detectionTip, last: true),
      ],
    );
  }

  /// A lookup still running lays out every row it will fill, so the page
  /// keeps its height when the values arrive.
  List<Widget> _networkRows(BuildContext context, IpQuality? quality) {
    final localizations = context.appLocalizations;
    Widget valueOf(String? text, {required double width}) =>
        switch ((quality, text)) {
          (null, _) => SkeletonText(width: width),
          (_, final text?) => Text(text),
          _ => const Text('—'),
        };
    final organization = quality?.organization;
    final asn = switch (quality?.asn) {
      final asn? => 'AS$asn',
      null => null,
    };
    return [
      DetailRow(
        title: localizations.ipOrganization,
        copyText: organization,
        value: valueOf(organization, width: 120),
      ),
      DetailRow(
        title: localizations.ipAsn,
        copyText: asn,
        value: valueOf(asn, width: 56),
      ),
      DetailRow.stacked(
        title: localizations.ipQualitySources,
        value:
            quality?.reports.map((report) => report.source.label).join(' · ') ??
            '—',
      ),
    ];
  }
}
