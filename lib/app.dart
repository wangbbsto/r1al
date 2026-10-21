import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import 'core/ble/ble_controller.dart';
import 'pages/home_page.dart';
import 'pages/d933_page.dart';
import 'pages/settings_page.dart';
import 'pages/debug_page.dart';
import 'pages/more_page.dart';

/// 全局 BLE 控制器单例
final ble = BleController();

class RealApp extends StatelessWidget {
  const RealApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'R1al',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2563EB),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFF0F1117),
      ),
      home: const RootPage(),
    );
  }
}

class RootPage extends StatefulWidget {
  const RootPage({super.key});

  @override
  State<RootPage> createState() => _RootPageState();
}

class _RootPageState extends State<RootPage> {
  int _tab = 0;

  static const _tabs = [
    (label: '首页', icon: Icons.home_outlined, active: Icons.home),
    (label: 'D933', icon: Icons.toggle_on_outlined, active: Icons.toggle_on),
    (label: '设置', icon: Icons.settings_outlined, active: Icons.settings),
    (label: '调试', icon: Icons.bug_report_outlined, active: Icons.bug_report),
    (label: '更多', icon: Icons.more_horiz, active: Icons.more_horiz),
  ];

  @override
  void initState() {
    super.initState();
    _requestBlePermissions();
    // 全局监听：固件发 0xFE/0xFF 请求蓝牙密码
    ble.ble.rxFrames.listen(_onFrame);
  }

  /// 请求 BLE 运行时权限（仅 Android 12+；iOS 由 CoreBluetooth 系统弹窗处理）
  Future<void> _requestBlePermissions() async {
    if (!Platform.isAndroid) return;
    if (await Permission.bluetoothScan.isGranted &&
        await Permission.bluetoothConnect.isGranted) {
      return;
    }
    await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      if (await Permission.location.status.isDenied) Permission.location,
    ].request();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == 0xFE || f.type == 0xFF) {
      _promptBleKey();
    }
  }

  Future<void> _promptBleKey() async {
    if (!mounted) return;
    final controller = TextEditingController();
    final saved = await ble.getSavedKey();
    if (saved != null && saved.isNotEmpty) {
      await ble.sendBleKey(saved);
      return;
    }
    if (!mounted) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('蓝牙密码'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          maxLength: 4,
          decoration: const InputDecoration(hintText: '默认 1234，4 位'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              final code = controller.text.trim();
              if (code.length != 4) return;
              await ble.sendBleKey(code);
              await ble.saveKey(code);
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pages = const [
      HomePage(),
      D933Page(),
      SettingsPage(),
      DebugPage(),
      MorePage(),
    ];
    return Scaffold(
      body: IndexedStack(index: _tab, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: [
          for (final t in _tabs)
            NavigationDestination(
              icon: Icon(t.icon),
              selectedIcon: Icon(t.active),
              label: t.label,
            ),
        ],
      ),
    );
  }
}
