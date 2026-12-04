import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/ble/ble_service.dart';
import '../core/flavor.dart';
import '../core/ui.dart';

/// Tsl控制（独立 App）
///
/// - 启动 / 进入本页自动回连「最近连接过的设备」，连上即自动握手（0xA0 + 0xA8），
///   不需要用户再点一次；失败静默，留「连接设备」手动入口
/// - 连接卡展示上次设备与上次连接时间（时间来自本地缓存，不再显示底部状态行）
/// - 3 个 D9x 开关带图标与副标题，未连接时不可操作；状态仅本地记录
/// - 连接后不主动发送任何命令
class TslControlPage extends StatefulWidget {
  const TslControlPage({super.key});

  @override
  State<TslControlPage> createState() => _TslControlPageState();
}

class _TslControlPageState extends State<TslControlPage>
    with TickerProviderStateMixin {
  /// 3 个开关：id / 名称 / 副标题 / 图标 / 开命令 / 关命令
  static const _switches = <_Sw>[
    _Sw(
      id: 'tlssc',
      name: '红绿灯感知',
      sub: '绿灯丝滑起步 Pro',
      icon: Icons.traffic,
      onCmd: 'D934,01 01 01 00 00 EC',
      offCmd: 'D934,00 00 00 00 00 ED',
    ),
    _Sw(
      id: 'lanebar',
      name: '打灯变道',
      // 限速屏蔽与本开关共用同一条开启帧（开 D93B,01 01 01 00 00 E3 / 关 D93B,01 01 00 00 00 E2），
      // 所以不单开一个开关，把「解除限速」写进副标题
      sub: 'Ap状态下打灯自动变道 · 解除限速',
      icon: Icons.autorenew,
      onCmd: 'D93B,01 01 01 00 00 E3',
      offCmd: 'D93B,01 01 00 00 00 E2',
    ),
    _Sw(
      id: 'eap',
      name: 'Eap',
      sub: 'EAP 开关',
      icon: Icons.directions_car,
      onCmd: 'D93D,01 01 01 00 00 E5',
      offCmd: 'D93D,00 00 00 00 00 E4',
    ),
  ];

  bool _expanded = false;
  bool _busy = false;
  bool _scanning = false;
  Timer? _tick;

  // 居中提示（方案 C）：卡片回弹 + 勾选描线 + 进度条
  late final AnimationController _toastIn = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 400));
  late final AnimationController _toastBar = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1550));
  // 480 = 80ms 延迟 + 400ms 描线，与 HTML 的 animation-delay/animation-duration 对齐
  late final AnimationController _toastTick = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 480));
  Timer? _toastTimer;
  String _toastMsg = '';
  String _toastTitle = '';
  bool _toastOk = true;

  @override
  void initState() {
    super.initState();
    ble.ble.loadCached();
    ble.ble.connected.addListener(_onConn);
    // 相对时间每分钟刷新一次，长时间停留也能保持「刚刚 / N 分钟前」准确
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && !ble.ble.isConnected) setState(() {});
    });
    // 进入本页静默回连一次（启动时 app.dart 已经触发过，这里兜住「解锁后进入」）
    Future<void>.delayed(const Duration(milliseconds: 200), () {
      if (mounted) ble.ble.autoConnect();
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _toastTimer?.cancel();
    _toastIn.dispose();
    _toastBar.dispose();
    _toastTick.dispose();
    ble.ble.connected.removeListener(_onConn);
    super.dispose();
  }

  void _onConn() {
    if (!mounted) return;
    setState(() {
      if (!ble.ble.isConnected) _expanded = false;
    });
  }

  Future<void> _saveState(String id, bool v) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('ctl_sw_$id', v);
  }

  void _toast(String msg, {bool ok = true}) {
    if (!mounted) return;
    R1Toast.show(context, msg, ok: ok);
  }

  /// 命令类操作的居中提示：显示「已开启 / 已关闭」+ 功能主标题
  void _cmdToast(String msg, String title, {bool ok = true}) {
    if (!mounted) return;
    setState(() {
      _toastMsg = msg;
      _toastTitle = title;
      _toastOk = ok;
    });
    _toastIn.forward(from: 0);
    _toastTick.forward(from: 0);
    _toastBar.forward(from: 0);
    _toastTimer?.cancel();
    _toastTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) _toastIn.reverse();
    });
  }

  // ---------- 连接 ----------
  Future<void> _openScan() async {
    // 手动操作即接管连接，自动回连不再抢
    ble.ble.markUserConnect();
    setState(() => _expanded = true);
    if (_scanning) return;
    setState(() => _scanning = true);
    try {
      await ble.ble.ensureReady();
      await ble.ble.startScan();
    } catch (e) {
      _toast('扫描失败：$e', ok: false);
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _connect(BleDeviceInfo d) async {
    if (_busy) return;
    _busy = true;
    try {
      await ble.ble.stopScan();
      await ble.ble.connect(d);
      // 连上后收起扫描列表
      if (mounted) setState(() => _expanded = false);
    } catch (e) {
      _toast('连接失败：$e', ok: false);
    } finally {
      _busy = false;
    }
  }

  Future<void> _disconnect() async {
    // 用户主动断开后不再自动抢连（否则会被立刻连回来）
    ble.ble.markUserConnect();
    final name = ble.ble.deviceName.value;
    try {
      await ble.ble.disconnect();
    } catch (_) {}
    _cmdToast('已断开连接', name.isEmpty ? 'TSL9' : name, ok: false);
  }

  // ---------- 开关 ----------
  /// 双按钮：点「开启」发 onCmd，点「关闭」发 offCmd。
  /// 按钮自身不表示状态；本地仍记录最后一次动作（ctl_sw_<id>），
  /// 方便后续接入设备状态回读时做校准。
  Future<void> _toggle(_Sw s, bool target) async {
    if (!ble.ble.isConnected) {
      // 与设计稿一致：同一张居中卡片，✕ + 「请先连接模块」+ 功能名
      _cmdToast('请先连接模块', s.name, ok: false);
      return;
    }
    if (_busy) return;
    _busy = true;
    final bytes = _parse(target ? s.onCmd : s.offCmd);
    var ok = false;
    if (bytes != null) {
      try {
        await ble.ble
            .sendDebugCan((bytes[0] << 8) | bytes[1], bytes.sublist(2));
        await ble.ble.closeDebugChannel();
        ok = true;
      } catch (_) {}
    }
    _busy = false;
    if (!mounted) return;
    if (ok) {
      await _saveState(s.id, target);
      if (!mounted) return;
      _cmdToast(target ? '已开启' : '已关闭', s.name, ok: target);
    } else {
      _toast('${s.name} 发送失败', ok: false);
    }
  }

  /// "D934,01 01 01 00 00 EC" → 8 字节
  List<int>? _parse(String s) {
    final parts = s.split(',');
    if (parts.length != 2) return null;
    final id = parts[0].trim();
    if (id.length.isOdd) return null;
    final out = <int>[];
    for (var i = 0; i < id.length; i += 2) {
      final v = int.tryParse(id.substring(i, i + 2), radix: 16);
      if (v == null) return null;
      out.add(v);
    }
    for (final u in parts[1].trim().split(RegExp(r'\s+'))) {
      if (u.isEmpty) continue;
      final v = int.tryParse(u, radix: 16);
      if (v == null || v > 0xFF) return null;
      out.add(v);
    }
    return out.length >= 3 ? out : null;
  }

  // ---------- 视觉 ----------
  static const Color _bg = Color(0xFFF2F2F7);
  static const Color _blue = Color(0xFF1B7BE0);
  static const Color _sub = Color(0xFF8E8E93);
  static const Color _ink = Color(0xFF111114);
  static const Color _line = Color(0xFFE5E5EA);
  static const Color _iconBg = Color(0xFFE8F1FD);

  Widget _card({required List<Widget> children, EdgeInsets? pad}) => Container(
        width: double.infinity,
        padding: pad ?? const EdgeInsets.symmetric(vertical: 4),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(children: children),
      );

  /// 相对时间：刚刚 / N 分钟前 / N 小时前 / 昨天 / N 天前
  static String _relTime(int ms) {
    if (ms <= 0) return '';
    final d =
        DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
    if (d.inSeconds < 60) return '刚刚';
    if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
    if (d.inHours < 24) return '${d.inHours} 小时前';
    if (d.inDays == 1) return '昨天';
    if (d.inDays < 7) return '${d.inDays} 天前';
    return '${d.inDays ~/ 7} 周前';
  }

  Widget _connCard() {
    final on = ble.ble.isConnected;
    final dev = ble.ble.deviceName.value;
    final list = BleService.cachedDevices.value;
    final last = list.isEmpty ? null : list.first;
    // 未连接：优先显示当前选中的设备名，其次显示上次连过的设备名
    final name = on
        ? (dev.isEmpty ? '模块已连接' : dev)
        : (last == null
            ? '未连接'
            : (last.name.isEmpty ? '模块 ${last.tail}' : last.name));
    final subText = on
        ? 'TSL 协议已连接'
        : (last == null
            ? '等待设备接入'
            : (last.lastUsedMs > 0
                ? '上次连接 · ${_relTime(last.lastUsedMs)}'
                : '上次连接过的设备'));
    return _card(
      pad: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      children: [
        Row(
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: _iconBg,
                borderRadius: BorderRadius.circular(13),
              ),
              child: const Icon(Icons.link, size: 26, color: Color(0xFF3C8DE8)),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 17.5,
                        fontWeight: FontWeight.w600,
                        color: _ink),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: on ? const Color(0xFF34C759) : _sub,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          subText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, color: _sub),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          height: 44,
          child: TextButton(
            onPressed: on
                ? _disconnect
                : (_expanded
                    ? () => setState(() => _expanded = false)
                    : _openScan),
            style: TextButton.styleFrom(
              backgroundColor: const Color(0xFFDCEBFB),
              foregroundColor: _blue,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
            ),
            child: Text(
              on ? '断开连接' : (_expanded ? '收起' : '连接设备'),
              style:
                  const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600),
            ),
          ),
        ),
        if (!on && _expanded) ...[
          const SizedBox(height: 10),
          if (_scanning)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          ValueListenableBuilder(
            valueListenable: ble.ble.scanResults,
            builder: (_, list, __) {
              if (list.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 10),
                  child: Text('未发现设备，稍候或重试',
                      style: TextStyle(fontSize: 12.5, color: _sub)),
                );
              }
              return Column(
                children: [
                  for (final d in list)
                    InkWell(
                      onTap: () => _connect(d),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 2, vertical: 9),
                        child: Row(
                          children: [
                            const Icon(Icons.bluetooth, size: 16),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                d.name.isEmpty ? d.address : d.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 14),
                              ),
                            ),
                            if (_busy)
                              const SizedBox(
                                width: 14,
                                height: 14,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            else
                              const Icon(Icons.chevron_right, size: 18),
                          ],
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ],
    );
  }

  /// 一行：图标 + 标题 + 开启/关闭双按钮，副标题在按钮下方独占整行
  Widget _row(_Sw s) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 13, 16, 13),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Icon(s.icon, size: 22, color: _blue),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        s.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w600,
                          color: _ink,
                        ),
                      ),
                    ),
                    // 未连接也保持原色（置灰会让按钮看起来像没渲染出来）；
                    // 未连接时点击由 _toggle 统一提示「请先连接模块」，不下发指令
                    _CmdButton(
                      label: '开启',
                      primary: true,
                      enabled: true,
                      onTap: () => _toggle(s, true),
                    ),
                    const SizedBox(width: 7),
                    _CmdButton(
                      label: '关闭',
                      primary: false,
                      enabled: true,
                      onTap: () => _toggle(s, false),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  s.sub,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12.5, color: _sub),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(
        child: Stack(
          children: [
            ListenableBuilder(
              listenable: Listenable.merge([
                ble.ble.connected,
                ble.ble.deviceName,
                BleService.cachedDevices,
              ]),
              builder: (context, _) => ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 2, bottom: 12),
                    child: Text(kAppName,
                        style: const TextStyle(
                            fontSize: 25,
                            fontWeight: FontWeight.w700,
                            color: _ink)),
                  ),
                  _connCard(),
                  const SizedBox(height: 16),
                  Padding(
                    padding: const EdgeInsets.only(left: 2, bottom: 8),
                    child: Row(
                      children: [
                        const Expanded(
                          child: Text('功能开关',
                              style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                  color: _ink)),
                        ),
                        Text('${_switches.length} 项',
                            style: const TextStyle(fontSize: 12, color: _sub)),
                      ],
                    ),
                  ),
                  _card(
                    children: [
                      for (var i = 0; i < _switches.length; i++) ...[
                        _row(_switches[i]),
                        if (i != _switches.length - 1)
                          const Padding(
                            padding: EdgeInsets.only(left: 50),
                            child:
                                Divider(height: 1, thickness: 1, color: _line),
                          ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            Positioned.fill(
              child: IgnorePointer(
                child: Center(child: _cmdToastCard()),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 居中提示卡：参数与 design/switch-buttons 里定稿的 HTML 一一对应
  /// 入场  scale .86→1，cubic-bezier(.18,1.6,.42,1)，400ms
  ///       opacity 0→1，前 160ms（ease）
  /// 描线  延迟 80ms，400ms 画完（勾 / 叉）
  /// 进度  1.55s 线性从满到空
  /// 收起  1.6s 后反向：透明度先归零，缩放继续走完
  static const Curve _kToastCurve = Cubic(0.18, 1.6, 0.42, 1.0);

  Widget _cmdToastCard() {
    return AnimatedBuilder(
      animation: Listenable.merge([_toastIn, _toastBar, _toastTick]),
      builder: (context, _) {
        final raw = _toastIn.value;
        if (raw <= 0) return const SizedBox.shrink();
        final t = raw.clamp(0.0, 1.0);
        final scale = 0.86 + 0.14 * _kToastCurve.transform(t);
        final opacity = Curves.ease.transform((t / 0.4).clamp(0.0, 1.0));
        // 480ms 控制器里前 80ms 不画，再 400ms 画满
        final tick = ((_toastTick.value * 480 - 80) / 400).clamp(0.0, 1.0);
        final ok = _toastOk;
        return Transform.scale(
          scale: scale,
          child: Opacity(
            opacity: opacity,
            child: Container(
              width: 168,
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                boxShadow: const [
                  // 0 24px 60px -18px rgba(12,16,26,.40)
                  BoxShadow(
                    color: Color(0x660C101A),
                    blurRadius: 60,
                    spreadRadius: -18,
                    offset: Offset(0, 24),
                  ),
                  // 0 0 0 1px rgba(18,20,24,.05)
                  BoxShadow(
                    color: Color(0x0D12141A),
                    blurRadius: 0,
                    spreadRadius: 0.5,
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: ok
                          ? const Color(0xFFE9F6EC)
                          : const Color(0xFFEFF1F5),
                      shape: BoxShape.circle,
                    ),
                    child: Center(
                      child: SizedBox(
                        width: 22,
                        height: 22,
                        child: CustomPaint(
                          painter: _TickPainter(
                            progress: tick,
                            color: ok
                                ? const Color(0xFF1FA34A)
                                : const Color(0xFF5B6370),
                            warn: !ok,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    _toastMsg,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.3,
                      height: 1.2,
                      color: Color(0xFF14171D),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    _toastTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12.5,
                      letterSpacing: 0.2,
                      color: Color(0xFF868C97),
                    ),
                  ),
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: SizedBox(
                      height: 2,
                      child: Stack(
                        children: [
                          Container(color: const Color(0xFFEDEFF3)),
                          // 与 HTML 的 transform-origin:left 一致：从左往右退去
                          FractionallySizedBox(
                            alignment: Alignment.centerLeft,
                            widthFactor: (1 - _toastBar.value).clamp(0.0, 1.0),
                            child: Container(color: const Color(0xFFC9CFDA)),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 勾 / 叉描线：路径坐标按 24×24 viewBox 的比例还原 HTML 里的两条 SVG
class _TickPainter extends CustomPainter {
  _TickPainter({
    required this.progress,
    required this.color,
    required this.warn,
  });

  final double progress;
  final Color color;
  final bool warn;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final path = Path();
    if (warn) {
      // M7 7l10 10M17 7 7 17
      path
        ..moveTo(w * 7 / 24, h * 7 / 24)
        ..lineTo(w * 17 / 24, h * 17 / 24)
        ..moveTo(w * 17 / 24, h * 7 / 24)
        ..lineTo(w * 7 / 24, h * 17 / 24);
    } else {
      // M4.8 12.6 9.6 17.4 19.2 7.4
      path
        ..moveTo(w * 4.8 / 24, h * 12.6 / 24)
        ..lineTo(w * 9.6 / 24, h * 17.4 / 24)
        ..lineTo(w * 19.2 / 24, h * 7.4 / 24);
    }
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      // HTML stroke-width 2.6 于 24 画布 → 22 尺寸下为 2.6/24*22
      ..strokeWidth = 2.6 / 24 * w
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    for (final m in path.computeMetrics()) {
      canvas.drawPath(m.extractPath(0, m.length * progress), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _TickPainter old) =>
      old.progress != progress || old.color != color || old.warn != warn;
}

/// 描边按钮：按下时缩到 0.94，底色从中心向两侧铺开再退去（不留状态）
class _CmdButton extends StatefulWidget {
  const _CmdButton({
    required this.label,
    required this.primary,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final bool primary;
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<_CmdButton> createState() => _CmdButtonState();
}

class _CmdButtonState extends State<_CmdButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _wash = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 460));
  bool _down = false;

  static const Color _blue = Color(0xFF0F62D6);
  static const Color _blueEdge = Color(0x8C0F62D6);
  static const Color _grayEdge = Color(0xFFAEB4C0);
  static const Color _grayInk = Color(0xFF3C4350);

  /// 未连接：描边不能太淡，否则在白卡片上看不出按钮轮廓
  static const Color _offEdge = Color(0xFFC4C9D3);
  static const Color _offInk = Color(0xFF8B919D);
  static const Color _offBg = Color(0xFFF5F6F9);

  @override
  void dispose() {
    _wash.dispose();
    super.dispose();
  }

  void _press() => setState(() => _down = true);
  void _release() => setState(() => _down = false);

  @override
  Widget build(BuildContext context) {
    final primary = widget.primary;
    final enabled = widget.enabled;
    final edge = !enabled ? _offEdge : (primary ? _blueEdge : _grayEdge);
    final ink = !enabled ? _offInk : (primary ? _blue : _grayInk);
    final washColor =
        primary ? const Color(0x1F0F62D6) : const Color(0x12000000);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _press(),
      onTapUp: (_) {
        _release();
        _wash.forward(from: 0);
      },
      onTapCancel: _release,
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _down ? 0.94 : 1,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOutBack,
        child: Container(
          height: 34,
          constraints: const BoxConstraints(minWidth: 54),
          decoration: BoxDecoration(
            color: enabled ? Colors.transparent : _offBg,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: edge, width: 1.4),
          ),
          clipBehavior: Clip.antiAlias,
          // 注意：这里不能用 Stack(fit: StackFit.expand)。
          // 按钮在 Row 里拿到的是「宽度无界」约束，expand 会要求无限宽，
          // debug 直接断言、release 静默不绘制，表现为按钮和标题一起消失。
          // 改为默认 loose + Positioned.fill 铺底色 + alignment 居中文字。
          child: Stack(
            alignment: Alignment.center,
            children: [
              // 铺开→退去 的底色
              Positioned.fill(
                child: AnimatedBuilder(
                  animation: _wash,
                  builder: (_, __) {
                    final t = _wash.value;
                    if (t == 0 || t == 1) return const SizedBox.shrink();
                    final sx = t < 0.6 ? (0.25 + 0.75 * (t / 0.6)) : 1.0;
                    final op = t < 0.6 ? 1.0 : (1 - (t - 0.6) / 0.4);
                    return Opacity(
                      opacity: op.clamp(0.0, 1.0),
                      child: Transform.scale(
                        scaleX: sx,
                        child: Container(color: washColor),
                      ),
                    );
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: ink,
                    height: 1.1,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一行开关的静态配置
class _Sw {
  final String id;
  final String name;
  final String sub;
  final IconData icon;
  final String onCmd;
  final String offCmd;

  const _Sw({
    required this.id,
    required this.name,
    required this.sub,
    required this.icon,
    required this.onCmd,
    required this.offCmd,
  });
}
