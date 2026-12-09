// UI 截图生成（golden）：渲染 R1al 各页面到 PNG，供界面审查
// 运行：flutter test --update-goldens test/ui_golden_test.dart
// 说明：BLE 插件在测试环境不可用，页面以“未连接”/模拟注入状态渲染；
//      中文字体用系统 Noto Sans CJK（避免 Ahem 方块）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:real_tsl/app.dart';
import 'package:real_tsl/core/theme.dart';
import 'package:real_tsl/pages/debug_page.dart';
import 'package:real_tsl/pages/d933_page.dart';
import 'package:real_tsl/pages/ble_page.dart';
import 'package:real_tsl/pages/battery_page.dart';
import 'package:real_tsl/pages/shortcut_page.dart';
import 'package:real_tsl/pages/home_page.dart';
import 'package:real_tsl/pages/more_page.dart';
import 'package:real_tsl/pages/settings_page.dart';
import 'package:real_tsl/pages/parameter_page.dart';
import 'package:real_tsl/pages/tpms_page.dart';
import 'package:real_tsl/pages/module_switch_page.dart';
import 'package:real_tsl/pages/rgb_page.dart';
import 'package:real_tsl/pages/blebtn_page.dart';
import 'package:real_tsl/pages/vehicle_state_page.dart';
import 'package:real_tsl/pages/blehost_page.dart';
import 'package:real_tsl/pages/backup_page.dart';
import 'package:real_tsl/pages/vehicle_control_page.dart';
import 'package:real_tsl/pages/ap_settings_page.dart';
import 'package:real_tsl/pages/device_cmd_page.dart';
import 'package:real_tsl/pages/gauge_menu_page.dart';
import 'package:real_tsl/pages/scene_page.dart';
import 'package:real_tsl/pages/seatbelt_probe_page.dart';
import 'package:real_tsl/pages/maintenance_page.dart';
import 'package:real_tsl/pages/gauge_page.dart';
import 'package:real_tsl/core/proto/gauge_state.dart';

Future<void> _loadCjkFont() async {
  const dir = '/usr/share/fonts/opentype/noto';
  final loader = FontLoader('NotoSansCJK');
  for (final f in [
    'NotoSansCJK-Regular.ttc',
    'NotoSansCJK-Medium.ttc',
    'NotoSansCJK-Bold.ttc'
  ]) {
    final bytes = await File('$dir/$f').readAsBytes();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}

// golden 测试环境默认不加载 MaterialIcons/Roboto，图标与部分按钮文字会变方块，
// 显式从 Flutter SDK 加载。
Future<void> _loadMaterialFonts() async {
  const dir =
      '/home/user/Doubao/chats/38447940771694594/tools/flutter/bin/cache/artifacts/material_fonts';
  final icons = await File('$dir/MaterialIcons-Regular.otf').readAsBytes();
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(icons))))
      .load();
  // Roboto 全字重注册到同一 family，保证 w400/w500/w700 均可用
  final roboto = FontLoader('Roboto');
  for (final f in [
    'Roboto-Regular.ttf',
    'Roboto-Medium.ttf',
    'Roboto-Bold.ttf'
  ]) {
    final bytes = await File('$dir/$f').readAsBytes();
    roboto.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await roboto.load();
}

/// 仪表盘顶部图标：小程序 iconfont 转出的 TslIcons（见 assets/fonts/tsl_icons.ttf）。
Future<void> _loadGaugeIconFont() async {
  final bytes = await File('assets/fonts/tsl_icons.ttf').readAsBytes();
  await (FontLoader('TslIcons')
        ..addFont(Future.value(ByteData.sublistView(bytes))))
      .load();
}

Widget _wrap(Widget child) {
  // 测试环境缺 Roboto Medium/Bold 等系统字体：给 M3 按钮类强制指定 CJK 字体，
  // 避免 FilledButton/TonalButton 的 label 在沙箱中回退为方块（真机不受影响）
  final theme = R1Theme.light(fontFamily: 'NotoSansCJK');
  final btn = ButtonStyle(
    textStyle: WidgetStatePropertyAll(const TextStyle(
        fontFamily: 'NotoSansCJK', fontWeight: FontWeight.w500)),
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme.copyWith(
      filledButtonTheme: FilledButtonThemeData(style: btn),
    ),
    home: Scaffold(body: child),
  );
}

/// 深色模式包裹器（仪表盘深色适配验证）
Widget _wrapDark(Widget child) {
  final theme = R1Theme.dark(fontFamily: 'NotoSansCJK');
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    home: Scaffold(body: child),
  );
}

