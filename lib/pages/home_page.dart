import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/ble/ble_service.dart';
import '../core/flavor.dart';
import '../core/proto/d933.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';
import 'ap_settings_page.dart';
import 'd933_page.dart';
import 'parameter_page.dart';
import 'vehicle_state_page.dart';
import 'gauge_page.dart';
import 'shortcut_page.dart';
import 'tpms_page.dart';
import 'vehicle_control_page.dart';

/// 首页（对齐官方 `pages/index`）：
/// 快捷 5 项（前爆闪/后爆闪/脉冲喇叭/领航模式/Tlssc）+
/// 常用功能宫格（车辆控制/辅助驾驶/模块设置 → 快捷指令/高级功能 → 仪表盘/电池预热/TPMS）。
///
/// 快捷项状态不再只靠本地记忆：优先读 0xA0 设备信息帧的 on/fxp 位
/// （官方 `applyDeviceState`），读不到才退回本地乐观状态。
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  StreamSubscription? _rxSub;

  /// 本地乐观状态（发指令后立刻翻转；设备帧到了以设备为准）
  final Map<String, bool> _optimistic = {};

  /// 防连点：上一条快捷指令未发完时忽略新点击（官方 quickBusyId）
  bool _busy = false;

  /// 官方 index 页快捷项：id → 标签、toggle 功能码
  static const _quick = <(String, String, int)>[
    ('frontStrobe', '前爆闪', FunCmd.highBeamStrobeToggle),
    ('rearStrobe', '后爆闪', FunCmd.rearFogStrobeToggle),
    ('pulseHorn', '脉冲喇叭', FunCmd.pulseHornToggle),
    ('rearFog', '领航模式', FunCmd.rearFogLeadToggle),
    ('tlssc', 'Tlssc', 0), // D933 tlssc 开关（subBitOp 0x02），不走 0xBB
  ];

  /// 实际展示的快捷项：精简版剔除 Tlssc（其余顺序不变，索引不错位）
  List<(String, String, int)> get _quicks =>
      kLite ? _quick.where((q) => q.$1 != 'tlssc').toList() : _quick;

  @override
  void initState() {
    super.initState();
    ble.ble.connected.addListener(_onConn);
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    // tlssc 与高级功能页共用全局状态：启动时从持久化恢复
    BleService.tlsscSwitch.addListener(_onTlsscSync);
    _loadTlssc();
    // 首页常驻订阅 0xB0：供顶部电量公里数模块实时显示
    unawaited(ble.ble.acquireGauge());
  }

  @override
  void dispose() {
    ble.ble.connected.removeListener(_onConn);
    BleService.tlsscSwitch.removeListener(_onTlsscSync);
    _rxSub?.cancel();
    unawaited(ble.ble.releaseGauge());
    super.dispose();
  }

  void _onTlsscSync() {
    if (mounted) setState(() {});
  }

  Future<void> _loadTlssc() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getBool('adv_sw_2') ?? false;
    if (BleService.tlsscSwitch.value != v) BleService.tlsscSwitch.value = v;
  }

  Future<void> _saveTlssc(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('adv_sw_2', v);
  }

  void _onConn() {
    // 刷机后模块重启重连：断开时 refs 已清零，连接成功后重新订阅，
    // 否则电量/续航不自动恢复（认证成功后由 _maybeStartGauge 补启动 Timer）
    if (ble.ble.connected.value && ble.ble.gaugeRefs == 0) {
      unawaited(ble.ble.acquireGauge());
    }
    // 0xB0 订阅补启动由 ble_service 在认证成功时统一处理，
    // 这里只负责界面刷新（避免重复 acquire 破坏引用计数）
    if (mounted) setState(() {});
  }

  void _onFrame(({int type, Uint8List data}) f) {
    // 0xA0 设备信息帧带快捷项真实状态；0xB0 更新电量公里数模块
    if (f.type == Op.queryInfo && f.data.length >= 19) {
      // 设备帧到位：用设备位校准前 4 项乐观状态（设备为权威，
      // 避免模块已真实执行但乐观值不同，或模块未执行时假亮）
      for (final q in _quick.take(4)) {
        final id = q.$1;
        if (_optimistic.containsKey(id) && _optimistic[id] != _devState(id)) {
          _optimistic[id] = _devState(id);
        }
      }
      if (mounted) setState(() {});
    } else if (f.type == Op.gaugeSub && f.data.length >= 4) {
      if (mounted) setState(() {});
    }
  }

  // ---- 设备状态解析（官方 pages/index applyDeviceState）----
  int get _hwVer {
    final f = ble.ble.deviceInfoFrame;
    return (f != null && f.isNotEmpty) ? f[0] : 0;
  }

  int get _onBits {
    final f = ble.ble.deviceInfoFrame;
    if (f == null || f.length <= 18) return 0;
    return (_hwVer == 4 || _hwVer == 10) ? f[18] : f[19];
  }

  int get _fxpBits {
    final f = ble.ble.deviceInfoFrame;
    if (f == null || f.length <= 18) return 0;
    return (_hwVer == 4 || _hwVer == 10) ? 0 : f[18];
  }

  bool get _harnessUnplugged => (_onBits & 0x80) != 0;

  /// 设备帧位状态（仅前 4 项，tlssc 走全局开关）
  bool _devState(String id) {
    final on = _onBits, fxp = _fxpBits;
    switch (id) {
      case 'frontStrobe':
        return (fxp & 0x80) != 0;
      case 'pulseHorn':
        return (fxp & 0x40) != 0;
      case 'rearStrobe':
        return (on & 0x08) != 0;
      case 'rearFog':
        return (on & 0x10) != 0;
    }
    return false;
  }

  bool _quickState(String id) {
    if (id == 'tlssc') {
      // 与「高级功能」页共用同一份全局状态（持久化 key adv_sw_2）
      return BleService.tlsscSwitch.value;
    }
    // 乐观优先：点击后立即点亮（模块可能不回传 0xA0 帧）；
    // 设备帧到位时由 _onFrame 用设备位校准
    if (_optimistic.containsKey(id)) return _optimistic[id]!;
    return _devState(id);
  }

  Future<void> _sendFun(int code) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    try {
      await ble.ble.execFun(code);
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    R1Toast.show(context, msg);
  }

  Future<void> _tapQuick(int i) async {
    if (!ble.ble.isConnected) {
      _toast('先连接模块');
      return;
    }
    if (_busy) {
      _toast('上一条指令还在发送，请稍候');
      return;
    }
    _busy = true;
    final (id, label, code) = _quicks[i];
    final next = !_quickState(id);
    setState(() => _optimistic[id] = next);
    if (id == 'tlssc') {
      // D933 高级功能开关：tlssc = subBitOp 0x02（开 01 / 关 00）；
      // 同步全局状态（高级功能页同一份）并持久化
      BleService.tlsscSwitch.value = next;
      unawaited(_saveTlssc(next));
      await _sendD933(next);
    } else {
      await _sendFun(code); // 官方用 toggle 码，不区分开/关
    }
    _busy = false;
    if (!mounted) return;
    _toast('$label ${next ? '开启' : '关闭'} 已发送');
  }

  Future<void> _sendD933(bool on) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    try {
      await ble.ble.sendD933(D933Frame.subBitOp, 0x02, on ? 0x01 : 0x00);
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  // ---------- 布局 ----------
  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          _header(),
          Expanded(
            child: ble.ble.isConnected ? _connected() : _disconnected(),
          ),
        ],
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 4),
      child: Row(
        children: [
          Text(kAppName,
              style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  color: R1Theme.main)),
          const Spacer(),
          ValueListenableBuilder<bool>(
            valueListenable: ble.ble.connected,
            builder: (_, ok, __) => Row(
              children: [
                _ConnDot(ok: ok),
                const SizedBox(width: 6),
                Text(
                  ok
                      ? (ble.ble.authenticated.value ? '已连接' : '验证中…')
                      : '未连接',
                  style: TextStyle(fontSize: 13, color: R1Theme.sub),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _disconnected() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      children: [
        // 未连接横幅：提示并可一键跳蓝牙页；下方宫格全部照常显示，
        // 依赖蓝牙的功能点击时统一提示先连接
        R1FadeIn(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
              child: Row(
                children: [
                  Icon(Icons.bluetooth_searching, size: 22, color: R1Theme.pri),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text('尚未连接 TSL 模块',
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: R1Theme.main)),
                  ),
                  TextButton(
                    onPressed: () => rootTab.value = 1,
                    child: const Text('去连接'),
                  ),
                ],
              ),
            ),
          ),
        ),
        const R1Section('快捷功能'),
        Row(
          children: [
            for (var i = 0; i < _quicks.length; i++)
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(left: i == 0 ? 0 : 6),
                  child: R1FadeIn(
                    delay: Duration(milliseconds: i * 60),
                    child: _quickBtn(
                      label: _quicks[i].$2,
                      tone: _quickTone(i),
                      on: _quickState(_quicks[i].$1),
                      onTap: () => _tapQuick(i),
                    ),
                  ),
                ),
              ),
          ],
        ),
        const R1Section('常用功能'),
        _featGrid(),
      ],
    );
  }

  Widget _connected() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      children: [
        if (_harnessUnplugged) _harnessBanner(),
        _socCard(),
        const SizedBox(height: 10),
        const R1Section('快捷功能'),
        Row(
          children: [
            for (var i = 0; i < _quicks.length; i++)
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(left: i == 0 ? 0 : 6),
                  child: R1FadeIn(
                    delay: Duration(milliseconds: i * 60),
                    child: _quickBtn(
                      label: _quicks[i].$2,
                      tone: _quickTone(i),
                      on: _quickState(_quicks[i].$1),
                      onTap: () => _tapQuick(i),
                    ),
                  ),
                ),
              ),
          ],
        ),
        const R1Section('常用功能'),
        _featGrid(),
      ],
    );
  }

  /// 顶部电量公里数模块（复用仪表盘圆形 SOC 环，尺寸适中；0xB0 订阅驱动）
  Widget _socCard() {
    final g = ble.ble.lastGauge;
    final pctStr = g?.batteryPercent ?? '--';
    final pct = int.tryParse(pctStr.replaceAll('%', ''));
    final v = (pct == null || pct < 0) ? 0.0 : (pct.clamp(0, 100) / 100.0);
    final speed = g?.speed ?? '- -';
    final gear = g?.gearLabel ?? '-';
    final unit = g?.unit ?? 'KM/H';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            SizedBox(
              width: 92,
              height: 92,
              child: CustomPaint(
                painter: SocRingPainter(value: v),
                child: Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(pctStr,
                          style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w800,
                              color: R1Theme.main)),
                      Text('SOC %',
                          style: TextStyle(fontSize: 9, color: R1Theme.sub)),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('剩余续航',
                      style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                  const SizedBox(height: 4),
                  Text(g?.remainRange ?? '-',
                      style: TextStyle(
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                          color: R1Theme.main)),
                  const SizedBox(height: 6),
                  Text('时速 $speed $unit · 挡位 $gear',
                      style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _featRow(List<(String, String, IconData)> defs, int start, int count) {
    final items = defs.sublist(start, start + count);
    return Row(
      children: [
        for (var i = 0; i < items.length; i++)
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(left: i == 0 ? 0 : 10),
              child: R1FadeIn(
                delay: Duration(milliseconds: 240 + i * 40),
                child: _featTile(items[i]),
              ),
            ),
          ),
      ],
    );
  }

  /// 宫格：正式版 3+2+3（8 格）；精简版 3+2+2（7 格，无「高级功能」）
  Widget _featGrid() {
    final defs = _featDefs;
    final groups =
        kLite ? const [(0, 3), (3, 2), (5, 2)] : const [(0, 3), (3, 2), (5, 3)];
    return Column(
      children: [
        for (var g = 0; g < groups.length; g++) ...[
          if (g > 0) const SizedBox(height: 10),
          _featRow(defs, groups[g].$1, groups[g].$2),
        ],
      ],
    );
  }

  Widget _harnessBanner() {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: R1Theme.warn.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: R1Theme.warn.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Icon(Icons.cable, size: 16, color: R1Theme.warn),
          const SizedBox(width: 8),
          Expanded(
            child: Text('检测到模块线束已拔（harness），部分快捷功能不可用',
                style: TextStyle(fontSize: 12, color: R1Theme.warn)),
          ),
        ],
      ),
    );
  }

  Color _quickTone(int i) => [
        const Color(0xFF6366F1), // indigo
        const Color(0xFFF43F5E), // rose
        const Color(0xFFF59E0B), // amber
        const Color(0xFFD946EF), // fuchsia
        const Color(0xFF0891B2), // cyan（模块开关）
      ][i];

  /// 快捷按钮（5 个统一风格）：常态浅底彩字彩框，**按钮本身不随开关变色**，
  /// 状态一律由按钮下方指示灯显示——开启 = 主题色亮灯 + 光晕，关闭 = 灰点。
  Widget _quickBtn({
    required String label,
    required Color tone,
    required bool on,
    required VoidCallback onTap,
  }) {
    return R1Pressable(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 2),
        decoration: BoxDecoration(
          color: R1Theme.card,
          borderRadius: BorderRadius.circular(R1Theme.radius),
          border: Border.all(color: tone.withValues(alpha: 0.55)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: tone,
              ),
            ),
            const SizedBox(height: 6),
            // 底部指示灯（状态唯一指示）：开 = 主题色亮灯 + 光晕，关 = 灰色小点
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: on ? tone : R1Theme.line2,
                boxShadow: on
                    ? [
                        BoxShadow(
                          color: tone.withValues(alpha: 0.85),
                          blurRadius: 7,
                        ),
                      ]
                    : null,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 常用功能宫格定义（精简版剔除「高级功能」）
  List<(String, String, IconData)> get _featDefs {
    const all = <(String, String, IconData)>[
      ('车辆控制', '控制车辆功能', Icons.directions_car_outlined),
      ('辅助驾驶', 'AP/ESP/FSD', Icons.autorenew),
      ('模块设置', '模块功能设置', Icons.tune),
      ('快捷指令', '绑定按键和功能', Icons.keyboard_alt_outlined),
      ('高级功能', '模块高级功能', Icons.bolt_outlined),
      ('仪表盘', '实时数据监控', Icons.speed),
      ('电池预热', '快速升温', Icons.local_fire_department_outlined),
      ('TPMS 胎压', '四轮胎压与温度', Icons.radar),
    ];
    return kLite ? all.where((d) => d.$1 != '高级功能').toList() : all;
  }

  Widget _featTile((String, String, IconData) def) {
    final (title, sub, icon) = def;
    return R1FeatTile(
      icon: icon,
      title: title,
      subtitle: sub,
      onTap: () => _onFeatTap(title),
    );
  }

  void _onFeatTap(String title) {
    switch (title) {
      case '车辆控制':
        Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const VehicleControlPage()));
      case '辅助驾驶':
        Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const ApSettingsPage()));
      case '模块设置':
        // 模块设置 → 控制页的参数设置（ParameterPage，带返回栏）
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => Scaffold(
            backgroundColor: R1Theme.bg,
            appBar: AppBar(title: const Text('参数设置')),
            body: const ParameterPage(),
          ),
        ));
      case '快捷指令':
        Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const ShortcutPage()));
      case '高级功能':
        // 高级功能 → D933 开关（6 拨动 + 全部打开/全部关闭）；精简版不提供
        if (kLite) return;
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => Scaffold(
            backgroundColor: const Color(0xFFF2F2F7),
            appBar: AppBar(
              backgroundColor: const Color(0xFFF2F2F7),
              foregroundColor: const Color(0xFF111114),
              elevation: 0,
              title: const Text(''),
            ),
            body: const D933Page(),
          ),
        ));
      case '仪表盘':
        // 仪表盘 → 官方 gauge 仪表盘显示页（横屏实时数据）
        Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const GaugePage()));
      case '电池预热':
        _toggleBattHeat();
      case 'TPMS 胎压':
        Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const TpmsPage()));
    }
  }

  Future<void> _toggleBattHeat() async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final next = !(_optimistic['battHeat'] ?? false);
    setState(() => _optimistic['battHeat'] = next);
    await _sendFun(FunCmd.battHeatToggle);
    if (!mounted) return;
    _toast('电池预热 ${next ? '开启' : '关闭'} 已发送');
  }
}

/// 连接状态呼吸点
class _ConnDot extends StatefulWidget {
  final bool ok;
  const _ConnDot({required this.ok});

  @override
  State<_ConnDot> createState() => _ConnDotState();
}

class _ConnDotState extends State<_ConnDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1600))
    ..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.ok
        ? (ble.ble.authenticated.value ? R1Theme.greenBright : R1Theme.warn)
        : R1Theme.danger;
    return FadeTransition(
      opacity: Tween(begin: 0.55, end: 1.0).animate(
          CurvedAnimation(parent: _c, curve: Curves.easeInOut)),
      child: Container(
        width: 9,
        height: 9,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color,
          boxShadow: [
            BoxShadow(color: color.withValues(alpha: 0.5), blurRadius: 8),
          ],
        ),
      ),
    );
  }
}
