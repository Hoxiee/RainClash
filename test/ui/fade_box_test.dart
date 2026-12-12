import 'package:rainclash/ui/fade_box.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('FadeScaleBox keeps the height of its child', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 72,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FadeScaleBox(
                  child: SizedBox.square(key: Key('button'), dimension: 44),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final button = tester.getSize(find.byKey(const Key('button')));
    expect(tester.getSize(find.byType(FadeScaleBox)), button);
  });
}
