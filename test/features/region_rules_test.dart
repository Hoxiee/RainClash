import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/common/regional/country_profile.dart';
import 'package:rainclash/database/database.dart' as app_db;
import 'package:rainclash/models/models.dart';
import 'package:rainclash/providers/action.dart';
import 'package:riverpod/riverpod.dart';

void main() {
  late app_db.Database previous;
  late app_db.Database database;
  late ProviderContainer container;

  setUp(() {
    previous = app_db.database;
    database = app_db.Database(NativeDatabase.memory());
    app_db.database = database;
    container = ProviderContainer();
  });

  tearDown(() async {
    container.dispose();
    app_db.database = previous;
    await database.close();
  });

  test('applying a region replaces the previous region rules', () async {
    final dao = database.rulesDao;
    await dao.putRule(
      Rule.parse('DOMAIN-SUFFIX,example.com,DIRECT').copyWith(order: 'a0'),
    );

    await container.read(systemActionProvider.notifier).applyRegion('RU');
    var rawRules = (await dao.queryGlobalRules().get())
        .map((rule) => rule.rawValue)
        .toList();
    expect(rawRules, containsAll(directRulesForCode('RU')));
    expect(rawRules, contains('DOMAIN-SUFFIX,example.com,DIRECT'));

    await container.read(systemActionProvider.notifier).applyRegion('IR');
    rawRules = (await dao.queryGlobalRules().get())
        .map((rule) => rule.rawValue)
        .toList();
    expect(rawRules, containsAll(directRulesForCode('IR')));
    expect(rawRules, isNot(contains('GEOSITE,category-ru,DIRECT')));
    expect(rawRules, isNot(contains('GEOIP,RU,DIRECT,no-resolve')));
    expect(rawRules, contains('DOMAIN-SUFFIX,example.com,DIRECT'));

    await container.read(systemActionProvider.notifier).applyRegion(null);
    rawRules = (await dao.queryGlobalRules().get())
        .map((rule) => rule.rawValue)
        .toList();
    expect(rawRules, ['DOMAIN-SUFFIX,example.com,DIRECT']);
  });
}
