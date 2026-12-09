import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/enum/enum.dart';
import 'package:rainclash/features/connection/connection_filters.dart';
import 'package:rainclash/models/models.dart';

enum _Status { all, hot }

enum _Field implements RecordField<_Item> {
  name,
  tag;

  @override
  String get label => switch (this) {
    _Field.name => 'Name',
    _Field.tag => 'Tag',
  };

  @override
  Iterable<String> valuesOf(_Item item) => switch (this) {
    _Field.name => [item.name, item.alias],
    _Field.tag => [item.tag],
  };
}

final class _Item {
  const _Item(this.name, this.alias, this.tag, {this.hot = false});

  final String name;
  final String alias;
  final String tag;
  final bool hot;
}

ConditionFilterController<_Item, _Status> _controller() =>
    ConditionFilterController(
      facets: [
        RecordFacet<_Item>(
          RecordFacetKind.app,
          (item) => [item.name],
          offered: true,
        ),
      ],
      statuses: _Status.values,
      fields: _Field.values,
      labelOf: (status) => status.name,
      statusHolds: (status, item) => status == _Status.all || item.hot,
      showsText: (count) => 'shows $count',
      valuesInText: (field) => 'values in $field',
      conditionTip: () => 'tip',
      fieldOf: (kind) => kind == RecordFacetKind.app ? _Field.name : null,
      suggestedValuesOf: (field, item) => field.valuesOf(item),
    );

const _alpha = _Item('alpha', 'a', 'red', hot: true);
const _beta = _Item('beta', 'b', 'blue');
const _items = [_alpha, _beta];

void main() {
  late ConditionFilterController<_Item, _Status> controller;

  setUp(() {
    controller = _controller();
  });

  tearDown(() {
    controller.dispose();
  });

  test('a status narrows only when it is not the first one', () {
    expect(controller.isFiltering, isFalse);
    expect(controller.narrowsPastStatus, isFalse);
    expect(controller.apply(_items), _items);
    expect(controller.statusHolds(_Status.hot, _alpha), isTrue);
    expect(controller.statusHolds(_Status.hot, _beta), isFalse);

    controller.status = _Status.hot;

    expect(controller.isFiltering, isTrue);
    expect(controller.narrowsPastStatus, isFalse);
    expect(controller.apply(_items), [_alpha]);

    controller.status = _Status.all;

    expect(controller.isFiltering, isFalse);
  });

  test('conditions add once, replace by identity and remove', () {
    final first = RecordCondition<_Item>(_Field.name, 'alpha');
    final second = RecordCondition<_Item>(_Field.tag, 'blue');

    controller.addCondition(first);
    controller.addCondition(first);
    controller.addCondition(second);

    expect(controller.conditions, [first, second]);
    expect(controller.apply(_items), isEmpty);

    controller.replace(first, RecordCondition<_Item>(_Field.name, 'beta'));

    expect(controller.conditions, [
      RecordCondition<_Item>(_Field.name, 'beta'),
      second,
    ]);
    expect(controller.apply(_items), [_beta]);

    controller.removeCondition(second);

    expect(controller.conditions, hasLength(1));
  });

  test('a filter is replaced by its condition and widens its field', () {
    controller.add(const RecordFilter(RecordFacetKind.app, 'alpha'));
    expect(controller.isFiltering, isTrue);
    expect(controller.apply(_items), [_alpha]);

    controller.replace(
      const RecordFilter(RecordFacetKind.app, 'alpha'),
      RecordCondition<_Item>(_Field.name, 'beta'),
    );

    expect(controller.filters, isEmpty);
    expect(controller.conditions, [
      RecordCondition<_Item>(_Field.name, 'beta'),
    ]);
    expect(controller.apply(_items), [_beta]);
  });

  test('only keeps excludes and one condition for the field', () {
    final excluded = RecordCondition<_Item>(
      _Field.name,
      'alpha',
      excludes: true,
    );
    final tagged = RecordCondition<_Item>(_Field.tag, 'blue');
    controller
      ..addCondition(excluded)
      ..addCondition(RecordCondition<_Item>(_Field.name, 'beta'))
      ..addCondition(tagged)
      ..add(const RecordFilter(RecordFacetKind.app, 'alpha'));

    controller.only(RecordFacetKind.app, 'beta');

    expect(controller.conditions, [excluded, tagged]);
    expect(controller.filters, const [
      RecordFilter(RecordFacetKind.app, 'beta'),
    ]);
    expect(controller.selectedOf(RecordFacetKind.app), ['beta']);
    expect(controller.apply(_items), [_beta]);

    controller.clear(RecordFacetKind.app);

    expect(controller.filters, isEmpty);
  });

  test('clearConditions drops conditions and every filter', () {
    controller
      ..addCondition(RecordCondition<_Item>(_Field.name, 'alpha'))
      ..add(const RecordFilter(RecordFacetKind.app, 'alpha'));

    controller.clearConditions();

    expect(controller.conditions, isEmpty);
    expect(controller.filters, isEmpty);
    expect(controller.isFiltering, isFalse);
  });

  test('offering counts statuses and notifies only on changed counts', () {
    var notifications = 0;
    controller.counted.addListener(() => notifications++);

    controller.offer(_items);

    expect(controller.countOf(_Status.all), 2);
    expect(controller.countOf(_Status.hot), 1);
    expect(notifications, 1);

    controller.offer(_items);

    expect(notifications, 1);

    controller.offer(const [_alpha]);

    expect(controller.countOf(_Status.all), 1);
    expect(notifications, 2);
  });

  test('drafts count the rows a condition would hold', () {
    controller
      ..offer(_items)
      ..addCondition(RecordCondition<_Item>(_Field.tag, 'blue'));

    final draft = controller.draftOn(_Field.name);

    expect(draft.shown, 1);
    expect(draft.countWith(RecordCondition<_Item>(_Field.name, 'beta')), 1);
    expect(
      draft.countWith(
        RecordCondition<_Item>(_Field.name, 'beta', excludes: true),
      ),
      0,
    );
    expect(draft.suggestionsOf('a'), [('alpha', 1), ('a', 1), ('beta', 1)]);
    expect(draft.suggestionsOf('', limit: 1), hasLength(1));

    controller.removeCondition(controller.conditions.single);
    final clean = controller.draftOn(_Field.name);

    expect(clean.shown, 2);
    expect(
      clean.countWith(
        RecordCondition<_Item>(_Field.name, 'beta', excludes: true),
      ),
      1,
    );
  });

  test('excludes and equals conditions narrow their matches', () {
    controller
      ..addCondition(RecordCondition<_Item>(_Field.name, 'alpha'))
      ..addCondition(RecordCondition<_Item>(_Field.tag, 'red', excludes: true))
      ..addCondition(
        RecordCondition<_Item>(
          _Field.name,
          'ALPHA',
          match: ConditionMatch.equals,
        ),
      );

    expect(controller.conditions, hasLength(3));
    expect(
      controller.apply(_items),
      isEmpty,
      reason:
          'the equals condition and the excluding condition cannot hold together',
    );
  });
}
