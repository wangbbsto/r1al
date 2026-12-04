// 临时：渲染 Tsl控制 首页，检查「标题 + 开启/关闭」是否真的画出来
// 运行：flutter test --update-goldens test/_ctl_preview_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:real_tsl/pages/tsl_control_page.dart';

Future<void> _fonts() async {
  const dir = '/usr/share/fonts/opentype/noto';
  final cjk = FontLoader('NotoSansCJK');
  for (final f in ['NotoSansCJK-Regular.ttc', 'NotoSansCJK-Medium.ttc', 'NotoSansCJK-Bold.ttc']) {
    cjk.addFont(Future.value(ByteData.sublistView(await File('$dir/$f').readAsBytes())));
  }
  await cjk.load();
  const m = '/home/user/toolchains/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
  final icons = FontLoader('MaterialIcons')
    ..addFont(Future.value(ByteData.sublistView(await File(m).readAsBytes())));
  await icons.load();
}

void main() {
  setUpAll(() async {
    HttpOverrides.global = null;
    await _fonts();
  });



  testWidgets('ctl page disconnected', (tester) async {
    debugDisableShadows = false;
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1179, 2556);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(fontFamily: 'NotoSansCJK', useMaterial3: true),
      home: const TslControlPage(),
    ));
    await tester.pump(const Duration(milliseconds: 400));
    await expectLater(
      find.byType(TslControlPage),
      matchesGoldenFile('_shots/ctl_disconnected.png'),
    );
    debugDisableShadows = true;
  });

  testWidgets('ctl toast warn (未连接点击)', (tester) async {
    debugDisableShadows = false;
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1179, 2556);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(fontFamily: 'NotoSansCJK', useMaterial3: true),
      home: const TslControlPage(),
    ));
    await tester.pump(const Duration(milliseconds: 400));

    // 第一行的「开启」
    await tester.tap(find.text('开启').first);
    await tester.pump(); // 触发 setState / 动画 forward
    await tester.pump(const Duration(milliseconds: 60)); // 入场中
    await expectLater(
      find.byType(TslControlPage),
      matchesGoldenFile('_shots/ctl_toast_in.png'),
    );
    await tester.pump(const Duration(milliseconds: 640)); // 700ms：描线画完、进度条过半
    await expectLater(
      find.byType(TslControlPage),
      matchesGoldenFile('_shots/ctl_toast_full.png'),
    );
    await tester.pump(const Duration(milliseconds: 920)); // 1.62s：开始收起
    await tester.pump(const Duration(milliseconds: 80));
    await expectLater(
      find.byType(TslControlPage),
      matchesGoldenFile('_shots/ctl_toast_out.png'),
    );
    debugDisableShadows = true;
  });
}
