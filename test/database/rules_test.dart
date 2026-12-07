import 'package:drift/native.dart';
import 'package:rainclash/common/regional/country_profile.dart';
import 'package:rainclash/database/database.dart';
import 'package:rainclash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Database database;

  setUp(() async {
    database = Database(NativeDatabase.memory());
    await database.profilesDao.putAll([
      const Profile(id: 1, autoUpdateDuration: Duration.zero).toCompanion(),
    ]);
  });

  tearDown(() async {
    await database.close();
  });

  test('added rules follow profile then global UI order', () async {
    await database.rulesDao.putRule(
      const Rule(id: 4, content: 'global second', order: 'b'),
    );
    await database.rulesDao.putRule(
      const Rule(id: 2, content: 'profile second', order: 'b'),
      profileId: 1,
    );
    await database.rulesDao.putRule(
      const Rule(id: 3, content: 'global first', order: 'a'),
    );
    await database.rulesDao.putRule(
      const Rule(id: 1, content: 'profile first', order: 'a'),
      profileId: 1,
    );

    final rules = await database.rulesDao.queryAddedRules(1).get();

    expect(rules.map((rule) => rule.id), [1, 2, 3, 4]);
  });

  test('region rules are replaced while user rules stay', () async {
    await database.rulesDao.putRule(
      Rule.parse('DOMAIN-SUFFIX,example.com,DIRECT').copyWith(order: 'a0'),
    );
    await database.rulesDao.putRule(
      Rule.parse('GEOSITE,category-ru,DIRECT').copyWith(order: 'b0'),
    );
    await database.rulesDao.putRule(
      Rule.parse('GEOIP,RU,DIRECT,no-resolve').copyWith(order: 'c0'),
    );

    await database.rulesDao.replaceGlobalRegionRules(
      remove: shippedRegionalDirectRules,
      add: directRulesForCode('IR'),
    );

    var rules = await database.rulesDao.queryGlobalRules().get();
    expect(rules.map((rule) => rule.rawValue), [
      'GEOSITE,category-ir,DIRECT',
      'GEOIP,IR,DIRECT,no-resolve',
      'DOMAIN-SUFFIX,example.com,DIRECT',
    ]);

    await database.rulesDao.replaceGlobalRegionRules(
      remove: shippedRegionalDirectRules,
      add: const [],
    );

    rules = await database.rulesDao.queryGlobalRules().get();
    expect(rules.map((rule) => rule.rawValue), [
      'DOMAIN-SUFFIX,example.com,DIRECT',
    ]);
  });
}
