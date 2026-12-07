import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:rainclash/database/database.dart' as app_db;

typedef TestDatabaseHandle = ({
  app_db.Database previous,
  app_db.Database database,
});

/// Uses an in-memory database so rules tests do not need path_provider.
TestDatabaseHandle useTestDatabase() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final previous = app_db.database;
  final database = app_db.Database(NativeDatabase.memory());
  app_db.database = database;
  return (previous: previous, database: database);
}

Future<void> restoreTestDatabase(TestDatabaseHandle handle) async {
  app_db.database = handle.previous;
  await handle.database.close();
}
