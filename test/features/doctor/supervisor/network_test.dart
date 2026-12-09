import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/common/network_cost.dart';
import 'package:rainclash/features/doctor/supervisor/network.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:riverpod/riverpod.dart';

final class _Watch implements NetworkWatch {
  final reads = <Completer<NetworkCostSnapshot>>[];
  // ignore: close_sinks, closed by the test that owns the watch.
  final changes = StreamController<Object?>.broadcast();

  @override
  Future<NetworkCostSnapshot> read() {
    final read = Completer<NetworkCostSnapshot>();
    reads.add(read);
    return read.future;
  }

  @override
  Stream<Object?> get events => changes.stream;
}

void main() {
  test('the snapshot follows startup, events and visibility', () async {
    final watch = _Watch();
    final container = ProviderContainer(
      overrides: [networkWatchProvider.overrideWithValue(watch)],
    );
    addTearDown(container.dispose);
    addTearDown(watch.changes.close);
    final subscription = container.listen(networkSnapshotProvider, (_, _) {});
    addTearDown(subscription.close);

    expect(watch.reads, hasLength(1));
    expect(container.read(networkOnlineProvider), isNull);

    watch.reads.single.complete(
      const NetworkCostSnapshot(cost: NetworkCost.offline, identity: 'a'),
    );
    await pumpEventQueue();

    expect(container.read(networkOnlineProvider), isFalse);

    watch.changes.add(null);
    await pumpEventQueue();

    expect(watch.reads, hasLength(2));
    watch.reads.last.complete(
      const NetworkCostSnapshot(cost: NetworkCost.unmetered, identity: 'b'),
    );
    await pumpEventQueue();

    expect(container.read(networkOnlineProvider), isTrue);

    container.read(appVisibleProvider.notifier)
      ..value = false
      ..value = true;
    await pumpEventQueue();

    expect(watch.reads, hasLength(3));
    watch.reads.last.completeError(StateError('network read failed'));
    await pumpEventQueue();

    expect(container.read(networkOnlineProvider), isTrue);
  });
}
