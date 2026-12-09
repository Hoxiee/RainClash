import 'dart:async';

import 'package:rainclash/database/database.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/models/work_network.dart';
import 'package:rainclash/providers/app.dart';
import 'package:rainclash/providers/core.dart';
import 'package:rainclash/work/credentials.dart';
import 'package:rainclash/work/repository.dart';
import 'package:rainclash/work/session.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'generated/work.g.dart';

@Riverpod(keepAlive: true)
WorkNetworkRepository workRepository(Ref ref) =>
    WorkNetworkRepository(database, SystemWorkKeyStore());

@riverpod
Stream<List<WorkNetwork>> workNetworks(Ref ref) =>
    ref.watch(workRepositoryProvider).database.workNetworksDao.query().watch();

@riverpod
Stream<WorkIntent?> workIntent(Ref ref) {
  final db = ref.watch(workRepositoryProvider).database;
  return db
      .select(db.workIntents)
      .watchSingleOrNull()
      .map((row) => row?.snapshot);
}

@Riverpod(keepAlive: true)
class WorkSession extends _$WorkSession {
  late WorkSessionController controller;

  @override
  int build() {
    controller = WorkSessionController(
      ref.watch(workRepositoryProvider),
      DesktopWorkGateway(ref.watch(coreHandlerProvider)),
      changed: () {
        if (ref.mounted) state++;
      },
    );
    ref.listen(
      safeModeProvider,
      (_, next) => controller.safeMode = next,
      fireImmediately: true,
    );
    ref.listen(coreStatusProvider, (_, next) {
      controller.invalidate();
      if (next == CoreStatus.connected && !controller.safeMode) {
        unawaited(controller.refresh());
      }
    });
    return 0;
  }
}
