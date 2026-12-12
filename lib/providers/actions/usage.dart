part of '../action.dart';

/// Drains the Core's recorded usage into the separate usage database.
@Riverpod(keepAlive: true)
class UsageAction extends _$UsageAction {
  Future<void> _queue = Future.value();

  @override
  void build() {
    void maybeStart() {
      if (ref.read(appSettingProvider).trafficStatistics &&
          ref.read(coreStatusProvider) == CoreStatus.connected) {
        unawaited(collect());
      }
    }

    ref.listen(coreStatusProvider, (_, next) {
      if (next == CoreStatus.connected) maybeStart();
    }, fireImmediately: true);
    ref.listen(appSettingProvider.select((state) => state.trafficStatistics), (
      _,
      enabled,
    ) {
      if (enabled) {
        maybeStart();
      } else {
        unawaited(stop());
      }
    });
  }

  Future<void> collect() => _enqueue(_collect);

  Future<void> stop() => _enqueue(() async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) return;
    await ref.read(coreHandlerProvider).api.stopUsage();
  });

  Future<void> _enqueue(Future<void> Function() step) {
    return _queue = _queue.then((_) async {
      if (!ref.mounted) return;
      try {
        await step();
      } catch (error) {
        commonPrint.log(
          'usage collection failed: ${compactError(error)}',
          logLevel: coreFailureLogLevel(error),
        );
      }
    });
  }

  Future<void> _collect() async {
    if (!ref.read(appSettingProvider).trafficStatistics) return;
    if (ref.read(coreStatusProvider) != CoreStatus.connected) return;
    final api = ref.read(coreHandlerProvider).api;
    final batch = await api.takeUsage();
    if (batch.id == 0) return;
    await usageDatabase.ingest(batch.id, [
      for (final entry in batch.entries)
        UsageSample(
          slot: DateTime.fromMillisecondsSinceEpoch(entry.slot, isUtc: true),
          app: entry.app,
          domain: entry.domain,
          host: entry.host,
          node: entry.node,
          direct: entry.direct,
          up: entry.up,
          down: entry.down,
        ),
    ]);
    await api.ackUsage(batch.id);
  }
}
