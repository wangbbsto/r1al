// 仪表盘页（严格复刻官方 pages/gauge：横屏 HUD 仪表盘）
// 数据源：0xB0 帧由 BleService 解析为 GaugeState 缓存 lastGauge；
// 本页监听 rxFrames 实时刷新，进入 acquireGauge 保持订阅、退出释放。
// 布局/配色逐项对齐官方 gauge.wxss：浅色 #e8eef6 白卡 / 深色 #05070b 半透明卡，
// 6 个 data-block（tl 电机功率 / tr 剩余 / lm 胎压 / rm 电池 / bl 空调 / br 温度℃），
// 中央 220px 速度环（conic 青→紫渐变 + 内圆 + 速度/单位/最高120），
// 顶部状态胶囊（在线点 + 灯图标带 + 两侧转向箭头 + 左外限速圈）+ 表盘上方时间，
// 底部 PRND 挡位胶囊；连点页面横竖屏切换（官方 handlePageTap）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import '../core/proto/gauge_state.dart';
import '../core/proto/opcodes.dart';

/// 官方 gauge 双主题色板（浅色 theme-light / 深色默认）
class _GP {
  const _GP({
    required this.bg,
    required this.decoCyan,
    required this.decoPurple,
    required this.panelBg,
    required this.cardBorder,
    required this.cardLine,
    required this.dotOff,
    required this.onlineDot,
    required this.onlineDotGlow,
    required this.title,
    required this.textStrong,
    required this.textMid,
    required this.textSub,
    required this.textDim,
    required this.ringInner,
    required this.dataBlockBg,
    required this.dataBlockBorder,
    required this.lightOff,
    required this.lightGreen,
    required this.lightBlue,
    required this.lightAmber,
    required this.lightRed,
    required this.lightGray,
    required this.gearActiveText,
    required this.limitBorder,
    required this.speedGlow,
  });

  final Color bg, decoCyan, decoPurple;
  final Color panelBg, cardBorder, cardLine;
  final Color dotOff, onlineDot, onlineDotGlow;
  final Color title, textStrong, textMid, textSub, textDim;
  final Color ringInner, dataBlockBg, dataBlockBorder;
  final Color lightOff, lightGreen, lightBlue, lightAmber, lightRed, lightGray;
  final Color gearActiveText, limitBorder, speedGlow;

  // 渐变环两端（两主题一致）
  static const cyan = Color(0xFF22D3EE);
  static const purple = Color(0xFFA855F7);
}

const _gpLight = _GP(
  bg: Color(0xFFE8EEF6),
  decoCyan: Color(0x1A22D3EE), // rgba(34,211,238,.1)
  decoPurple: Color(0x1AA855F7),
  panelBg: Color(0xEBFFFFFF), // hsla(0,0%,100%,.92)
  cardBorder: Color(0x1F0F172A), // rgba(15,23,42,.12)
  cardLine: Color(0x0D0F172A), // rgba(15,23,42,.05)
  dotOff: Color(0x73647586), // rgba(100,116,139,.45)
  onlineDot: Color(0xFF0891B2),
  onlineDotGlow: Color(0x800891B2),
  title: Color(0xFF0891B2),
  textStrong: Color(0xFF0F172A),
  textMid: Color(0xFF334155),
  textSub: Color(0xFF475569),
  textDim: Color(0xFF64748B),
  ringInner: Colors.white,
  dataBlockBg: Color(0xB8FFFFFF), // hsla(0,0%,100%,.72)
  dataBlockBorder: Color(0x330EA5E9), // rgba(14,165,233,.2)
  lightOff: Color(0xFF94A3B8),
  lightGreen: Color(0xFF16A34A),
  lightBlue: Color(0xFF1D4ED8),
  lightAmber: Color(0xFFB45309),
  lightRed: Color(0xFFDC2626),
  lightGray: Color(0xFF64748B),
  gearActiveText: Colors.white,
  limitBorder: Color(0xFFF97316),
  speedGlow: Color(0x4DF97316),
);

