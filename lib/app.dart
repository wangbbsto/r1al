import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import 'core/app_theme.dart';
import 'core/ble/ble_controller.dart';
import 'core/ble/ble_service.dart';
import 'core/flavor.dart';
import 'core/license.dart';
import 'core/theme.dart';
import 'core/ui.dart';
import 'pages/home_page.dart';
import 'pages/ble_page.dart';
import 'pages/lock_page.dart';
import 'pages/settings_page.dart';
import 'pages/more_page.dart';
import 'pages/tsl_control_page.dart';

/// 全局 BLE 控制器单例
final ble = BleController();

/// 根 tab 索引（供页面间跳转，如首页未连接引导 → 蓝牙页）
final ValueNotifier<int> rootTab = ValueNotifier(0);

/// 控制页 D933 展开请求（首页/我的页「高级功能」跳转用）
final ValueNotifier<bool> ctrlD933Expand = ValueNotifier(false);

class RealApp extends StatelessWidget {
  const RealApp({super.key});

  @override
  Widget build(BuildContext context) {
    // 深色状态变化 → 切换全局调色板 + ThemeMode
    return ValueListenableBuilder<bool>(
      valueListenable: AppTheme.isDark,
      builder: (_, dark, __) {
        R1Theme.applyDark(dark);
        // 字体缩放变化 → 整体 textScaler
        return ValueListenableBuilder<double>(
          valueListenable: AppTheme.fontScale,
          builder: (_, scale, __) => MaterialApp(
            title: kAppName,
            debugShowCheckedModeBanner: false,
            theme: R1Theme.light(),
            darkTheme: R1Theme.dark(),
            themeMode: dark ? ThemeMode.dark : ThemeMode.light,
            builder: (ctx, child) {
              final mq = MediaQuery.of(ctx);
              return MediaQuery(
                data: mq.copyWith(textScaler: TextScaler.linear(scale)),
                child: child ?? const SizedBox.shrink(),
              );
            },
            // 切换主题时强制重建整棵页面树，让页面里读取的 R1Theme 颜色立即生效
            home: RootPage(key: ValueKey(dark ? 'dark' : 'light')),
          ),
        );
      },
    );
  }
}

class RootPage extends StatefulWidget {
  const RootPage({super.key});

  @override
  State<RootPage> createState() => _RootPageState();
}

class _RootPageState extends State<RootPage> {
  static const _tabs = [
    (label: '首页', icon: Icons.home_outlined, active: Icons.home),
    (label: '蓝牙', icon: Icons.bluetooth_outlined, active: Icons.bluetooth),
    (label: '控制', icon: Icons.tune_outlined, active: Icons.tune),
    (label: '我的', icon: Icons.person_outline, active: Icons.person),
  ];

  StreamSubscription<int>? _authSub;
  Timer? _vinGuard;
  String _lastGuardVin = '';

  /// 已解锁状态下比对当前设备识别码，变了就重新上锁
  Future<void> _guardVin() async {
    if (kNoPwd) return;
    if (!License.unlocked) return;
    final vin = License.vinFromConfig(ble.ble.configBytes);
    if (vin.isEmpty || vin == _lastGuardVin) return;
    _lastGuardVin = vin;
    final id = License.idCode(vin, ble.ble.uid);
    if (id.isEmpty) return;
    if (!await License.isForeign(id)) return;
    await License.relock();
    License.unlocked = false;
    if (!mounted) return;
    setState(() {});
    R1Toast.show(context, '检测到设备变更，请重新解锁', ok: false);
  }
  bool _prompting = false;

  @override
  void initState() {
    super.initState();
    rootTab.addListener(_onTabChange);
    _requestBlePermissions();
    // 启动即自动扫描并连接已缓存模块（按最近使用顺序，优先自动握手）
    unawaited(_autoConnectOnStart());
    // Lite / Tsl控制：解锁后盯着设备识别码，换设备就退回验证页
    if (kLite || kControl) {
      _vinGuard = Timer.periodic(
          const Duration(milliseconds: 800), (_) => _guardVin());
    }
    // 全局监听 0xA8 认证状态：254/255 = 模块要求密码（官方 handleBleKeyResponse）
    _authSub = ble.ble.authEvents.listen(_onAuthEvent);
  }

