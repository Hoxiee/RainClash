import 'dart:async';

import 'package:rainclash/common/proxy.dart';
import 'package:rainclash/models/models.dart' show ProxyState;
import 'package:rainclash/state.dart';
import 'package:flutter/widgets.dart' show Locale, SizedBox;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proxy/proxy.dart';

import '../helpers/test_app.dart';

class _FakeProxy implements Proxy {
  final List<String> calls = [];
  Future<bool>? held;
  Error? failure;
  ProxyFailure? failureResult;

  Future<ProxyFailure?> _call(String name) async {
    calls.add(name);
    final error = failure;
    failure = null;
    if (error != null) {
      throw error;
    }
    final result = failureResult;
    failureResult = null;
    if (result != null) {
      return result;
    }
    final heldResult = held;
    held = null;
    if (heldResult != null && !await heldResult) {
      return const ProxyFailure('fake failure');
    }
    return null;
  }

  @override
  Future<bool> startProxy(
    int port, [
    List<String> bypassDomain = const [],
  ]) async {
    return await startProxyDetailed(port, bypassDomain) == null;
  }

  @override
  Future<ProxyFailure?> startProxyDetailed(
    int port, [
    List<String> bypassDomain = const [],
  ]) {
    return _call('start $port');
  }

  @override
  Future<bool> stopProxy() async => await stopProxyDetailed() == null;

  @override
  Future<ProxyFailure?> stopProxyDetailed() => _call('stop');
}

ProxyState _state({required bool isStart}) {
  return ProxyState(
    isStart: isStart,
    systemProxy: true,
    bassDomain: const [],
    port: 7890,
  );
}

class _FakeOwnProxyRecord implements OwnProxyRecord {
  _FakeOwnProxyRecord([this.port]);

  int? port;

  @override
  Future<int?> read() async => port;

  @override
  Future<void> write(int? value) async {
    port = value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('applies changes in the order they come', () async {
    final proxy = _FakeProxy();
    final queue = SystemProxyQueue(proxy);

    unawaited(queue.apply(_state(isStart: true)));
    await queue.apply(_state(isStart: false));

    expect(proxy.calls, ['start 7890', 'stop']);
  });

  test('close stops last and drops the starts queued before it', () async {
    final proxy = _FakeProxy();
    final queue = SystemProxyQueue(proxy);
    final inFlight = Completer<bool>();
    proxy.held = inFlight.future;

    unawaited(queue.apply(_state(isStart: true)));
    await pumpEventQueue();
    unawaited(queue.apply(_state(isStart: true)));
    final closed = queue.close();
    await pumpEventQueue();
    expect(proxy.calls, ['start 7890']);

    inFlight.complete(true);
    await closed;
    await queue.apply(_state(isStart: true));

    expect(proxy.calls, ['start 7890', 'stop']);
  });

  test('apply reports whether the proxy was started', () async {
    final proxy = _FakeProxy();
    final queue = SystemProxyQueue(proxy);

    proxy.held = Future.value(false);
    expect(await queue.apply(_state(isStart: true)), isFalse);
    expect(await queue.apply(_state(isStart: true)), isTrue);
  });

  test('a failing call does not stall the queue', () async {
    final proxy = _FakeProxy();
    final queue = SystemProxyQueue(proxy);
    proxy.failure = StateError('channel gone');

    await queue.apply(_state(isStart: true));
    await queue.apply(_state(isStart: false));

    expect(proxy.calls, ['start 7890', 'stop']);
  });

  test('leaves a proxy it never set alone', () async {
    final proxy = _FakeProxy();
    final queue = SystemProxyQueue(proxy);

    await queue.apply(_state(isStart: false));
    await queue.close();

    expect(proxy.calls, isEmpty);
  });

  test('tries a failed stop again on close', () async {
    final proxy = _FakeProxy();
    final queue = SystemProxyQueue(proxy);

    await queue.apply(_state(isStart: true));
    proxy.held = Future.value(false);
    await queue.apply(_state(isStart: false));
    await queue.close();
    await queue.close();

    expect(proxy.calls, ['start 7890', 'stop', 'stop']);
  });

  testWidgets('shows the proxy failure reason in a banner', (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    globalState.container = container;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          locale: Locale('en'),
          withStatusManager: true,
          child: SizedBox(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final proxy = _FakeProxy();
    final queue = SystemProxyQueue(proxy);
    proxy.failureResult = const ProxyFailure('gsettings exited with 1');

    expect(await queue.apply(_state(isStart: true)), isFalse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text('Failed to set the system proxy: gsettings exited with 1'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('shows the failure reason when clearing the proxy fails', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    globalState.container = container;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          locale: Locale('en'),
          withStatusManager: true,
          child: SizedBox(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final proxy = _FakeProxy();
    final queue = SystemProxyQueue(proxy);
    await queue.apply(_state(isStart: true));
    proxy.failureResult = const ProxyFailure('networksetup exited with 1');

    expect(await queue.clear(), isFalse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text('Failed to set the system proxy: networksetup exited with 1'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  group('releaseStale', () {
    test('stops a proxy still pointing at the recorded port', () async {
      final proxy = _FakeProxy();
      final record = _FakeOwnProxyRecord(7890);
      final queue = SystemProxyQueue(proxy, record: record);
      final ports = <int?>[];
      final sub = queue.ownPorts.listen(ports.add);
      addTearDown(sub.cancel);

      expect(await queue.releaseStale((_) async => true), isTrue);
      await pumpEventQueue();

      expect(proxy.calls, ['stop']);
      expect(record.port, isNull);
      expect(ports, [null]);
    });

    test('forgets a recorded port the system no longer points at', () async {
      final proxy = _FakeProxy();
      final record = _FakeOwnProxyRecord(7890);
      final queue = SystemProxyQueue(proxy, record: record);

      expect(await queue.releaseStale((_) async => false), isFalse);

      expect(proxy.calls, isEmpty);
      expect(record.port, isNull);
    });

    test('keeps the record when the OS gives no answer', () async {
      final proxy = _FakeProxy();
      final record = _FakeOwnProxyRecord(7890);
      final queue = SystemProxyQueue(proxy, record: record);

      expect(await queue.releaseStale((_) async => null), isFalse);

      expect(proxy.calls, isEmpty);
      expect(record.port, 7890);
    });

    test('does not ask the OS when nothing was recorded', () async {
      final proxy = _FakeProxy();
      final queue = SystemProxyQueue(proxy, record: _FakeOwnProxyRecord());
      var asked = false;

      expect(
        await queue.releaseStale((_) async {
          asked = true;
          return true;
        }),
        isFalse,
      );

      expect(asked, isFalse);
      expect(proxy.calls, isEmpty);
    });

    test('leaves a proxy this queue applied to its own stop', () async {
      final proxy = _FakeProxy();
      final queue = SystemProxyQueue(proxy, record: _FakeOwnProxyRecord());
      await queue.apply(_state(isStart: true));
      var asked = false;

      expect(
        await queue.releaseStale((_) async {
          asked = true;
          return true;
        }),
        isFalse,
      );

      expect(asked, isFalse);
      expect(proxy.calls, ['start 7890']);
    });

    test('asks the OS about the recorded port', () async {
      final proxy = _FakeProxy();
      final queue = SystemProxyQueue(proxy, record: _FakeOwnProxyRecord(7890));
      final asked = <int>[];

      await queue.releaseStale((port) async {
        asked.add(port);
        return false;
      });

      expect(asked, [7890]);
    });
  });
}
