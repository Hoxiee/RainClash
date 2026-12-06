import 'package:rainclash/core/controller.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/models.dart';
import 'package:rainclash/subscriptions/imports/subscription/extension_catalog.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'app.dart';
import 'core.dart';

part 'generated/extensions.g.dart';

@Riverpod(keepAlive: true)
class Extensions extends _$Extensions {
  CoreController get _core => ref.read(coreHandlerProvider);

  @override
  Future<ExtensionCatalog> build() async {
    if (ref.watch(coreStatusProvider) != CoreStatus.connected) {
      return const ExtensionCatalog();
    }
    return _fetch();
  }

  Future<ExtensionCatalog> _fetch() async {
    final catalog = await _core.getExtensions();
    updateExtensionCatalog(
      extensionEntriesOf(
        installed: catalog.installed,
        available: catalog.available,
      ),
    );
    return catalog;
  }

  Future<void> refresh() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(() async {
      final catalog = await _core.refreshExtensionCatalog();
      updateExtensionCatalog(
        extensionEntriesOf(
          installed: catalog.installed,
          available: catalog.available,
        ),
      );
      return catalog;
    });
  }

  Future<void> install(String id) async {
    await _core.installExtension(id);
    state = AsyncData(await _fetch());
  }

  Future<void> installLocal(String path) async {
    await _core.installLocalExtension(path);
    state = AsyncData(await _fetch());
  }

  Future<void> remove(String id) async {
    await _core.removeExtension(id);
    state = AsyncData(await _fetch());
  }

  Future<void> retry(String id) async {
    await _core.retryExtension(id);
    state = AsyncData(await _fetch());
  }
}