const _gpDark = _GP(
  bg: Color(0xFF05070B),
  decoCyan: Color(0x1A22D3EE),
  decoPurple: Color(0x1AA855F7),
  panelBg: Color(0xD90A101C), // rgba(10,16,28,.85)
  cardBorder: Color(0x1A94A3B8), // rgba(148,163,184,.1)
  cardLine: Color(0x0AFFFFFF), // hsla(0,0%,100%,.04)
  dotOff: Color(0x8094A3B8), // rgba(148,163,184,.5)
  onlineDot: Color(0xFF22D3EE),
  onlineDotGlow: Color(0xCC22D3EE),
  title: Color(0xFF67E8F9),
  textStrong: Color(0xFFF1F5F9),
  textMid: Color(0xFF94A3B8),
  textSub: Color(0xFF94A3B8),
  textDim: Color(0xFF64748B),
  ringInner: Color(0xFF0B1220),
  dataBlockBg: Color(0x6B0F172A), // rgba(15,23,42,.42)
  dataBlockBorder: Color(0x2938BDF8), // rgba(56,189,248,.16)
  lightOff: Color(0xFF94A3B8),
  lightGreen: Color(0xFF22FF60),
  lightBlue: Color(0xFF1B66FF),
  lightAmber: Color(0xFFF0C050),
  lightRed: Color(0xFFFF3B30),
  lightGray: Color(0xFF94A3B8),
  gearActiveText: Color(0xFF062B36),
  limitBorder: Color(0xFFF97316),
  speedGlow: Color(0x66F97316),
);

class GaugePage extends StatefulWidget {
  /// 测试用固定时钟；为空时用系统时间。
  final DateTime? clock;
  const GaugePage({super.key, this.clock});

  @override
  State<GaugePage> createState() => _GaugePageState();
}

class _GaugePageState extends State<GaugePage> with WidgetsBindingObserver {
  StreamSubscription? _rxSub;
  Timer? _clockTimer;
  Timer? _blinkTimer;
  GaugeState _g = GaugeState();
  DateTime _now = DateTime.now();
  bool _portrait = false;
  bool _inited = false;
  bool _turnBlinkOn = false;
  DateTime? _lastTap;

