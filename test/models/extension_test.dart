import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/models/models.dart';

void main() {
  test('compares extension versions by their numeric components', () {
    expect(compareExtensionVersions('0.10.0', '0.9.0'), greaterThan(0));
    expect(compareExtensionVersions('1.0.0', '1.0.0'), 0);
    expect(compareExtensionVersions('0.1.1', '0.2.0'), lessThan(0));
  });
}
