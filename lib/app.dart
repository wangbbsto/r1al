import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import 'core/app_theme.dart';
import 'core/auth_dialog_gate.dart';
import 'core/ble/ble_controller.dart';
import 'core/ble/ble_service.dart';
import 'core/diag_log.dart';
import 'core/flavor.dart';
import 'core/license.dart';
import 'core/proto/activation.dart';
import 'core/proto/forceboot.dart';
import 'core/proto/ota.dart' show otaActive;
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

/// 全局路由观察：首页用它感知「从任意页面返回」，做可见性补拉。
final RouteObserver<ModalRoute<void>> routeObserver =
    RouteObserver<ModalRoute<void>>();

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
            navigatorObservers: [routeObserver],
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

enum _AppActivationResult { success, already, badCode, notActive, noResponse }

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
  bool _actPrompting = false;
  final Map<String, DateTime> _lastPwdAutoAtByDevice =
      <String, DateTime>{}; // 自动用缓存密码验证的节流时间
  DateTime? _lastActPromptAt; // 未激活弹窗节流（官方 3s）
  Timer? _pwdGrace; // 254/255 后给 0xAF=02 留出的优先窗口
  StreamSubscription<int>? _activationSub;
  bool _activating = false; // 本 App 已发出激活码，等待 0xAF 推送
  Timer? _actWatchdog;

  /// 0xAF 推送驱动：02 未激活弹提示；01/00 处理本 App 发起的激活结果。
  void _onActivateEvent(int st) {
    if (!mounted) return;
    if (otaActive.value || ForceBoot.isModeActive()) return;
    // 参数配置页自己发起并处理，避免双 toast
    if (AuthDialogGate.activationOwner == 'page') return;
    if (st == 2) {
      if (_activating) {
        _finishActivation(_AppActivationResult.notActive);
        return;
      }
      _maybePromptActivation();
      return;
    }
    if (!_activating) return;
    if (st == 1) {
      _finishActivation(_AppActivationResult.success);
    } else if (st == 0) {
      _finishActivation(_AppActivationResult.badCode);
    }
  }

  void _maybePromptActivation() {
    if (_actPrompting || AuthDialogGate.activationOpen) return;
    final now = DateTime.now();
    if (_lastActPromptAt != null &&
        now.difference(_lastActPromptAt!) < const Duration(seconds: 3)) {
      return;
    }
    _lastActPromptAt = now;
    unawaited(_promptActivation());
  }

  Future<void> _promptActivation() async {
    if (_actPrompting) return;
    _actPrompting = true;
    // 激活优先：若密码框正开着，先关掉它，避免两层弹窗叠加
    if (AuthDialogGate.passwordOpen) {
      Navigator.of(context, rootNavigator: true).pop();
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    AuthDialogGate.activationOpen = true;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('提示'),
        content: const Text('设备未激活\n\n是否现在激活？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('激活'),
          ),
        ],
      ),
    );
    AuthDialogGate.activationOpen = false;
    _actPrompting = false;
    if (go == true) {
      await _activateDevice();
    } else if (mounted && !ble.ble.authenticated.value) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      unawaited(_maybePromptPassword());
    }
  }

  /// 直接激活：不再弹「激活设备 / UID」二次窗口，点击「激活」即发码。
  Future<void> _activateDevice() async {
    final uid = ble.ble.uid;
    if (uid == null || uid.length < 12) {
      R1Toast.show(context, '未获取到有效设备 UID，请先连接模块', ok: false);
      return;
    }
    await _sendActivation(uidToKey(uid));
  }

  /// 对齐小程序：只发一帧 0xAF，不等回包；结果由 [BleService.activationEvents] 推送。
  Future<void> _sendActivation(int key) async {
    _activating = true;
    AuthDialogGate.activationOwner = 'app';
    _actWatchdog?.cancel();
    // UI 兜底：模块 6s 内没有任何 0xAF 时给一次无响应提示
    _actWatchdog = Timer(const Duration(seconds: 6), () {
      if (_activating) _finishActivation(_AppActivationResult.noResponse);
    });
    try {
      await ble.ble.sendActivationRaw([(key >> 8) & 0xFF, key & 0xFF]);
    } catch (_) {
      _finishActivation(_AppActivationResult.noResponse);
    }
  }

  void _finishActivation(_AppActivationResult r) {
    _activating = false;
    _actWatchdog?.cancel();
    _actWatchdog = null;
    if (AuthDialogGate.activationOwner == 'app') {
      AuthDialogGate.activationOwner = '';
    }
    if (!mounted) return;
    switch (r) {
      case _AppActivationResult.success:
        R1Toast.show(context, '激活成功');
        unawaited(_afterActivation());
      case _AppActivationResult.badCode:
        R1Toast.show(context, '激活失败：授权码错误', ok: false);
      case _AppActivationResult.notActive:
        R1Toast.show(context, '模块仍未激活', ok: false);
      case _AppActivationResult.noResponse:
        R1Toast.show(context, '未收到模块确认', ok: false);
      case _AppActivationResult.already:
        R1Toast.show(context, '模块已处于激活状态');
    }
  }

  /// 激活成功：发默认 1234 → 缓存 → 刷新设备信息（保留行为）。
  Future<void> _afterActivation() async {
    try {
      await ble.ble.bleKey('1234');
    } catch (_) {}
    await BleService.savePasswordFor(ble.ble.deviceAddress.value, '1234');
    unawaited(ble.ble.rememberCurrentDevice());
    unawaited(ble.ble.queryInfo());
  }

  @override
  void initState() {
    super.initState();
    rootTab.addListener(_onTabChange);
    _requestBlePermissions();
    // 回填上次缓存的 0xA0 设备信息帧（缓存过去只写不读，重开后设备信息恒为空）
    unawaited(ble.ble.restoreCachedDeviceInfo());
    // 启动即自动扫描并连接已缓存模块（按最近使用顺序，优先自动握手）
    unawaited(_autoConnectOnStart());
    // Lite / Tsl控制：解锁后盯着设备识别码，换设备就退回验证页
    if (kLite || kControl) {
      _vinGuard =
          Timer.periodic(const Duration(milliseconds: 800), (_) => _guardVin());
    }
    // 全局监听 0xA8 认证状态：254/255 = 模块要求密码（官方 handleBleKeyResponse）
    _authSub = ble.ble.authEvents.listen(_onAuthEvent);
    _activationSub = ble.ble.activationEvents.listen(_onActivateEvent);
  }

  @override
  void dispose() {
    _vinGuard?.cancel();
    _pwdGrace?.cancel();
    _authSub?.cancel();
    _activationSub?.cancel();
    _actWatchdog?.cancel();
    rootTab.removeListener(_onTabChange);
    super.dispose();
  }

  void _onTabChange() {
    DiagLog.instance.log('TAB', 'index=${rootTab.value}');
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
    if (ble.ble.isBootDevice) return; // BOOT 引导固件无密码流程
    if (status == 1) {
      _prompting = false;
      return;
    }
    if (status == 0) {
      // 密码错误：模块已明确拒绝，立即提示重新输入。
      // 蓝牙页自己维护密码流程；其他页面由全局弹框处理。
      if (rootTab.value == 1) return;
      _pwdGrace?.cancel();
      _pwdGrace = null;
      unawaited(_maybePromptPassword(forcePrompt: true));
      return;
    }
    if (rootTab.value == 1) return; // 蓝牙页自己处理密码
    if (status == 254) {
      // 254 = 模块明确要求人工输入，立即弹框（对齐小程序）
      _pwdGrace?.cancel();
      _pwdGrace = null;
      unawaited(_maybePromptPassword(forcePrompt: true));
      return;
    }
    // status == 255 → 模块要求密码。
    // 给模块主动上报的 0xAF=02 留 2s 优先窗口：未激活时先弹激活，
    // 已激活/无激活上报时再走密码框，避免“未激活先跳密码”。
    if (AuthDialogGate.activationOpen) return;
    if (rootTab.value == 1) return; // 蓝牙页有自己的密码流程，避免双弹窗
    if (_pwdGrace?.isActive == true) return;
    _pwdGrace = Timer(const Duration(milliseconds: 2000), () {
      _pwdGrace = null;
      if (!mounted) return;
      if (AuthDialogGate.activationOpen) return;
      _maybePromptPassword();
    });
  }

  Future<void> _maybePromptPassword({bool forcePrompt = false}) async {
    if (_prompting || !mounted) return;
    if (ble.ble.authenticated.value) return;
    if (otaActive.value || ForceBoot.isModeActive()) return;
    if (AuthDialogGate.activationOpen) return;
    final saved = await BleService.loadPasswordFor(ble.ble.deviceAddress.value);
    if (!forcePrompt && saved.isNotEmpty) {
      // 有缓存密码也不再直接跳过：先自动验证一次，失败（模块被重置/改密）
      // 继续走下面的弹框，让用户重新输入。
      // verifyPassword 会断开重连，用 40s 节流防止反复握手。
      // 节流按设备 id 分开记：A 模块刚试过不该挡住 B 模块的自动验证。
      final now = DateTime.now();
      final devId = ble.ble.deviceAddress.value;
      final lastAt = _lastPwdAutoAtByDevice[devId];
      if (lastAt != null &&
          now.difference(lastAt) < const Duration(seconds: 40)) {
        return;
      }
      _lastPwdAutoAtByDevice[devId] = now;
      final r = await ble.ble.verifyPassword(saved);
      if (!mounted) return;
      if (r == 1) return;
      // 0xA8=0 会同时触发全局 _onAuthEvent，可能已经弹出密码框；
      // 这里必须二次检查，避免一次错误密码弹两个框。
      if (_prompting || AuthDialogGate.passwordOpen) return;
    }
    _prompting = true;
    AuthDialogGate.passwordOpen = true;
    final controller = TextEditingController();
    if (saved.isNotEmpty) controller.text = saved;
    String? code;
    try {
      code = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('蓝牙密码'),
          content: TextField(
            controller: controller,
            keyboardType: TextInputType.text,
            maxLength: 4,
            decoration:
                const InputDecoration(hintText: '4 位模块密码（模块重置后默认 1234）'),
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
    } finally {
      AuthDialogGate.passwordOpen = false;
    }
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
      // 用 Stack 而不是 Column：BOOT 全局提醒做成**浮层**贴顶，
      // 不参与布局，不会把整页往下挤（原来是 Column 第一行，占掉一整条高度）。
      body: Stack(
        children: [
          IndexedStack(index: rootTab.value, children: pages),
          // BOOT 全局提醒：挂在 Root 层，切到任何 tab 都在；断开自动消失。
          // BOOT 设备不进缓存（见 BleService.rememberCurrentDevice）。
          ValueListenableBuilder<bool>(
            valueListenable: ble.ble.connected,
            builder: (context, connected, _) {
              if (!connected || !ble.ble.isBootDevice) {
                return const SizedBox.shrink();
              }
              return Positioned(
                left: 0,
                right: 0,
                top: 0,
                child: Material(
                  color: const Color(0xFFFFF7E6),
                  elevation: 2,
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      child: Row(
                        children: [
                          const Icon(Icons.warning_amber_rounded,
                              color: Colors.orange, size: 20),
                          const SizedBox(width: 8),
                          const Expanded(
                            child: Text(
                              '设备处于升级模式（BOOT），需重新刷写运行固件',
                              style: TextStyle(
                                  fontSize: 12,
                                  height: 1.4,
                                  color: Color(0xFF8A5A00)),
                            ),
                          ),
                          TextButton(
                            onPressed: () => Navigator.of(context).push(
                                MaterialPageRoute(
                                    builder: (_) => const OtaPage())),
                            child: const Text('去刷写'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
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
