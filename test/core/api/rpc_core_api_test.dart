import 'package:rainclash/core/api/core_client.dart';
import 'package:rainclash/core/api/rainclash_api.dart';
import 'package:rainclash/core/api/rpc_core_api.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_channel.dart';

void main() {
  late FakeFrameChannel channel;
  late RpcCoreApi api;

  setUp(() {
    channel = FakeFrameChannel();
    final client = CoreClient(channel);
    channel.sentListener = (message) {
      switch (message['method']) {
        case 'core.hello':
          channel.answerHello();
      }
    };
    channel.connect();
    api = RpcCoreApi(client);
    addTearDown(() async {
      await client.close();
      await channel.close();
    });
  });

  test('the RPC adapter implements the typed RainClash seam', () {
    expect(api, isA<RainClashCoreApi>());
  });

  test('traffic samples go out as taken, with no batch window', () async {
    final subscription = api.watchTraffic(intervalMs: 1000).listen((_) {});
    await pumpEventQueue();
    expect(channel.lastCall('traffic.watch')['params'], {
      'intervalMs': 1000,
      'onlyProxy': false,
      'credit': 0,
      'maxBatchMs': 0,
    });
    await subscription.cancel();
  });

  test('a traffic watch of changes says so to the Core', () async {
    final subscription = api
        .watchTraffic(intervalMs: 1000, changesOnly: true)
        .listen((_) {});
    await pumpEventQueue();
    expect(
      channel.lastCall('traffic.watch')['params'],
      containsPair('changesOnly', true),
    );
    await subscription.cancel();
  });
}
