import 'dart:async';
import 'dart:isolate';

import 'package:rainclash/core/api/channels/android_frames.dart';
import 'package:rainclash/core/api/channels/ffi_channel.dart';
import 'package:rainclash/core/api/channels/socket_channel.dart';
import 'package:rainclash/core/api/frame_channel.dart';
import 'package:rainclash/core/desktop/transport.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeTransport implements DesktopCoreTransport {
  final _events = StreamController<DesktopTransportEvent>.broadcast();
  final _frames = StreamController<Uint8List>.broadcast();
  final sent = <List<int>>[];
  TransportConnected? _connection;

  @override
  String get address => 'test';

  @override
  DesktopTransportState get state => DesktopTransportState.connected;

  @override
  Stream<DesktopTransportEvent> get events => _events.stream;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  void connect(int generation) {
    _connection = TransportConnected(pid: 1, generation: generation);
    _events.add(_connection!);
  }

  void disconnect(int generation) {
    _connection = null;
    _events.add(TransportDisconnected(generation));
  }

  void receive(List<int> frame) => _frames.add(Uint8List.fromList(frame));

  @override
  Future<void> open() async {}

  @override
  Future<TransportConnected> waitUntilConnected(Duration timeout) async {
    final connection = _connection;
    if (connection == null) {
      throw TimeoutException('not connected', timeout);
    }
    return connection;
  }

  @override
  void send(List<int> frame) => sent.add(frame);

  @override
  Future<void> close() async {
    await _events.close();
    await _frames.close();
  }
}

class _FakeConcordLibrary implements ConcordLibrary {
  int _next = 0;

  @override
  bool initialize() => true;

  @override
  int open(SendPort port) => ++_next;

  @override
  bool send(int session, Uint8List frame) => true;

  @override
  void close(int session) {}
}

void main() {
  test('a socket channel turns transport generations into sessions', () async {
    final transport = _FakeTransport();
    final channel = SocketFrameChannel(transport);
    final events = <ChannelEvent>[];
    final subscription = channel.events.listen(events.add);
    final frames = <Uint8List>[];
    final frameSubscription = channel.frames.listen(frames.add);

    transport.connect(7);
    await pumpEventQueue();
    expect(channel.generation, 7);
    expect((await channel.waitUntilConnected(const Duration(seconds: 1))), 7);

    transport.receive([1, 2, 3]);
    channel.send([4, 5]);
    await pumpEventQueue();

    expect(frames.single, [1, 2, 3]);
    expect(transport.sent.single, [4, 5]);
    expect(events.single, isA<ChannelConnected>());

    transport.disconnect(7);
    await pumpEventQueue();
    expect(channel.generation, isNull);
    expect(events.last, isA<ChannelDisconnected>());

    await subscription.cancel();
    await frameSubscription.cancel();
    await channel.close();
    await transport.close();
  });

  test('Android frames open one FFI session', () {
    final library = _FakeConcordLibrary();
    final sessions = <int>[];
    final channel = createAndroidFrames(
      library: () => library,
      onSession: sessions.add,
    );
    expect(channel, isA<FfiFrameChannel>());
    expect(channel.generation, isNotNull);
    expect(sessions, [1]);
    channel.disconnect();
  });
}
