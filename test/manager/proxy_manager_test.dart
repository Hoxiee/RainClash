import 'package:rainclash/common/proxy.dart';
import 'package:rainclash/manager/proxy_manager.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/app.dart';
import 'package:rainclash/providers/config.dart';
import 'package:rainclash/providers/state.dart';
import 'package:rainclash/state.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proxy/proxy.dart' as proxy_plugin;

import '../helpers/test_app.dart';

class _RecordingProxy implements proxy_plugin.Proxy {
  static const _failure = proxy_plugin.ProxyFailure(
    'native could not apply it',
  );

  final calls = <String>[];

  @override
  Future<bool> startProxy(
    int port, [
    List<String> bypassDomain = const [],
  ]) async {
    return await startProxyDetailed(port, bypassDomain) == null;
  }

  @override
  Future<proxy_plugin.ProxyFailure?> startProxyDetailed(
    int port, [
    List<String> bypassDomain = const [],
  ]) async {
    calls.add('start $port');
    return _failure;
  }

  @override
  Future<bool> stopProxy() async => await stopProxyDetailed() == null;

  @override
  Future<proxy_plugin.ProxyFailure?> stopProxyDetailed() async {
    calls.add('stop');
    return _failure;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late _RecordingProxy proxy;
  late SystemProxyQueue queue;

  setUp(() {
    proxy = _RecordingProxy();
    container = ProviderContainer();
    globalState.container = container;
  });

  tearDown(() => container.dispose());

  Future<void> pumpProxyManager(WidgetTester tester) async {
    queue = SystemProxyQueue(proxy);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          child: ProxyManager(
            proxyQueue: queue,
            child: const SizedBox(key: Key('child')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  void enableSystemProxy({required bool running, int mixedPort = 7890}) {
    container.read(networkSettingProvider.notifier).value = const NetworkProps()
        .copyWith(systemProxy: true);
    container.read(patchClashConfigProvider.notifier).value =
        const PatchClashConfig().copyWith(mixedPort: mixedPort);
    container.read(runTimeProvider.notifier).value = running ? 1 : null;
  }

  testWidgets('renders its child unchanged', (tester) async {
    await pumpProxyManager(tester);

    expect(find.byKey(const Key('child')), findsOneWidget);
    expect(tester.takeException(), null);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('platform failures never escape the update chain', (
    tester,
  ) async {
    await pumpProxyManager(tester);

    enableSystemProxy(running: true);
    await tester.pumpAndSettle();

    expect(proxy.calls, ['start 7890']);
    expect(tester.takeException(), null);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a failed update does not stall later transitions', (
    tester,
  ) async {
    await pumpProxyManager(tester);

    enableSystemProxy(running: true);
    await tester.pump();
    enableSystemProxy(running: true, mixedPort: 7891);
    await tester.pump();
    container.read(runTimeProvider.notifier).value = null;
    await tester.pumpAndSettle();

    expect(proxy.calls, ['start 7890', 'start 7891', 'stop']);
    expect(container.read(proxyStateProvider).isStart, isFalse);
    expect(tester.takeException(), null);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('a running core reports the mixed port as the proxy target', () {
    container.read(runTimeProvider.notifier).value = 1;
    container.read(networkSettingProvider.notifier).value = const NetworkProps()
        .copyWith(systemProxy: true);
    container.read(patchClashConfigProvider.notifier).value =
        const PatchClashConfig().copyWith(mixedPort: 7892);

    final state = container.read(proxyStateProvider);
    expect(state.isStart, isTrue);
    expect(state.systemProxy, isTrue);
    expect(state.port, 7892);
  });

  test('an excluded SSID suspends the system proxy', () {
    final suspended = ProviderContainer(
      overrides: [
        excludeSSIDsProvider.overrideWithValue(const ['Office Wi-Fi']),
      ],
    );
    addTearDown(suspended.dispose);
    suspended.read(runTimeProvider.notifier).value = 1;
    suspended.read(currentSSIDProvider.notifier).value = 'Office Wi-Fi';

    expect(suspended.read(proxyStateProvider).isStart, isFalse);
  });
}
