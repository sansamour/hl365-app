import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:navbridge/pages/settings/settings_widgets.dart';

void main() {
  testWidgets('floating window shape: marks the stored one, reports the tap', (
    tester,
  ) async {
    final picked = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          // '34' is the untouched default: the lying shape.
          body: FloatingShapeChoice(aspect: '34', onPick: picked.add),
        ),
      ),
    );
    final choices = tester
        .widgetList<SettingsChoice>(find.byType(SettingsChoice))
        .toList();
    expect([for (final c in choices) c.selected], [true, false]);
    await tester.tap(find.text('Nằm dọc'));
    await tester.tap(find.text('Nằm ngang'));
    expect(picked, ['portrait', 'landscape']);
  });
}
