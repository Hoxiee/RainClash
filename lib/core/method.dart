import 'dart:async';

import 'package:rainclash/enum/enum.dart';

enum CoreMethod {
  message,
  initClash,
  getIsInit,
  getCoreInfo,
  forceGc,
  shutdown,
  validateConfig,
  getProviderGlobalNodes,
  decryptConfig,
  validateProxies,
  validateFilters,
  convertProxies,
  encodeShareLinks,
  decodeShareLinks,
  updateConfig,
  getConfig,
  getProfileBase,
  getProfileOutbounds,
  getProxyDefinition,
  getChainReport,
  inspectChain,
  buildProfile,
  dumpRuleSet,
  compileRuleSet,
  getProxies,
  changeProxy,
  getTraffic,
  getTotalTraffic,
  resetTraffic,
  takeUsage,
  ackUsage,
  stopUsage,
  asyncTestDelay,
  probe,
  outboundIp,
  startSpeedTest,
  getSpeedTest,
  cancelSpeedTest,
  speedTestServers,
  serviceCheck,
  doctorClockSkew,
  doctorReach,
  doctorDialDirect,
  getConnections,
  getConnectionCount,
  closeConnections,
  resetConnections,
  clearDnsCache,
  closeConnection,
  getExternalProviders,
  getExternalProvider,
  updateGeoData,
  updateExternalProvider,
  sideLoadExternalProvider,
  startLog,
  stopLog,
  startListener,
  stopListener,
  setOnDemandPaused,
  setTelegramProxy,
  getTelegramProxy,
  telegramProxySelfTest,
  telegramProxyResetConnections,
  getMemoryStats,
  getExtensions,
  describeExtensions,
  refreshExtensionCatalog,
  installExtension,
  installLocalExtension,
  removeExtension,
  retryExtension,
  crash,
  setupConfig,
  clearEffect,
  updateDns,
  watchRoute,
  checkRoutes,
  fetchSubscription,
  cancelSubscriptionFetch,
  rcxSetPolicy,
  rcxStatus,
  rcxExplain,
  rcxJournal,
  rcxAction,
  rcxHints,
  rcxProfiles,
  rcxStudio,
  setSiteLocks,
  siteLockStatus,
  siteLockPolicy,
  siteLockExits,
  workPolicyStatus,
  workPolicyPrepare,
  workPolicySubmit,
}

class CoreMethodCall {
  final String? id;
  final CoreMethod method;
  final Object? arguments;

  const CoreMethodCall({this.id, required this.method, this.arguments});

  factory CoreMethodCall.fromJson(Map<String, Object?> json) {
    return CoreMethodCall(
      id: json['id'] as String?,
      method: CoreMethod.values.byName(json['method'] as String),
      arguments: json['arguments'],
    );
  }

  Map<String, Object?> toJson() {
    return {
      if (id != null) 'id': id,
      'method': method.name,
      'arguments': arguments,
    };
  }
}

class CoreMethodError {
  final String code;
  final String message;
  final Object? details;

  const CoreMethodError({
    required this.code,
    required this.message,
    this.details,
  });

  factory CoreMethodError.fromJson(Map<String, Object?> json) {
    return CoreMethodError(
      code: json['code'] as String,
      message: json['message'] as String,
      details: json['details'],
    );
  }

  Map<String, Object?> toJson() {
    return {'code': code, 'message': message, 'details': details};
  }
}

class CoreMethodResponse {
  final String? id;
  final Object? result;
  final CoreMethodError? error;

  /// Where the Core wrote the whole response instead; see `spill.dart`.
  final String? file;

  const CoreMethodResponse({this.id, this.result, this.error, this.file});

  factory CoreMethodResponse.fromJson(Map<String, Object?> json) {
    final error = json['error'];
    return CoreMethodResponse(
      id: json['id'] as String?,
      result: json['result'],
      error: error is Map
          ? CoreMethodError.fromJson(Map<String, Object?>.from(error))
          : null,
      file: json['file'] as String?,
    );
  }

  Map<String, Object?> toJson() {
    return {
      if (id != null) 'id': id,
      'result': result,
      if (error != null) 'error': error!.toJson(),
      if (file != null) 'file': file,
    };
  }

  T? unwrap<T>() {
    final error = this.error;
    if (error != null) {
      throw CoreMethodException(
        code: error.code,
        message: error.message,
        details: error.details,
      );
    }
    return result as T?;
  }
}

class CoreMethodException implements Exception {
  final String code;
  final String message;
  final Object? details;

  const CoreMethodException({
    required this.code,
    required this.message,
    this.details,
  });

  factory CoreMethodException.fromError(Map<String, Object?> error) {
    final data = error['data'];
    final fields = data is Map ? Map<String, Object?>.from(data) : null;
    final kind = fields?['kind'] as String? ?? 'internal';
    final reason = fields?['reason'];
    return CoreMethodException(
      code: reason is String && reason.isNotEmpty ? reason : kind,
      message: error['message'] as String? ?? '',
      details: fields,
    );
  }

  bool get isCoreUnavailable => const {
    'transport_disconnected',
    'transport_error',
    'core_unavailable',
  }.contains(code);

  String get kind => switch (details) {
    {'kind': final String kind} => kind,
    _ => code,
  };

  @override
  String toString() => 'CoreMethodException($code, $message, $details)';
}

/// A Core that never answered, as opposed to one that answered with an error.
bool isUnansweredCoreError(Object? error) => switch (error) {
  TimeoutException() => true,
  CoreMethodException(:final isCoreUnavailable) => isCoreUnavailable,
  _ => false,
};

LogLevel coreFailureLogLevel(Object? error) {
  if (error is TimeoutException) {
    return LogLevel.debug;
  }
  if (error is! CoreMethodException) {
    return LogLevel.warning;
  }
  return error.isCoreUnavailable || error.code == 'cancelled'
      ? LogLevel.debug
      : LogLevel.warning;
}
