import 'package:flutter_test/flutter_test.dart';
import 'package:rainclash/core/api/mapping.dart';
import 'package:rainclash/models/models.dart';

void main() {
  test('proxy group conversion keeps node and group metadata', () {
    final dto = proxyGroupsDtoOf(
      const ProxiesData(
        all: ['TEST-GROUP', 'node-a'],
        proxies: {
          'TEST-GROUP': {
            'name': 'TEST-GROUP',
            'type': 'Selector',
            'all': ['node-a'],
            'now': 'node-a',
            'testUrl': 'https://example.com',
            'expectedStatus': '204',
            'hidden': false,
            'icon': 'group.svg',
            'emptyFallback': 'DIRECT',
          },
          'node-a': {
            'name': 'node-a',
            'type': 'vless',
            'provider-name': 'provider-a',
            'extension': 'reality',
            'desc': 'Node description',
            'favorite': true,
          },
        },
      ),
    );

    final group = dto.groups.single;
    expect(group.expectedStatus, '204');
    expect(group.emptyFallback, 'DIRECT');
    final node = dto.nodes.single;
    expect(node.provider, 'provider-a');
    expect(node.extension, 'reality');
    expect(node.desc, 'Node description');
    expect(node.favorite, isTrue);
  });
}
