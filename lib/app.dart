import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import 'core/app_theme.dart';
import 'core/ble/ble_controller.dart';
import 'core/ble/ble_service.dart';
import 'core/flavor.dart';
import 'core/license.dart';
import 'core/proto/activation.dart';
import 'core/proto/forceboot.dart';
import 'core/proto/ota.dart';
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
  bool _actChecked = false;
  DateTime? _lastPwdAutoAt; // 自动用缓存密码验证的节流时间
  String _actPromptedAddr = ''; // 已弹过「未激活」的设备，防重连后重复弹

  /// 连接状态变化：每次连接重置一次性检查标记，连上 4s 后自检激活状态
  void _onConnChanged() {
    if (!mounted) return;
    _actChecked = false;
    if (!ble.ble.connected.value) return;
    Future<void>.delayed(const Duration(seconds: 4), () {
      if (!mounted || !ble.ble.connected.value) return;
      unawaited(_checkActivation());
    });
    // 7s 仍未认证（典型：模块恢复出厂后旧密码失效）→ 主动弹密码框，
    // 不让页面永远停在「等待密码验证」
    Future<void>.delayed(const Duration(seconds: 7), () {
      if (!mounted || !ble.ble.connected.value) return;
      if (ble.ble.authenticated.value) return;
      unawaited(_maybePromptPassword());
    });
  }

  /// 连上后自检模块激活状态：02 = 未激活 → 询问是否立即激活
  Future<void> _checkActivation() async {
    if (_actChecked || !mounted || !ble.ble.connected.value) return;
    // 刷写/强制升级模式期间绝不能插 0xAF 帧
    if (otaActive.value || ForceBoot.isModeActive()) return;
    _actChecked = true;
    final uid = ble.ble.uid;
    if (uid == null || uid.length < 12) {
      _actChecked = false;
      return;
    }
    final st = await ble.ble.probeActivation();
    if (!mounted) return;
    if (st == null) {
      _actChecked = false; // 无响应（模块忙/OTA），下次连接再试
      return;
    }
    if (st != 2) return; // 0/1 = 已激活或母版，不打扰
    final addr = ble.ble.deviceAddress.value;
    if (_actPromptedAddr == addr) return; // 同一设备本轮只提示一次
    _actPromptedAddr = addr;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('模块未激活'),
        content: const Text('检测到当前模块尚未激活，激活后才能正常读写参数。\n是否立即激活？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('稍后'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('立即激活'),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    final code = await _runActivation(uid);
    if (!mounted) return;
    if (code == 1) {
      _actPromptedAddr = '';
      R1Toast.show(context, '模块已激活');
      unawaited(ble.ble.queryInfo());
    } else if (code == 2) {
      R1Toast.show(context, '激活未成功：模块仍未激活', ok: false);
    } else {
      R1Toast.show(context, '激活失败，请到「模块管理 → 激活设备」手动激活',
          ok: false);
    }
  }

  /// 官方候选链：UID 12 位移各算一码，逐帧尝试，命中即停
  Future<int> _runActivation(List<int> uid) async {
    final probe = await ble.ble.sendActivation(const [0xFF, 0xFF],
        wait: const Duration(milliseconds: 2000));
    if (probe == 1) return 1; // 恒放行母版
    final base = uid.take(12).toList();
    final cands = <int>[];
    for (var sh = 0; sh < 12; sh++) {
      cands.add(uidToKey(List<int>.generate(12, (i) => base[(i + sh) % 12])));
    }
    var saw02 = false;
    var sawAny = false;
    for (final k in cands) {
      final r = await ble.ble.sendActivation([(k >> 8) & 0xFF, k & 0xFF]);
      if (r == 1) return 1;
      if (r == 0) sawAny = true;
      if (r == 2) {
        saw02 = true;
        sawAny = true;
      }
    }
    return saw02 ? 2 : (sawAny ? 0 : 255);
  }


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
    ble.ble.connected.addListener(_onConnChanged);
  }

  @override
  void dispose() {
    _vinGuard?.cancel();
    _authSub?.cancel();
    ble.ble.connected.removeListener(_onConnChanged);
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
        // 强制升级模式（TSL-BOOT 广播）依赖的独立运行时权限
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
    if (otaActive.value || ForceBoot.isModeActive()) return;
    final saved = await BleService.loadPassword();
    if (saved.isNotEmpty) {
      // 有缓存密码也不再直接跳过：先自动验证一次，失败（模块被重置/改密）
      // 继续走下面的弹框，让用户重新输入。
      // verifyPassword 会断开重连，用 40s 节流防止反复握手。
      final now = DateTime.now();
      if (_lastPwdAutoAt != null &&
          now.difference(_lastPwdAutoAt!) < const Duration(seconds: 40)) {
        return;
      }
      _lastPwdAutoAt = now;
      final r = await ble.ble.verifyPassword(saved);
      if (!mounted) return;
      if (r == 1) return;
    }
    _prompting = true;
    final controller = TextEditingController();
    if (saved.isNotEmpty) controller.text = saved;
    final code = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('蓝牙密码'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.text,
          maxLength: 4,
          decoration: const InputDecoration(hintText: '4 位模块密码（模块重置后默认 1234）'),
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
