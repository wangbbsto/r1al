import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:real_tsl/core/theme.dart';
import 'package:real_tsl/pages/ble_page.dart';
import 'package:real_tsl/pages/d933_page.dart';

Widget _wrap(Widget c) => MaterialApp(
      theme: R1Theme.light(),
      home: Scaffold(body: c),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('高级功能页：新增配置页并切换', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const D933Page()));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('功能'), findsOneWidget);
    // 点当前页胶囊 → 弹出选择面板
    await tester.tap(find.byIcon(Icons.expand_more));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('选择配置页'), findsOneWidget);

    // 新增配置页
    await tester.tap(find.text('新增配置页'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('2'), findsWidgets);
    expect(find.text('该配置页暂无功能'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('高级功能页：编辑态长按 1 秒', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const D933Page()));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('编辑'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('长按 1 秒退出'), findsOneWidget);
    expect(find.byIcon(Icons.delete_outline), findsWidgets);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('蓝牙页：已缓存设备区块', (tester) async {
    SharedPreferences.setMockInitialValues({
      'cached_devices_v1':
          '[{"address":"E0:4E:7A:1C:69:29","name":"TSL9-A1B2","lastUsed":2},'
              '{"address":"C8:21:0B:55:0D:74","name":"TSL8-77C3","lastUsed":1}]'
    });
    await tester.binding.setSurfaceSize(const Size(420, 1000));
    await tester.pumpWidget(_wrap(const BlePage()));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('已缓存设备'), findsOneWidget);
    expect(find.text('TSL9-A1B2'), findsOneWidget);
    expect(find.text('上次使用'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