/// 测试收尾：卸载页面并推进时间，清掉页面遗留的一次性 Timer
Future<void> _settle(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 6));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await _loadCjkFont();
    await _loadMaterialFonts();
    await _loadGaugeIconFont();
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('首页 · 未连接（扫描面板）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const HomePage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(HomePage),
        matchesGoldenFile('goldens/01_home_disconnected.png'));
    await _settle(tester);
  });

  testWidgets('首页 · 已连接（控制面板）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 1900));
    // 先以未连接渲染（initState 不会触插件 queryInfo），再注入连接状态触发重建
    await tester.pumpWidget(_wrap(const HomePage()));
    await tester.pump(const Duration(milliseconds: 50));
    ble.ble.connected.value = true;
    ble.ble.authenticated.value = true; // 已连接=密码认证通过
    ble.ble.deviceAddress.value = 'E0:4E:7A:1C:69:29';
    // 模拟 0xA0 设备信息帧：24B（hw[0]=1, 电量[3], uid 4..18, on[19]…）
    final info = Uint8List.fromList([
      1, 0, 0, 80, // hw_ver=1, esp=0, 电量 80
      0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC,
      0xDD, 0xEE, // uid 14B
      1, 0, 0, 0, // on=1, 计数, …
      1, 2, 3, 4,
    ]);
    ble.setDeviceInfo(info);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(HomePage),
        matchesGoldenFile('goldens/02_home_connected.png'));
    // 先卸载页面，取消 BMS 轮询定时器，再复位连接状态
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    ble.ble.connected.value = false;
    await _settle(tester);
  });

  testWidgets('D933 面板（保留代码，暂不挂入口）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const D933Page()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(D933Page), matchesGoldenFile('goldens/03_d933.png'));
    await _settle(tester);
  });

  testWidgets('蓝牙页（未连接扫描）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const BlePage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(BlePage), matchesGoldenFile('goldens/19_ble.png'));
    await _settle(tester);
  });

  testWidgets('控制页（官方 UI）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const SettingsPage()));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(SettingsPage),
        matchesGoldenFile('goldens/04_settings.png'));
    await _settle(tester);
  });

  testWidgets('调试页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    // 模拟已连接进入：监听开关默认关闭，不应自动收业务回包
    ble.ble.connected.value = true;
    await tester.pumpWidget(_wrap(const DebugPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(DebugPage), matchesGoldenFile('goldens/05_debug.png'));
    ble.ble.connected.value = false;
    await _settle(tester);
  });

  testWidgets('更多页（设备信息+入口）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const MorePage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(MorePage), matchesGoldenFile('goldens/06_more.png'));
    await _settle(tester);
  });

  testWidgets('OTA 固件刷写页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const OtaPage()));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(OtaPage), matchesGoldenFile('goldens/07_ota.png'));
    await _settle(tester);
  });

  testWidgets('根页面 · 蓝牙 tab', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const RootPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('蓝牙'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(RootPage), matchesGoldenFile('goldens/08_root_ble.png'));
    await _settle(tester);
  });

  testWidgets('根页面 · 我的 tab', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const RootPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('我的'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(RootPage), matchesGoldenFile('goldens/09_root_more.png'));
    await _settle(tester);
  });

  testWidgets('快捷指令页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const ShortcutPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(ShortcutPage),
        matchesGoldenFile('goldens/10_shortcut.png'));
    await _settle(tester);
  });

  testWidgets('电池状态页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const BatteryPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(BatteryPage), matchesGoldenFile('goldens/11_battery.png'));
    await _settle(tester);
  });

  testWidgets('模块开关页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const ModuleSwitchPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(ModuleSwitchPage),
        matchesGoldenFile('goldens/13_module_switch.png'));
    await _settle(tester);
  });

  testWidgets('氛围灯页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const RgbPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(RgbPage), matchesGoldenFile('goldens/14_rgb.png'));
    await _settle(tester);
  });

  testWidgets('蓝牙按钮页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const BleBtnPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(BleBtnPage), matchesGoldenFile('goldens/15_blebtn.png'));
    await _settle(tester);
  });

  testWidgets('车辆状态页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const VehicleStatePage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(VehicleStatePage),
        matchesGoldenFile('goldens/16_vehicle_state.png'));
    await _settle(tester);
  });

  testWidgets('BLE 按钮管理页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const BleHostPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(BleHostPage), matchesGoldenFile('goldens/17_blehost.png'));
    await _settle(tester);
  });

  testWidgets('备份/恢复页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const BackupPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(BackupPage), matchesGoldenFile('goldens/18_backup.png'));
    await _settle(tester);
  });

  testWidgets('车辆控制页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 1900));
    await tester.pumpWidget(_wrap(const VehicleControlPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(VehicleControlPage),
        matchesGoldenFile('goldens/20_vehicle_control.png'));
    await _settle(tester);
  });

  testWidgets('AP 设置页（未连接）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 2900));
    await tester.pumpWidget(_wrap(const ApSettingsPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(ApSettingsPage),
        matchesGoldenFile('goldens/21_assist.png'));
    await _settle(tester);
  });

  testWidgets('参数配置页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 1900));
    await tester.pumpWidget(_wrap(const ParameterPage()));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(ParameterPage),
        matchesGoldenFile('goldens/22_parameter.png'));
    await _settle(tester);
  });

  testWidgets('TPMS 页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 1200));
    await tester.pumpWidget(_wrap(const TpmsPage()));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(TpmsPage), matchesGoldenFile('goldens/23_tpms.png'));
    await _settle(tester);
  });

  testWidgets('设备管理指令页（参数配置）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 1200));
    await tester.pumpWidget(_wrap(const DeviceCmdPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(DeviceCmdPage),
        matchesGoldenFile('goldens/24_device_cmd.png'));
    await _settle(tester);
  });

  testWidgets('设备查询输入弹窗（联网查询）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const DeviceCmdPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('设备查询'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
    await expectLater(find.byType(Overlay).first,
        matchesGoldenFile('goldens/41_device_query.png'));
    await tester.tap(find.text('取消'));
    await tester.pump(const Duration(milliseconds: 300));
    await _settle(tester);
  });

  testWidgets('激活设备弹窗（V1 实际渲染）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    ble.ble.connected.value = true;
    ble.ble.authenticated.value = true;
    ble.ble.deviceAddress.value = 'E0:4E:7A:1C:69:29';
    final info = Uint8List.fromList([
      1,
      0,
      0,
      80,
      0x6C,
      0x54,
      0x4D,
      0x28,
      0x39,
      0xE3,
      0x39,
      0xE3,
      0x6C,
      0x83,
      0x75,
      0x50,
      0x6C,
      0x54,
      1,
      0,
      0,
      0,
      1,
      2,
      3,
      4,
    ]);
    ble.setDeviceInfo(info);
    await tester.pumpWidget(_wrap(const DeviceCmdPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('激活模块'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
    await expectLater(find.byType(Overlay).first,
        matchesGoldenFile('goldens/26_activation_dialog.png'));
    // 关闭弹窗，避免残留路由影响后续用例
    await tester.tap(find.text('取消'));
    await tester.pump(const Duration(milliseconds: 300));
    ble.ble.connected.value = false;
    ble.ble.authenticated.value = false;
    await _settle(tester);
  });

  testWidgets('仪表设置页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 2100));
    await tester.pumpWidget(_wrap(const GaugeMenuPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(GaugeMenuPage),
        matchesGoldenFile('goldens/25_gauge_menu.png'));
    await _settle(tester);
  });

  testWidgets('场景开关页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const ScenePage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(ScenePage), matchesGoldenFile('goldens/26_scene.png'));
    await _settle(tester);
  });

  testWidgets('安全带采集实验页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const SeatbeltProbePage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(SeatbeltProbePage),
        matchesGoldenFile('goldens/27_seatbelt_probe.png'));
    await _settle(tester);
  });

  testWidgets('调试与维护页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    await tester.pumpWidget(_wrap(const MaintenancePage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(MaintenancePage),
        matchesGoldenFile('goldens/28_maintenance.png'));
    await _settle(tester);
  });

  testWidgets('仪表盘页（横屏，模拟数据）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    // 模拟 GaugeState：速度 85 / D 挡 / 转向 / 车门 / 功率 / 胎压 / 空调 / 续航
    final g = GaugeState()
      ..speed = '85'
      ..speedRaw = 85
      ..speedType = true
      ..gear = 4
      ..gearLabel = 'D'
      ..turn = 1
      ..turnLabel = '左转'
      ..turnLeftActive = true
      ..autoPilot = 2
      ..autoPilotLabel = 'AP'
      ..light = 5
      ..batteryPercent = '71%'
      ..odometer = '168.3 km'
      ..pressures = ['2.4', '2.4', '2.3', '2.4']
      ..brakeTemp = [30, 28, 27, 26]
      ..frontKw = 32
      ..rearKw = 48
      ..totalKw = 80
      ..evapWatts = 250
      ..hvacBlowerRpm = 1200
      ..cabinTemp = '26.8℃'
      ..ambient = '25.5℃'
      ..cellVoltage = '3.82 V'
      ..remainRange = '285 km'
      ..batteryTemp = '30.0℃'
      ..speedLimit = 0
      ..hasFullFrame = true
      ..doors = [
        (name: '左前门', open: true),
        (name: '右前门', open: false),
        (name: '左后门', open: false),
        (name: '右后门', open: false),
      ];
    ble.ble.connected.value = true;
    ble.ble.lastGauge = g;
    await tester
        .pumpWidget(_wrap(GaugePage(clock: DateTime(2026, 10, 28, 17, 1))));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(GaugePage), matchesGoldenFile('goldens/29_gauge.png'));
    ble.ble.connected.value = false;
    await _settle(tester);
  });

  testWidgets('仪表盘 · 左右转向箭头（官方样式）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    final g = GaugeState()
      ..speed = '85'
      ..speedRaw = 85
      ..speedType = true
      ..gear = 4
      ..gearLabel = 'D'
      ..turn = 3
      ..turnLabel = '双闪'
      ..turnLeftActive = true
      ..turnRightActive = true
      ..autoPilot = 2
      ..autoPilotLabel = 'AP'
      ..light = 5
      ..batteryPercent = '71%'
      ..odometer = '168.3 km'
      ..pressures = ['2.4', '2.4', '2.3', '2.4']
      ..brakeTemp = [30, 28, 27, 26]
      ..frontKw = 32
      ..rearKw = 48
      ..totalKw = 80
      ..evapWatts = 250
      ..hvacBlowerRpm = 1200
      ..cabinTemp = '26.8℃'
      ..ambient = '25.5℃'
      ..cellVoltage = '3.82 V'
      ..remainRange = '285 km'
      ..batteryTemp = '30.0℃'
      ..speedLimit = 0
      ..hasFullFrame = true;
    ble.ble.connected.value = true;
    ble.ble.lastGauge = g;
    await tester
        .pumpWidget(_wrap(GaugePage(clock: DateTime(2026, 10, 28, 17, 1))));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(GaugePage),
        matchesGoldenFile('goldens/39_gauge_turn_both.png'));
    ble.ble.connected.value = false;
    await _settle(tester);
  });

  testWidgets('仪表盘 · 左右转向箭头（手机横屏 852×393）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(852, 393));
    final g = GaugeState()
      ..speed = '85'
      ..speedRaw = 85
      ..speedType = true
      ..gear = 4
      ..gearLabel = 'D'
      ..turn = 3
      ..turnLabel = '双闪'
      ..turnLeftActive = true
      ..turnRightActive = true
      ..autoPilot = 2
      ..autoPilotLabel = 'AP'
      ..light = 5
      ..batteryPercent = '71%'
      ..odometer = '168.3 km'
      ..pressures = ['2.4', '2.4', '2.3', '2.4']
      ..brakeTemp = [30, 28, 27, 26]
      ..frontKw = 32
      ..rearKw = 48
      ..totalKw = 80
      ..evapWatts = 250
      ..hvacBlowerRpm = 1200
      ..cabinTemp = '26.8℃'
      ..ambient = '25.5℃'
      ..cellVoltage = '3.82 V'
      ..remainRange = '285 km'
      ..batteryTemp = '30.0℃'
      ..speedLimit = 0
      ..hasFullFrame = true;
    ble.ble.connected.value = true;
    ble.ble.lastGauge = g;
    await tester
        .pumpWidget(_wrap(GaugePage(clock: DateTime(2026, 10, 28, 17, 1))));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(find.byType(GaugePage),
        matchesGoldenFile('goldens/40_gauge_turn_phone.png'));
    ble.ble.connected.value = false;
    await _settle(tester);
  });

  testWidgets('仪表盘页深色模式（横屏）', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    final g = GaugeState()
      ..speed = '85'
      ..speedRaw = 85
      ..speedType = true
      ..gear = 4
      ..gearLabel = 'D'
      ..turn = 1
      ..turnLabel = '左转'
      ..autoPilot = 2
      ..light = 39
      ..battHeat = 2
      ..batteryPercent = '71%'
      ..odometer = '168.3 km'
      ..pressures = ['2.4', '2.4', '2.3', '2.4']
      ..brakeTemp = [30, 28, 27, 26]
      ..frontKw = 32
      ..rearKw = 48
      ..evapWatts = 250
      ..hvacBlowerRpm = 1200
      ..cabinTemp = '26.8℃'
      ..ambient = '25.5℃'
      ..cellVoltage = '3.82 V'
      ..remainRange = '285 km'
      ..batteryTemp = '30.0℃'
      ..hasFullFrame = true;
    ble.ble.connected.value = true;
    ble.ble.lastGauge = g;
    await tester
        .pumpWidget(_wrapDark(GaugePage(clock: DateTime(2026, 10, 28, 17, 1))));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
        find.byType(GaugePage), matchesGoldenFile('goldens/30_gauge_dark.png'));
    ble.ble.connected.value = false;
    await _settle(tester);
  });

  testWidgets('仪表盘 · 刹车与盲区四态', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    GaugeState demo({int light = 5, List<int> blindSpot = const [0, 0]}) =>
        GaugeState()
          ..speed = '85'
          ..speedRaw = 85
          ..speedType = true
          ..gear = 4
          ..gearLabel = 'D'
          ..turn = 1
          ..turnLabel = '左转'
          ..autoPilot = 2
          ..light = light
          ..blindSpot = blindSpot
          ..batteryPercent = '71%'
          ..odometer = '168.3 km'
          ..pressures = ['2.4', '2.4', '2.3', '2.4']
          ..brakeTemp = [30, 28, 27, 26]
          ..frontKw = 32
          ..rearKw = 48
          ..evapWatts = 250
          ..hvacBlowerRpm = 1200
          ..cabinTemp = '26.8℃'
          ..ambient = '25.5℃'
          ..cellVoltage = '3.82 V'
          ..remainRange = '285 km'
          ..batteryTemp = '30.0℃'
          ..hasFullFrame = true;

    Future<void> shot(String name,
        {required int light, required List<int> blindSpot}) async {
      ble.ble.connected.value = true;
      ble.ble.lastGauge = demo(light: light, blindSpot: blindSpot);
      await tester
          .pumpWidget(_wrap(GaugePage(clock: DateTime(2026, 10, 28, 17, 1))));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 1));
      // 盲区呼吸在 2s 处为最亮相位，便于实例图看清边缘渐变。
      await tester.pump(const Duration(milliseconds: 700));
      await expectLater(
          find.byType(GaugePage), matchesGoldenFile('goldens/$name.png'));
      ble.ble.connected.value = false;
      await _settle(tester);
    }

    await shot('31_gauge_no_brake_no_blind', light: 5, blindSpot: [0, 0]);
    await shot('32_gauge_brake_no_blind', light: 37, blindSpot: [0, 0]);
    await shot('33_gauge_no_brake_blind', light: 5, blindSpot: [2, 3]);
    await shot('34_gauge_brake_blind', light: 37, blindSpot: [2, 3]);
  });

  testWidgets('仪表盘 · 盲区慢中快与刹车图例', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    GaugeState demo({int light = 5, List<int> blindSpot = const [0, 0]}) =>
        GaugeState()
          ..speed = '85'
          ..speedRaw = 85
          ..speedType = true
          ..gear = 4
          ..gearLabel = 'D'
          ..turn = 1
          ..turnLabel = '左转'
          ..autoPilot = 2
          ..light = light
          ..blindSpot = blindSpot
          ..batteryPercent = '71%'
          ..odometer = '168.3 km'
          ..pressures = ['2.4', '2.4', '2.3', '2.4']
          ..brakeTemp = [30, 28, 27, 26]
          ..frontKw = 32
          ..rearKw = 48
          ..evapWatts = 250
          ..hvacBlowerRpm = 1200
          ..cabinTemp = '26.8℃'
          ..ambient = '25.5℃'
          ..cellVoltage = '3.82 V'
          ..remainRange = '285 km'
          ..batteryTemp = '30.0℃'
          ..hasFullFrame = true;

    Future<void> shot(String name,
        {required int light, required List<int> blindSpot}) async {
      ble.ble.connected.value = true;
      ble.ble.lastGauge = demo(light: light, blindSpot: blindSpot);
      await tester
          .pumpWidget(_wrap(GaugePage(clock: DateTime(2026, 10, 28, 17, 1))));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 700));
      await expectLater(
          find.byType(GaugePage), matchesGoldenFile('goldens/$name.png'));
      ble.ble.connected.value = false;
      await _settle(tester);
    }

    await shot('35_gauge_blind_near', light: 5, blindSpot: [1, 0]);
    await shot('36_gauge_blind_mid', light: 5, blindSpot: [2, 0]);
    await shot('37_gauge_blind_danger', light: 5, blindSpot: [3, 0]);
    await shot('38_gauge_brake_blind_danger', light: 37, blindSpot: [3, 0]);
  });
}