  @override
  void initState() {
    super.initState();
    _now = widget.clock ?? DateTime.now();
    WidgetsBinding.instance.addObserver(this);
    // 官方 forceLandscape：默认横屏
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    unawaited(ble.ble.acquireGauge());
    _rxSub = ble.ble.rxFrames.listen((f) {
      if (f.type == Op.gaugeSub && f.data.length >= 4) {
        if (!_inited && ble.ble.lastGauge != null) _inited = true;
        if (mounted) setState(() => _g = GaugeCodec.parse(f.data));
      }
    });
    if (ble.ble.lastGauge != null) _g = ble.ble.lastGauge!;
    _clockTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted && widget.clock == null) {
        setState(() => _now = DateTime.now());
      }
    });
    // 转向箭头闪烁（官方 turnBlink .6s）
    _blinkTimer = Timer.periodic(const Duration(milliseconds: 600), (_) {
      if (mounted) setState(() => _turnBlinkOn = !_turnBlinkOn);
    });
    ble.ble.connected.addListener(_onConn);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted && widget.clock == null) {
      setState(() => _now = DateTime.now());
    }
  }

  void _onConn() {
    if (!mounted) return;
    setState(() {
      if (!ble.ble.isConnected) {
        _g = GaugeState();
      } else if (ble.ble.lastGauge != null) {
        _g = ble.ble.lastGauge!;
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _rxSub?.cancel();
    _clockTimer?.cancel();
    _blinkTimer?.cancel();
    ble.ble.connected.removeListener(_onConn);
    unawaited(ble.ble.releaseGauge());
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    super.dispose();
  }

  /// 官方 handlePageTap：300ms 内连点切换横竖屏
  void _onTap() {
    final now = DateTime.now();
    if (_lastTap != null &&
        now.difference(_lastTap!) < const Duration(milliseconds: 300)) {
      _lastTap = null;
      setState(() => _portrait = !_portrait);
      SystemChrome.setPreferredOrientations(_portrait
          ? [DeviceOrientation.portraitUp]
          : [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]);
    } else {
      _lastTap = now;
    }
  }

  String _two(int n) => n.toString().padLeft(2, '0');
  String get _clock => '${_two(_now.hour)}:${_two(_now.minute)}';

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final p = dark ? _gpDark : _gpLight;
    // 仪表盘是 HUD：固定字号，不随系统字体缩放（避免块高膨胀导致数据块重叠）
    final mq = MediaQuery.of(context);
    return MediaQuery(
      data: mq.copyWith(textScaler: TextScaler.noScaling),
      child: Scaffold(
      backgroundColor: p.bg,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _onTap,
        child: Stack(
          children: [
            // 背景装饰：中心青色光晕 + 右上紫色光晕（官方 page::before/::after）
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      colors: [p.decoCyan, Colors.transparent],
                      stops: const [0.0, 0.62],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: -60,
              right: -60,
              child: IgnorePointer(
                child: Container(
                  width: 380,
                  height: 380,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [p.decoPurple, Colors.transparent],
                      stops: const [0.0, 0.62],
                    ),
                  ),
                ),
              ),
            ),
            if (!_portrait)
              ..._landscape(p, dark)
            else
              ..._portraitLayout(p, dark),
          ],
        ),
      ),
      ),
    );
  }

  // ==================== 横屏 ====================
  List<Widget> _landscape(_GP p, bool dark) {
    return [
      // 返回钮（官方 nav-back：44px 圆形，左上）
      Positioned(
        left: 16,
        top: 13,
        child: GestureDetector(
          onTap: () => Navigator.of(context).maybePop(),
          child: Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: p.panelBg,
              shape: BoxShape.circle,
              border: Border.all(color: p.cardBorder),
              boxShadow: [
                BoxShadow(color: p.cardLine, blurRadius: 1, spreadRadius: 1),
              ],
            ),
            child: Center(
              child: Transform.rotate(
                angle: math.pi / 4, // chevron rotate(45deg)
                child: Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: p.textMid, width: 3),
                      left: BorderSide(color: p.textMid, width: 3),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      // 顶部状态胶囊（官方 status-bar-wrap：居中、top 14）
      Positioned(
        top: 14,
        left: 0,
        right: 0,
        child: Center(child: _statusBar(p, dark, vp: false)),
      ),
      // 表盘上方时间（官方 center-time：top 18% 中央）
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.only(top: 62),
            child: Text(
              _clock,
              style: TextStyle(
                color: p.textMid,
                                fontSize: 25,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ),
      // 中央速度表（官方 gauge-center：220px、top 52%）
      Positioned(
        left: 0,
        right: 0,
        top: 0,
        bottom: 0,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.only(top: 28, bottom: 26),
            child: _gaugeCenter(p),
          ),
        ),
      ),
      // 6 个数据块（官方 data-block：tl/tr top22%、lm/rm top54%、bl/br bottom14%）
      Positioned(left: 0, right: 0, top: 0, bottom: 0, child: _dataBlocks(p)),
      // 底部挡位（官方 gear-box：bottom 5% 居中）
      Positioned(
        left: 0,
        right: 0,
        bottom: 0,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 22),
            child: _gearBar(p, 30, small: true),
          ),
        ),
      ),
    ];
  }

  // 顶部状态胶囊（官方 status-bar）
  Widget _statusBar(_GP p, bool dark, {required bool vp}) {
    final g = _g;
    final online = ble.ble.isConnected;
    final turn = g.turn;
    final blink = _turnBlinkOn;
    Widget lightItem(IconData icon, Color c, {double? size}) => Icon(
        icon,
        size: size ?? (vp ? 26 : 22),
        color: c,
        shadows: dark && c != p.lightOff
            ? [Shadow(color: c.withValues(alpha: .6), blurRadius: 8)]
            : null);
    final items = <Widget>[
      // 近光 light&1
      if (g.light & 1 != 0) lightItem(Icons.light_mode_outlined, p.lightBlue),
      // 远光 light&2
      if (g.light & 2 != 0) lightItem(Icons.highlight_outlined, p.lightBlue),
      // 示宽灯 light&4
      if (g.light & 4 != 0) lightItem(Icons.flare_outlined, p.lightAmber, size: 24),
      // 位置灯 light&8
      if (g.light & 8 != 0) lightItem(Icons.visibility_outlined, p.lightBlue, size: 20),
      // 灯 bit4 light&16
      if (g.light & 16 != 0) lightItem(Icons.remove_red_eye_outlined, p.lightAmber, size: 20),
      // 制动 light&32
      if (g.light & 32 != 0) lightItem(Icons.brightness_2_outlined, p.lightRed, size: 20),
      // 加热 battHeat（jiare：1绿/2琥珀/3蓝）
      if (g.battHeat != 0)
        lightItem(
            Icons.thermostat_outlined,
            g.battHeat == 1
                ? p.lightGreen
                : (g.battHeat == 2 ? p.lightAmber : p.lightBlue)),
      // AP（apTone：1蓝/2绿/3灰）
      if (g.autoPilot != 0)
        lightItem(
            Icons.assistant_direction_outlined,
            g.autoPilot == 1
                ? p.lightBlue
                : (g.autoPilot == 2 ? p.lightGreen : p.lightGray)),
      // 盲区
      if (g.blindSpot.any((v) => v != 0))
        lightItem(
            Icons.radar_outlined,
            g.blindSpot.any((v) => v == 3)
                ? p.lightRed
                : p.lightAmber,
            size: 20),
    ];

    final strip = Container(
      padding:
          EdgeInsets.symmetric(horizontal: vp ? 8 : 22, vertical: vp ? 5 : 8),
      decoration: BoxDecoration(
        color: p.panelBg,
        borderRadius: BorderRadius.circular(vp ? 14 : 999),
        border: Border.all(color: vp ? p.cardBorder : const Color(0x3322D3EE)),
        boxShadow: [
          BoxShadow(
              color: dark ? const Color(0x1A22D3EE) : const Color(0x1422D3EE),
              blurRadius: 18),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 在线点（官方 status-dot）
          Container(
            width: vp ? 15 : 13,
            height: vp ? 15 : 13,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: online ? p.onlineDot : p.dotOff,
              boxShadow: online
                  ? [BoxShadow(color: p.onlineDotGlow, blurRadius: 10)]
                  : null,
            ),
          ),
          if (items.isNotEmpty) ...[
            Container(
              width: 1,
              height: vp ? 22 : 16,
              color: p.cardLine,
              margin: const EdgeInsets.symmetric(horizontal: 12),
            ),
            ...items,
          ],
        ],
      ),
    );

    return Stack(
      clipBehavior: Clip.none,
      children: [
        strip,
        // 限速圈（官方 status-limit：胶囊左侧外 right:100% margin-right:52px）
        if (!vp)
          Positioned(left: -98, top: -2, child: _speedLimit(p, vp: false)),
        // 转向箭头（官方 status-turn-arrow：胶囊两侧，on 绿色闪烁）
        Positioned(
          left: -46,
          top: 4,
          child: _turnArrow(p, left: true, on: (turn & 1) != 0 && blink),
        ),
        Positioned(
          right: -46,
          top: 4,
          child: _turnArrow(p, left: false, on: (turn & 2) != 0 && blink),
        ),
      ],
    );
  }

  Widget _turnArrow(_GP p, {required bool left, required bool on}) {
    final c = on ? const Color(0xFF22C55E) : const Color(0xFF6B7280);
    return SizedBox(
      width: 34,
      height: 22,
      child: on
          ? Icon(left ? Icons.turn_left : Icons.turn_right,
              size: 26,
              color: c,
              shadows: [
                Shadow(color: c.withValues(alpha: .6), blurRadius: 6)
              ])
          : Icon(left ? Icons.turn_left : Icons.turn_right, size: 26, color: c),
    );
  }

  // 中央速度表（官方 gauge-center：glow + ring conic 渐变 + 内圆 + 值）
  Widget _gaugeCenter(_GP p) {
    final g = _g;
    final pct = g.speedType ? math.min(100, (g.speedRaw / 120 * 100).round()) : 0;
    final speed = g.speed == '- -' ? '--' : g.speed;
    return SizedBox(
      width: 220,
      height: 220,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // gauge-glow 光晕
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [p.decoCyan.withValues(alpha: .8), Colors.transparent],
                  stops: const [0.0, 0.62],
                ),
              ),
            ),
          ),
          // gauge-ring + progress + 内圆
          SizedBox(
            width: 210,
            height: 210,
            child: CustomPaint(painter: _RingPainter(pct: pct, p: p)),
          ),
          // 中央文字（gauge-value + unit + max）
          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(
                    speed,
                    style: TextStyle(
                      color: p.textStrong,
                                            fontSize: 48,
                      fontWeight: FontWeight.w900,
                      height: 1.0,
                      shadows: [Shadow(color: p.speedGlow, blurRadius: 14)],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    g.unit,
                    style: TextStyle(
                      color: p.textSub,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 2,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text('最高 120 km/h',
                  style: TextStyle(color: p.textDim, fontSize: 9)),
            ],
          ),
        ],
      ),
    );
  }

  // 6 个数据块
  Widget _dataBlocks(_GP p) {
    final g = _g;
    // 官方 data-block：固定 230px 宽，绝对定位由外部 Positioned 决定
    // compact：矮屏（逻辑高 < 640）自动缩小字号/间距，保证 22%/54%/14% 三档不重叠
    Widget block(String title, List<Widget> body, {required bool compact}) {
      return Container(
        width: 230,
        padding: EdgeInsets.symmetric(
            horizontal: compact ? 10 : 12, vertical: compact ? 6 : 8),
        decoration: BoxDecoration(
          color: p.dataBlockBg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: p.dataBlockBorder),
          boxShadow: [
            BoxShadow(
                color: const Color(0x140F172A),
                blurRadius: 16,
                offset: const Offset(0, 4)),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(title,
                style: TextStyle(
                    color: p.title,
                    fontSize: compact ? 9 : 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: compact ? 1.5 : 2)),
            SizedBox(height: compact ? 2 : 4),
            ...body,
          ],
        ),
      );
    }

    // 行：大字 value(+unit) + 小字 label 或 "label unit"
    Widget rowBig(String value, String label,
        {String? unit, bool danger = false, bool compact = false}) {
      return Padding(
        padding: EdgeInsets.only(top: compact ? 1 : 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(value,
                style: TextStyle(
                    color: danger ? p.lightRed : p.textStrong,
                    fontSize: compact ? 16 : 20,
                    fontWeight: FontWeight.w900)),
            const SizedBox(width: 4),
            Text(unit == null ? label : '$label $unit',
                style: TextStyle(
                    color: danger ? p.lightRed : p.textSub,
                    fontSize: compact ? 9 : 10)),
          ],
        ),
      );
    }

    // 官方绝对定位：tl/tr top:22%、lm/rm top:54% 且 translateY(-50%)、bl/br bottom:14%
    return LayoutBuilder(builder: (context, cons) {
      final h = cons.maxHeight;
      final compact = h < 640;

      // 官方胎压块：2×2 格，每格一行温度（-40℃ 大字），压力 <2 时红色警示
      final tires = <Widget>[];
      for (final (name, i) in const [('左前', 0), ('右前', 1), ('左后', 2), ('右后', 3)]) {
        final pr = i < g.pressures.length ? g.pressures[i] : '-';
        final tp = i < g.brakeTemp.length ? g.brakeTemp[i] : -40;
        final low = pr != '-' &&
            pr != '0' &&
            double.tryParse(pr) != null &&
            double.parse(pr) < 2;
        tires.add(Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name,
                  style: TextStyle(
                      color: p.textDim,
                      fontSize: compact ? 7 : 9,
                      fontWeight: FontWeight.w600)),
              Text('$tp℃',
                  style: TextStyle(
                      color: low ? p.lightRed : p.textStrong,
                      fontSize: compact ? 11 : 18,
                      fontWeight: FontWeight.w900)),
            ],
          ),
        ));
      }

      return Stack(
        children: [
          // 左列三块：等距 Column，间距与右列完全一致；left 44 往中间靠
          Positioned(
              left: 44,
              top: h * 0.16,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  block('电机功率', [
                    rowBig('${g.frontKw}', '前 KW', compact: compact),
                    rowBig('${g.rearKw}', '后 KW', compact: compact),
                  ], compact: compact),
                  SizedBox(height: compact ? 22 : 38),
                  block('胎压', [
                    Row(children: tires.take(2).toList()),
                    SizedBox(height: compact ? 2 : 4),
                    Row(children: tires.skip(2).toList()),
                  ], compact: compact),
                  SizedBox(height: compact ? 22 : 38),
                  block('空调', [
                    rowBig('${g.evapWatts}', '功率 W', compact: compact),
                    rowBig('${g.hvacBlowerRpm}', '转速 RPM', compact: compact),
                  ], compact: compact),
                ],
              )),
          // 右列三块：等距 Column，间距与左列一致；right 44 往中间靠
          Positioned(
              right: 44,
              top: h * 0.16,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  block('剩余', [
                    rowBig(_compact(g.remainRange), '里程', compact: compact),
                    rowBig(_compact(g.batteryPercent), '电量', compact: compact),
                  ], compact: compact),
                  SizedBox(height: compact ? 22 : 38),
                  block('电池', [
                    rowBig(_compact(g.batteryTemp), '电池温度', compact: compact),
                    rowBig(_compact(g.odometer), '总里程', compact: compact),
                  ], compact: compact),
                  SizedBox(height: compact ? 22 : 38),
                  block('温度 ℃', [
                    rowBig(_compact(g.ambient), '车外', compact: compact),
                    rowBig(_compact(g.cabinTemp), '车内', compact: compact),
                  ], compact: compact),
                ],
              )),
        ],
      );
    });
  }

  // 底部挡位（官方 gear-box：胶囊 + 圆点）
  Widget _gearBar(_GP p, double size, {required bool small}) {
    final g = _g;
    final activeText = p.gearActiveText;
    Widget item(String label, String gv) {
      final on = g.gearLabel == gv;
      return Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: on ? null : p.cardLine,
          gradient: on
              ? const LinearGradient(
                  colors: [_GP.cyan, _GP.purple],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                )
              : null,
          boxShadow: on
              ? [BoxShadow(color: const Color(0x9922D3EE), blurRadius: 16)]
              : null,
        ),
        child: Text(label,
            style: TextStyle(
                fontSize: small ? 15 : 24,
                fontWeight: FontWeight.w900,
                color: on ? activeText : p.textDim)),
      );
    }

    return Container(
      padding: EdgeInsets.symmetric(horizontal: 18, vertical: small ? 8 : 10),
      decoration: BoxDecoration(
        color: p.panelBg,
        borderRadius: BorderRadius.circular(small ? 999 : 28),
        border: Border.all(color: p.cardBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          item('P', 'P'),
          const SizedBox(width: 12),
          item('R', 'R'),
          const SizedBox(width: 12),
          item('N', 'N'),
          const SizedBox(width: 12),
          item('D', 'D'),
        ],
      ),
    );
  }

  // 紧凑值：去掉空格（官方截图 "285km"、"0.0km" 紧凑）
  String _compact(String v) => v.replaceAll(' ', '');

  // ==================== 竖屏（官方 view-portrait）====================
  List<Widget> _portraitLayout(_GP p, bool dark) {
    final g = _g;
    return [
      Positioned(
        top: 12,
        left: 0,
        right: 0,
        child: Center(child: _statusBar(p, dark, vp: true)),
      ),
      // 限速圈（官方 speed-limit--vp：右上）
      Positioned(
        top: 15,
        right: 16,
        child: _speedLimit(p, vp: true),
      ),
      // 时间（center-time--vp）
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.only(top: 67),
            child: Text(_clock,
                style: TextStyle(
                    color: p.textStrong,
                                        fontSize: 18,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()])),
          ),
        ),
      ),
      // vp-gauge 中央
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.only(top: 130),
            child: _gaugeCenter(p),
          ),
        ),
      ),
      // vp-bottom 卡片列
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        bottom: 0,
        child: Padding(
          padding: const EdgeInsets.only(top: 320),
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            children: [
              _vpCard(p, '电机功率', [
                _vpRow(p, '${g.frontKw}', '前 KW'),
                _vpRow(p, '${g.rearKw}', '后 KW'),
              ]),
              _vpCard(p, '胎压', [
                Row(children: [
                  for (final (name, i) in const [('左前', 0), ('右前', 1)])
                    Expanded(child: _tireVp(p, name, i)),
                ]),
                Row(children: [
                  for (final (name, i) in const [('左后', 2), ('右后', 3)])
                    Expanded(child: _tireVp(p, name, i)),
                ]),
              ]),
              _vpCard(p, '空调', [
                _vpRow(p, '${g.evapWatts}', '功率 W'),
                _vpRow(p, '${g.hvacBlowerRpm}', '转速 RPM'),
              ]),
              _vpCard(p, '剩余', [
                _vpRow(p, _compact(g.remainRange), '里程'),
                _vpRow(p, _compact(g.batteryPercent), '电量'),
              ]),
              _vpCard(p, '电池', [
                _vpRow(p, _compact(g.batteryTemp), '电池温度'),
                _vpRow(p, _compact(g.odometer), '总里程'),
              ]),
              _vpCard(p, '温度 ℃', [
                _vpRow(p, _compact(g.ambient), '车外'),
                _vpRow(p, _compact(g.cabinTemp), '车内'),
              ]),
            ],
          ),
        ),
      ),
      // vp-gear 底部
      Positioned(
        left: 0,
        right: 0,
        bottom: 12,
        child: Center(child: _gearBar(p, 46, small: false)),
      ),
    ];
  }

  Widget _vpCard(_GP p, String title, List<Widget> rows) {
    return Container(
      width: 230,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: p.dataBlockBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.dataBlockBorder),
        boxShadow: [
          BoxShadow(
              color: const Color(0x140F172A),
              blurRadius: 16,
              offset: const Offset(0, 4)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              style: TextStyle(
                  color: p.title,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 2)),
          ...rows,
        ],
      ),
    );
  }

  Widget _vpRow(_GP p, String value, String label) {
    return Padding(
      padding: const EdgeInsets.only(top: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(value,
              style: TextStyle(
                  color: p.textStrong,
                                    fontSize: 20,
                  fontWeight: FontWeight.w900)),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(color: p.textSub, fontSize: 10)),
        ],
      ),
    );
  }

  Widget _tireVp(_GP p, String name, int i) {
    final g = _g;
    final pr = i < g.pressures.length ? g.pressures[i] : '-';
    final tp = i < g.brakeTemp.length ? g.brakeTemp[i] : -40;
    final low = pr != '-' &&
        pr != '0' &&
        double.tryParse(pr) != null &&
        double.parse(pr) < 2;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(name,
            style: TextStyle(
                color: p.textDim, fontSize: 9, fontWeight: FontWeight.w600)),
        Text('$tp℃',
            style: TextStyle(
                color: low ? p.lightRed : p.textStrong,
                fontSize: 18,
                fontWeight: FontWeight.w900)),
      ],
    );
  }

  // 限速圈（官方 speed-limit：橙圈，横屏在状态胶囊左侧外）
  Widget _speedLimit(_GP p, {required bool vp}) {
    final g = _g;
    return Container(
      width: vp ? 34 : 46,
      height: vp ? 34 : 46,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: p.ringInner,
        border: Border.all(color: p.limitBorder, width: vp ? 2 : 3),
        boxShadow: [BoxShadow(color: p.speedGlow, blurRadius: 14)],
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text('限速',
              style: TextStyle(
                  color: p.textSub,
                  fontSize: vp ? 6 : 8,
                  fontWeight: FontWeight.w600)),
          Text('${g.speedLimit > 0 ? g.speedLimit : '--'}',
              style: TextStyle(
                  color: p.textStrong,
                                    fontSize: vp ? 12 : 15,
                  fontWeight: FontWeight.w900)),
        ],
      ),
    );
  }
}

