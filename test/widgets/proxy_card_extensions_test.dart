import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rainclash/common/app_localizations.dart';
import 'package:rainclash/l10n/l10n.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/state.dart';
import 'package:rainclash/views/proxies/card.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';

class _FakeExtensions extends Extensions {
  _FakeExtensions(this.catalog);

  final ExtensionCatalog catalog;
  static int installs = 0;

  @override
  Future<ExtensionCatalog> build() async => catalog;

  @override
  Future<void> install(String id) async {
    installs++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await AppLocalizations.load(const Locale('en'));
  });

  setUp(() => _FakeExtensions.installs = 0);

  testWidgets('a missing extension is named on the card and installable', (
    tester,
  ) async {
    const catalog = ExtensionCatalog(
      available: [
        ExtensionInfo(
          id: 'openflux',
          name: 'OpenFlux',
          version: '0.1.0',
          schemes: ['openflux'],
          udp: true,
        ),
      ],
    );
    final container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(TestProfiles.new),
        extensionsProvider.overrideWith(() => _FakeExtensions(catalog)),
        delayDataSourceProvider.overrideWithBuild((_, _) => const {}),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container.read(viewSizeProvider.notifier).value = const Size(900, 600);

    tester.view.physicalSize = const Size(900, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          homeBuilder: (child) => Scaffold(body: child),
          child: const Center(
            child: SizedBox(
              width: 280,
              height: 120,
              child: ProxyCard(
                groupName: 'group',
                testUrl: 'https://example.com/generate_204',
                proxy: Proxy(
                  name: 'Flux',
                  type: 'extension',
                  extension: 'openflux',
                ),
                groupType: GroupType.Selector,
                type: ProxyCardType.standard,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(currentAppLocalizations.extensionsMissing('openflux')),
      findsOneWidget,
    );
    final install = find.byTooltip(
      currentAppLocalizations.extensionsInstallAction,
    );
    expect(install, findsOneWidget);
    await tester.tap(install);
    await tester.pump();
    expect(_FakeExtensions.installs, 1);
    expect(tester.takeException(), isNull);
  });
}
