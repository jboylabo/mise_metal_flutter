import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:mise_metal_flutter/main.dart';

void main() {
  testWidgets('非 iOS 環境ではネイティブを呼ばずにメッセージを表示する', (tester) async {
    await tester.pumpWidget(const RubiksCubeApp());
    await tester.pump();

    expect(find.text('このサンプルは iOS（Metal）専用です。'), findsOneWidget);
    expect(find.byType(Texture), findsNothing);

    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.onChanged, isNull);
  });
}