/// 速度环（官方 gauge-progress conic：起点 9 点，透明到 pct，青→紫渐变）
class _RingPainter extends CustomPainter {
  final int pct;
  final _GP p;
  _RingPainter({required this.pct, required this.p});

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final R = size.shortestSide / 2;
    // gauge-ring 外圈
    final border = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = const Color(0x3322D3EE);
    canvas.drawCircle(c, R - 1, border);
    // gauge-progress 渐变带（inset 7px）
    final ringR = R - 7;
    final ringRect = Rect.fromCircle(center: c, radius: ringR);
    final sweep = 2 * math.pi * (pct / 100.0);
    if (sweep > 0.01) {
      final grad = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 14
        ..strokeCap = StrokeCap.round
        ..shader = SweepGradient(
          startAngle: math.pi, // 官方 from -90deg = 9 点方向
          endAngle: math.pi + 2 * math.pi,
          colors: const [_GP.cyan, _GP.purple],
        ).createShader(ringRect);
      canvas.drawArc(ringRect, math.pi, sweep, false, grad);
    }
    // 内圆（gauge-progress::after：inset 12px，ring-inner）
    final innerR = R - 12;
    canvas.drawCircle(c, innerR, Paint()..color = p.ringInner);
    // 内阴影
    canvas.drawCircle(
        c,
        innerR,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..shader = RadialGradient(
            colors: const [Color(0x00000000), Color(0x59000000)],
            stops: const [0.78, 1.0],
          ).createShader(Rect.fromCircle(center: c, radius: innerR)));
  }

  @override
  bool shouldRepaint(covariant _RingPainter old) =>
      old.pct != pct || old.p != p;
}
