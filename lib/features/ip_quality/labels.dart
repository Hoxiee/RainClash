import 'package:rainclash/common/common.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/ui/ui.dart';
import 'package:material_ui/material_ui.dart';

extension IpTypeLabel on IpType {
  String label(BuildContext context) {
    final localizations = context.appLocalizations;
    return switch (this) {
      IpType.residential => localizations.ipTypeResidential,
      IpType.mobile => localizations.ipTypeMobile,
      IpType.business => localizations.ipTypeBusiness,
      IpType.hosting => localizations.ipTypeHosting,
    };
  }
}

extension IpQualityLevelView on IpQualityLevel {
  String label(BuildContext context) {
    final localizations = context.appLocalizations;
    return switch (this) {
      IpQualityLevel.good => localizations.ipQualityGood,
      IpQualityLevel.normal => localizations.ipQualityNormal,
      IpQualityLevel.risky => localizations.ipQualityRisky,
    };
  }

  /// For the address itself, which stays plain while there is nothing to say.
  Color? color(BuildContext context) {
    return this == IpQualityLevel.normal ? null : statusColor(context);
  }

  Color statusColor(BuildContext context) {
    return switch (this) {
      IpQualityLevel.good => context.colorScheme.success,
      IpQualityLevel.normal => context.colorScheme.warning,
      IpQualityLevel.risky => context.colorScheme.error,
    };
  }

  Color fill(BuildContext context) {
    return switch (this) {
      IpQualityLevel.good => context.colorScheme.successFill,
      IpQualityLevel.normal => context.colorScheme.warningFill,
      IpQualityLevel.risky => context.colorScheme.errorFill,
    };
  }
}

extension IpFlagLabel on IpFlag {
  String label(BuildContext context) {
    final localizations = context.appLocalizations;
    return switch (this) {
      IpFlag.vpn => localizations.ipFlagVpn,
      IpFlag.proxy => localizations.ipFlagProxy,
      IpFlag.tor => localizations.ipFlagTor,
      IpFlag.abuser => localizations.ipFlagAbuser,
    };
  }
}

extension IpQualitySourceStatusLabel on IpQualitySourceStatus {
  String label(BuildContext context) {
    final localizations = context.appLocalizations;
    return switch (this) {
      IpQualitySourceStatus.noType => localizations.ipSourceNoType,
      IpQualitySourceStatus.timeout => localizations.timeout,
      IpQualitySourceStatus.rateLimited => localizations.ipSourceRateLimited,
      IpQualitySourceStatus.failed => localizations.serviceFailed,
      IpQualitySourceStatus.ipMismatch => localizations.ipSourceIpMismatch,
    };
  }
}
