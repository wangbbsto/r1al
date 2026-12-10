import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:real_tsl/core/theme.dart';
import 'package:real_tsl/pages/debug_page.dart';

Future<void> _loadFonts() async {
  const cjk = '/usr/share/fonts/opentype/noto';
  final loader = FontLoader('NotoSansCJK');
  for (final f in [
    'NotoSansCJK-Regular.ttc',
    'NotoSansCJK-Medium.ttc',
    'NotoSansCJK-Bold.ttc'
  ]) {
    final bytes = await File('$cjk/$f').readAsBytes();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();

  const material =
      '/home/user/flutter/bin/cache/artifacts/material_fonts';
  final icons =
      await File('$material/MaterialIcons-Regular.otf').readAsBytes();
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(icons))))
      .load();
}

Widget _wrap(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: R1Theme.light(fontFamily: 'NotoSansCJK'),
      home: child,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await _loadFonts();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('2.3.4 调试页输入框预览', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 300));
    await tester.pumpWidget(_wrap(const DebugPage()));
    await tester.pump(const Duration(milliseconds: 300));

    await tester.enterText(
        find.byType(TextField).last, 'D93B,01 00 00 00 00 E3');
    await tester.pump(const Duration(milliseconds: 200));

    await expectLater(find.byType(DebugPage),
        matchesGoldenFile('goldens/99_debug_input.png'));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });
}
