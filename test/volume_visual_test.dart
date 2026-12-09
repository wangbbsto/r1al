import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:real_tsl/core/theme.dart';
import 'package:real_tsl/pages/d933_page.dart';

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

Widget _wrap(Widget child) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: R1Theme.light(fontFamily: 'NotoSansCJK'),
    home: Scaffold(
      backgroundColor: const Color(0xFFF2F2F7),
      body: child,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await _loadFonts();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('R1al 音量开关实际渲染', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const D933Page()));
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.text('音量开关').first);
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(
      find.byType(D933Page),
      matchesGoldenFile('goldens/31_adv_volume_default.png'),
    );

    await tester.tap(find.text('25%').first);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await expectLater(
      find.byType(D933Page),
      matchesGoldenFile('goldens/32_adv_volume_wheel.png'),
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });
}
