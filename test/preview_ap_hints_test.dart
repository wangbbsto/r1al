// 预览图（单张）：AP 设置页 26 项，固件要求单独成行、整页常亮
// 运行：flutter test --update-goldens test/preview_ap_hints_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tsl_module/app.dart';
import 'package:tsl_module/core/theme.dart';
import 'package:tsl_module/core/license.dart';
import 'package:tsl_module/pages/ap_settings_page.dart';

Future<void> _fonts() async {
  const dir = '/usr/share/fonts/opentype/noto';
  final loader = FontLoader('NotoSansCJK');
  for (final f in ['NotoSansCJK-Regular.ttc', 'NotoSansCJK-Medium.ttc', 'NotoSansCJK-Bold.ttc']) {
    final bytes = await File('$dir/$f').readAsBytes();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
  final mdir = '${Platform.environment['HOME']}/flutter/bin/cache/artifacts/material_fonts';
  final icons = await File('$mdir/MaterialIcons-Regular.otf').readAsBytes();
  await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons)))).load();
  final roboto = FontLoader('Roboto');
  for (final f in ['Roboto-Regular.ttf', 'Roboto-Medium.ttf', 'Roboto-Bold.ttf']) {
    roboto.addFont(Future.value(ByteData.sublistView(await File('$mdir/$f').readAsBytes())));
  }
  await roboto.load();
}

Widget _wrap(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: R1Theme.light(fontFamily: 'NotoSansCJK'),
      home: Scaffold(body: child),
    );

Uint8List _cfg(int fwByte) {
  final b = Uint8List(60);
  b[0] = 1; // hw_ver
  b[2] = fwByte; // 固件版本高字节：0x43 = V4.3.0
  return b;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await _fonts();
    SharedPreferences.setMockInitialValues({});
    License.unlocked = true;
  });

  testWidgets('AP 设置页 26 项', (tester) async {
    await tester.binding.setSurfaceSize(const Size(430, 3300));
    await tester.pumpWidget(_wrap(const ApSettingsPage()));
    await tester.pump(const Duration(milliseconds: 50));
    ble.ble.connected.value = true;
    ble.ble.configBytes = _cfg(0x43);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(ApSettingsPage),
        matchesGoldenFile('../../tsl模块_产物/预览_AP设置_26项.png'));
    ble.ble.connected.value = false;
    ble.ble.configBytes = null;
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  });
}
