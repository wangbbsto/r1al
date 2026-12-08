import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import 'core/app_theme.dart';
import 'core/auth_dialog_gate.dart';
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
import 'pages/widgets/activation_dialog.dart';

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
  DateTime? _lastPwdAutoAt; // 自动用缓存密码验证的节流时间
  DateTime? _lastActPromptAt; // 未激活弹窗节流（官方 3s）
  Timer? _pwdGrace; // 254/255 后给 0xAF=02 留出的优先窗口

  /// 对齐官方小程序：模块主动上报 0xAF=02 才提示「是否现在激活」，
  /// 不是 App 发 FF FF 自检问出来的。只做 3s 节流，不再限制同设备一次。
  void _onActivateStatus() {
    if (!mounted) return;
    if (ble.ble.activateStatus.value != 2) return;
    if (otaActive.value || ForceBoot.isModeActive()) return;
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
        content: const Text('设备未激活\n\n是否现在激活?'),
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

  /// 打开 V1 激活弹窗：留空则先自检 + 12 位移自动试码，手填 4 位十六进制则优先试手填码。
  Future<void> _activateDevice() async {
    final uid = ble.ble.uid;
    if (uid == null || uid.length < 12) {
      R1Toast.show(context, '未获取到有效设备 UID，请先连接模块', ok: false);
      return;
    }
    final uidText = [
      for (final b in uid) b.toRadixString(16).padLeft(2, '0').toUpperCase()
    ].join();
    AuthDialogGate.activationOpen = true;
    final input = await showActivationDialog(context, uidHex: uidText);
    if (!mounted) {
      AuthDialogGate.activationOpen = false;
      return;
    }
    if (input == null) {
      AuthDialogGate.activationOpen = false;
      return;
    }
    final manual = input.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '');
    if (manual.isNotEmpty &&
        (manual.length != 4 || int.tryParse(manual, radix: 16) == null)) {
      AuthDialogGate.activationOpen = false;
      R1Toast.show(context, '激活码需为 4 位十六进制', ok: false);
      return;
    }

    var progressOpen = true;
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.4)),
              const SizedBox(width: 14),
              Expanded(
                child: Text('正在自检并按 12 种位移尝试激活…',
                    style: TextStyle(fontSize: 14, color: R1Theme.main)),
              ),
            ],
          ),
        ),
      ),
    ));

    var result = _AppActivationResult.noResponse;
    try {
      result = await _runActivationFlow(uid, manual);
    } catch (_) {
      result = _AppActivationResult.noResponse;
    } finally {
      if (progressOpen && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        progressOpen = false;
      }
      AuthDialogGate.activationOpen = false;
    }
    if (!mounted) return;
    await Future<void>.delayed(const Duration(milliseconds: 120));

    switch (result) {
      case _AppActivationResult.success:
        R1Toast.show(context, '激活成功');
        // 激活成功后模块密码回到默认 1234：先发 0xA8 验证，再缓存供下次连接。
        try {
          await ble.ble.bleKey('1234');
        } catch (_) {}
        await BleService.savePassword('1234');
        unawaited(ble.ble.rememberCurrentDevice());
        unawaited(ble.ble.queryInfo());
      case _AppActivationResult.already:
        R1Toast.show(context, '模块已处于激活状态');
        unawaited(ble.ble.queryInfo());
      case _AppActivationResult.badCode:
        R1Toast.show(context, '激活失败：授权码错误', ok: false);
      case _AppActivationResult.notActive:
        R1Toast.show(context, '模块仍未激活', ok: false);
      case _AppActivationResult.noResponse:
        R1Toast.show(context, '未收到模块确认', ok: false);
    }
  }

  static Uint8List _rot12(List<int> uid, int shift) {
    final b = uid.take(12).toList();
    return Uint8List.fromList(List.generate(12, (i) => b[(i + shift) % 12]));
  }

  /// 与参数页「激活模块」同一套流程：
  /// 先发 FF FF 自检；再按 UID 前 12B 的 12 种循环位移算候选码；手填码优先。
  Future<_AppActivationResult> _runActivationFlow(
      Uint8List uid, String manual) async {
    final probe = await ble.ble
        .sendActivation(const [0xFF, 0xFF], wait: const Duration(seconds: 2));
    if (probe == 1) return _AppActivationResult.already;

    final cands = <int>[];
    final m = int.tryParse(manual, radix: 16);
    if (m != null && manual.length == 4) cands.add(m);
    for (var sh = 0; sh < 12; sh++) {
      cands.add(uidToKey(_rot12(uid, sh)));
    }

    var saw02 = false;
    var sawAny = false;
    for (final k in cands) {
      final r = await ble.ble.sendActivation([(k >> 8) & 0xFF, k & 0xFF],
          wait: const Duration(milliseconds: 600));
      if (r == 1) return _AppActivationResult.success;
      if (r == 0) sawAny = true;
      if (r == 2) {
        saw02 = true;
        sawAny = true;
      }
    }
    if (saw02) return _AppActivationResult.notActive;
    if (sawAny) return _AppActivationResult.badCode;
    return _AppActivationResult.noResponse;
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
      _vinGuard =
          Timer.periodic(const Duration(milliseconds: 800), (_) => _guardVin());
    }
    // 全局监听 0xA8 认证状态：254/255 = 模块要求密码（官方 handleBleKeyResponse）
    _authSub = ble.ble.authEvents.listen(_onAuthEvent);
    ble.ble.activateStatus.addListener(_onActivateStatus);
  }

  @override
  void dispose() {
    _vinGuard?.cancel();
    _pwdGrace?.cancel();
    _authSub?.cancel();
    ble.ble.activateStatus.removeListener(_onActivateStatus);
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
    // status == 254 / 255 → 模块要求密码。
    // 给模块主动上报的 0xAF=02 留 1.2s 优先窗口：未激活时先弹激活，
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

  Future<void> _maybePromptPassword() async {
    if (_prompting || !mounted) return;
    if (ble.ble.authenticated.value) return;
    if (otaActive.value || ForceBoot.isModeActive()) return;
    if (AuthDialogGate.activationOpen) return;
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