  @override
  void dispose() {
    _vinGuard?.cancel();
    _authSub?.cancel();
    rootTab.removeListener(_onTabChange);
    super.dispose();
  }

  void _onTabChange() {
    if (mounted) setState(() {});
  }

  Future<void> _autoConnectOnStart() async {
    // 等首帧渲染完成即可开工（旧值 900ms 纯等待，v1.78 缩到 450ms）；
    // ensureReady 自带 15s 缓存，重复调用不会再次花时间查适配器状态。
    await Future<void>.delayed(const Duration(milliseconds: 450));
    if (!mounted || ble.ble.isConnected) return;
    try {
      await ble.ble.ensureReady();
      final ok = await ble.ble.autoConnect();
      if (ok && mounted) {
        R1Toast.show(context, '已自动连接缓存设备');
      }
    } catch (_) {
      // 无权限 / 蓝牙关闭：静默，用户可到蓝牙页手动扫描
    }
  }

  /// 请求 BLE 运行时权限（仅 Android 12+；iOS 由 CoreBluetooth 系统弹窗处理）
  Future<void> _requestBlePermissions() async {
    if (!Platform.isAndroid) return;
    try {
      if (await Permission.bluetoothScan.isGranted &&
          await Permission.bluetoothConnect.isGranted &&
          await Permission.bluetoothAdvertise.isGranted) {
        return;
      }
      await [
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        // 强制升级模式（FFKJ-BOOT 广播）依赖的独立运行时权限
        Permission.bluetoothAdvertise,
        if (await Permission.location.status.isDenied) Permission.location,
      ].request();
    } catch (_) {
      // 权限请求异常不阻塞启动
    }
  }

  void _onAuthEvent(int status) {
    if (!mounted) return;
    if (status == 1) {
      _prompting = false;
      return;
    }
    if (status == 0) return; // 密码错误：由蓝牙页决定是否重试
    // status == 254 / 255 → 模块要求密码
    if (rootTab.value == 1) return; // 蓝牙页有自己的密码流程，避免双弹窗
    _maybePromptPassword();
  }

  Future<void> _maybePromptPassword() async {
    if (_prompting || !mounted) return;
    if (await BleService.hasSavedPassword()) return;
    if (!mounted) return;
    _prompting = true;
    final controller = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('蓝牙密码'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.text,
          maxLength: 4,
          decoration: const InputDecoration(hintText: '4 位模块密码（字母或数字）'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final v = controller.text.trim();
              if (v.length == 4) Navigator.pop(ctx, v);
            },
            child: const Text('验证'),
          ),
        ],
      ),
    );
    _prompting = false;
    if (code == null) return;
    final r = await ble.ble.verifyPassword(code);
    if (!mounted) return;
    R1Toast.show(
      context,
      r == 1
          ? '蓝牙密码正确'
          : r == 0
              ? '蓝牙密码错误'
              : '未收到模块确认，请到「蓝牙」页重试',
      ok: r == 1,
    );
    // Tsl控制：密码错误 → 重新弹出输入
    if (r != 1 && kControl) {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (mounted) _maybePromptPassword();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Lite / Tsl控制：未通过启动验证前只能看到蓝牙选择 + 识别码 + 密码页
    if ((kLite || kControl) && !kNoPwd && !License.unlocked) {
      return LockPage(onUnlocked: () => setState(() {}));
    }
    if (kControl) return const TslControlPage();
    const pages = [
      HomePage(),
      BlePage(),
      SettingsPage(),
      MorePage(),
    ];
    return Scaffold(
      backgroundColor: R1Theme.bg,
      body: IndexedStack(index: rootTab.value, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: rootTab.value,
        onDestinationSelected: (i) => rootTab.value = i,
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
