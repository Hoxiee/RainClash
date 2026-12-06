import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/common/app_localizations.dart';
import 'package:rainclash/l10n/l10n.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/providers.dart';
import 'package:rainclash/views/extensions.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

class _FakeExtensions extends Extensions {
  _FakeExtensions(this.catalog);

  final ExtensionCatalog catalog;

  @override
  Future<ExtensionCatalog> build() async => catalog;
}

void main() {
  setUpAll(() async {
    await AppLocalizations.load(const Locale('en'));
  });

  testWidgets('lists available extensions and offers installation', (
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
          license: 'GPL-3.0-or-later',
          maturity: 'stable',
        ),
      ],
    );
    await tester.pumpWidget(
      TestApp(
        wrapInProviderScope: true,
        overrides: [
          coreStatusProvider.overrideWithBuild((_, _) => CoreStatus.connected),
          extensionsProvider.overrideWith(() => _FakeExtensions(catalog)),
        ],
        child: const ExtensionsView(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('OpenFlux'), findsOneWidget);
    expect(
      find.text(currentAppLocalizations.extensionsInstall),
      findsOneWidget,
    );
    expect(find.textContaining('Version 0.1.0'), findsOneWidget);
    expect(find.textContaining('GPL-3.0-or-later'), findsOneWidget);
  });

  testWidgets('shows an installed extension process state', (tester) async {
    const catalog = ExtensionCatalog(
      installed: [
        ExtensionInfo(
          id: 'openflux',
          name: 'OpenFlux',
          version: '0.1.0',
          schemes: ['openflux'],
          installed: true,
          verified: true,
          processes: 1,
          readiness: 'ready',
        ),
      ],
    );
    await tester.pumpWidget(
      TestApp(
        wrapInProviderScope: true,
        overrides: [
          coreStatusProvider.overrideWithBuild((_, _) => CoreStatus.connected),
          extensionsProvider.overrideWith(() => _FakeExtensions(catalog)),
        ],
        child: const ExtensionsView(),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining(currentAppLocalizations.extensionsStateReady),
      findsOneWidget,
    );
    expect(
      find.textContaining(currentAppLocalizations.extensionsProcesses(1)),
      findsOneWidget,
    );
  });

  testWidgets('asks for the core before listing extensions', (tester) async {
    await tester.pumpWidget(
      TestApp(
        wrapInProviderScope: true,
        overrides: [
          coreStatusProvider.overrideWithBuild(
            (_, _) => CoreStatus.disconnected,
          ),
          extensionsProvider.overrideWith(
            () => _FakeExtensions(const ExtensionCatalog()),
          ),
        ],
        child: const ExtensionsView(),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(currentAppLocalizations.extensionsCoreRequired),
      findsOneWidget,
    );
    expect(
      find.byTooltip(currentAppLocalizations.extensionsRefresh),
      findsNothing,
    );
  });
}
