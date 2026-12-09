// R1Toast 真实渲染（严格走 Flutter 控件，不是 HTML 模拟）
// 运行：flutter test --update-goldens test/toast_preview_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:real_tsl/core/theme.dart';
import 'package:real_tsl/core/ui.dart';

Future<void> _loadCjkFont() async {
  const dir = '/usr/share/fonts/opentype/noto';
  final loader = FontLoader('NotoSansCJK');
  for (final f in [
    'NotoSansCJK-Regular.ttc',
    'NotoSansCJK-Medium.ttc',
    'NotoSansCJK-Bold.ttc',
  ]) {
    final bytes = await File('$dir/$f').readAsBytes();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}

/// 背景：模拟固件刷写页的浅色卡片堆叠（只用于观察白卡对比度）
Widget _bg() => Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFFE8EEF6), Color(0xFFDCE6F2)],
        ),
      ),
      child: Column(
        children: [
          const SizedBox(height: 96),
          for (final t in ['运行固件', 'BOOT升级（慎重）', '刷机救砖'])
            Container(
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              height: 150,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
              ),
              padding: const EdgeInsets.all(18),
              alignment: Alignment.topLeft,
              child: Text(t,
                  style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF0F172A))),
            ),
        ],
      ),
    );

Widget _app(String msg, {String? sub, bool ok = false, bool dark = false}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: (dark ? R1Theme.dark : R1Theme.light)(fontFamily: 'NotoSansCJK'),
      home: Scaffold(
        body: Builder(builder: (ctx) {
          return Stack(
            children: [
              Positioned.fill(child: _bg()),
              Center(
                child: ElevatedButton(
                  onPressed: () =>
                      R1Toast.show(ctx, msg, subtitle: sub, ok: ok),
                  child: const Text('show'),
                ),
              ),
            ],
          );
        }),
      ),
    );

Future<void> _shoot(WidgetTester tester, Widget app, String name,
    {bool keepShadows = false}) async {
  tester.view.physicalSize = const Size(786, 1704);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(app);
  await tester.tap(find.text('show'));
  // 先 pump 一帧让 OverlayEntry 建树（initState 里才启动控制器），再推进 700ms
  await tester.pump();
  // 700ms：缩放已过冲归位、描线走完、进度条行进中
  await tester.pump(const Duration(milliseconds: 700));
  // ignore: avoid_print
  if (keepShadows) debugDisableShadows = false;
  await expectLater(
      find.byType(MaterialApp), matchesGoldenFile('goldens/$name.png'));
  if (keepShadows) debugDisableShadows = true;
  // 走完停留 + 收起，避免 Timer 泄漏
  await tester.pump(const Duration(milliseconds: 1200));
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pumpWidget(const SizedBox());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await _loadCjkFont();
  });

  testWidgets('提示卡 · 成功（短文案）', (tester) async {
    await _shoot(tester, _app('蓝牙已连接', sub: 'TSL9 · 密码验证通过', ok: true),
        'toast_01_success',
        keepShadows: true);
  });

  testWidgets('提示卡 · 失败（长文案 2 行）', (tester) async {
    await _shoot(
        tester,
        _app('开启强制升级模式失败',
            sub:
                'MissingPluginException: No implementation found for method start'),
        'toast_02_fail',
        keepShadows: true);
  });

  testWidgets('弹窗 · 刷写确认（dialogTheme）', (tester) async {
    tester.view.physicalSize = const Size(786, 1704);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: R1Theme.light(fontFamily: 'NotoSansCJK').copyWith(
        filledButtonTheme: FilledButtonThemeData(
          style: ButtonStyle(
            textStyle: const WidgetStatePropertyAll(TextStyle(
                fontFamily: 'NotoSansCJK', fontWeight: FontWeight.w500)),
          ),
        ),
      ),
      home: Scaffold(
        body: Builder(builder: (ctx) {
          return Stack(children: [
            Positioned.fill(child: _bg()),
            Center(
              child: ElevatedButton(
                onPressed: () => showDialog(
                  context: ctx,
                  builder: (_) => AlertDialog(
                    title: const Text('确认升级运行固件'),
                    content: const Text(
                        '识别到固件 TSL9，与当前硬件 TSL9 匹配。\n刷写过程中请勿操作手机，保持模块供电。'),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('取消')),
                      FilledButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('确定升级')),
                    ],
                  ),
                ),
                child: const Text('dialog'),
              ),
            ),
          ]);
        }),
      ),
    ));
    await tester.tap(find.text('dialog'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    debugDisableShadows = false;
    await tester.pump();
    await expectLater(find.byType(MaterialApp),
        matchesGoldenFile('goldens/dialog_01_confirm.png'));
    debugDisableShadows = true;
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('提示卡 · 深色', (tester) async {
    await _shoot(tester, _app('固件已写入', sub: '模块将自动重启', ok: true, dark: true),
        'toast_03_dark',
        keepShadows: true);
  });
}
