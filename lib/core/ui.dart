import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 居中提示卡（对齐《提示卡（居中提醒）弹出动画·制作要点》定稿规范）。
///
/// 三段独立时间线叠加（不是简单淡入淡出）：
/// | 段 | 视觉 | 时长 | 曲线 |
/// | 入场缩放 | 0.86 → 1（带过冲） | 400ms | Cubic(0.18,1.6,0.42,1.0) |
/// | 入场透明度 | 0 → 1（只占前段） | 160ms | 线性（由 400ms 控制器按 t/0.4 映射） |
/// | 勾/叉描线 | 延迟 80ms + 400ms | 480ms 控制器 | 线性按路径长度 |
/// | 进度条 | 1 → 0，从左退 | 1550ms | 线性 |
/// | 停留 | 全展开 | 到 1600ms | — |
/// | 收起 | 反向播放入场 | 400ms | 同入场 |
///
/// 用法：`R1Toast.show(context, '已发送')` / `R1Toast.show(context, '刷写失败',
/// subtitle: '0x53 开始重试 10 次无响应')`。
class R1Toast {
  R1Toast._();

  static OverlayEntry? _entry;
  static Timer? _timer;
  static String _lastMsg = '';
  static DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);

  static void hide() {
    _timer?.cancel();
    _timer = null;
    final e = _entry;
    _entry = null;
    if (e != null && e.mounted) e.remove();
  }

  static void show(
    BuildContext context,
    String message, {
    bool ok = false,
    String? subtitle,

    /// 失败类 950ms、成功类 700ms（更利落，一眼即收）
    bool err = false,
    Duration? duration,
  }) {
    final d = duration ?? Duration(milliseconds: err ? 950 : 700);
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    // 同内容防抖：2s 内重复触发同一提示直接忽略，
    // 避免自动连接/认证回调反复弹窗造成"常驻不消失"。
    final now = DateTime.now();
    if (_lastMsg == message &&
        now.difference(_lastAt) < const Duration(milliseconds: 2000)) {
      return;
    }
    _lastMsg = message;
    _lastAt = now;
    // 字体必须取自调用方（页面）上下文：entry 建在 root Overlay 上，
    // 那一层的 Theme 不一定带 fontFamily，取到 null 会回退成方块/黄下划线。
    //
    // 但调用方的样式也可能是「根部 errorTextStyle」（MaterialApp 在 Navigator
    // 之上注入的那套：monospace + 黄色双下划线），页面 State 的 context 就在
    // 它下面。只要调用方样式里 decoration 为空，就会把这套黄线继承进卡片，
    // 表现为文字下方一道黄色双线。这里统一洗掉，并且不让 mono 字体漏进来。
    var base = DefaultTextStyle.of(context).style;
    if (base.fontFamily == 'monospace') {
      base = base.copyWith(
        fontFamily: Theme.of(context).textTheme.bodyMedium?.fontFamily,
      );
    }
    base = base.copyWith(
      decoration: TextDecoration.none,
      decorationColor: Colors.transparent,
      decorationStyle: TextDecorationStyle.solid,
    );
    hide();

    final entry = OverlayEntry(
      builder: (_) => _ToastHost(
        message: message,
        subtitle: subtitle,
        ok: ok,
        baseStyle: base,
        dwell: d,
        onDismissed: () {
          final e = _entry;
          if (e != null && e.mounted) e.remove();
          if (identical(_entry, e)) _entry = null;
        },
      ),
    );
    _entry = entry;
    overlay.insert(entry);
  }
}

/// 曲线 / 尺寸 / 颜色常量区（复用到其他页面时整块复制）
const Curve _kToastCurve = Cubic(0.18, 1.6, 0.42, 1.0);
const int _kScaleMs = 320;
const int _kTickMs = 380;
const int _kTickDelayMs = 80;
const int _kBarMs = 1100;
const double _kToastMinW = 168;
const double _kToastMaxW = 300;

class _ToastHost extends StatefulWidget {
  final String message;
  final String? subtitle;
  final bool ok;
  final TextStyle baseStyle;
  final Duration dwell;
  final VoidCallback? onDismissed;

  const _ToastHost({
    required this.message,
    required this.subtitle,
    required this.ok,
    required this.baseStyle,
    required this.dwell,
    this.onDismissed,
  });

  @override
  State<_ToastHost> createState() => _ToastHostState();
}

class _ToastHostState extends State<_ToastHost> with TickerProviderStateMixin {
  late final AnimationController _in = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: _kScaleMs),
  );
  late final AnimationController _tick = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: _kTickMs),
  );
  late final AnimationController _bar = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: _kBarMs),
  );
  late final Animation<double> _scale =
      CurvedAnimation(parent: _in, curve: _kToastCurve);

  Timer? _dwellTimer;

  @override
  void initState() {
    super.initState();
    _play();
  }

  void _play() {
    _in.forward(from: 0);
    _tick.forward(from: 0);
    _bar.forward(from: 0);
    _dwellTimer?.cancel();
    // 规范：展开停留到 1600ms 开始收起；收起只播 reverse，不再起第二个控制器。
    _dwellTimer = Timer(widget.dwell, _dismiss);
  }

  void _dismiss() {
    if (!mounted) return;
    _dwellTimer?.cancel();
    _dwellTimer = null;
    _in.reverse().whenComplete(() {
      if (mounted) widget.onDismissed?.call();
    });
  }

  @override
  void dispose() {
    _dwellTimer?.cancel();
    _in.dispose();
    _tick.dispose();
    _bar.dispose();
    super.dispose();
  }

  /// 预估算宽度：CJK 记 15px，ASCII 记 8.2px，再加左右内边距 48。
  double get _width {
    var w = 0.0;
    for (final r in widget.message.runes) {
      w += (r >= 0x2E80) ? 15.6 : 8.6;
    }
    return (w + 52).clamp(_kToastMinW, _kToastMaxW).toDouble();
  }

  @override
  Widget build(BuildContext context) {
    // Overlay 层拿不到页面 Scaffold 的配色，按 MaterialApp 主题亮度判断
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 提示卡挂在 root Overlay 上，拿不到页面 Scaffold 的 DefaultTextStyle，
    // 因此在 show() 时把调用方样式整份带下来（见 _ToastHost.baseStyle），
    // 保证字体族与页面完全一致（否则测试环境/部分机型回退成方块）。

    // 半透明提示卡（玻璃感）：深色 92%、浅色 88%
    final cardBg = dark
        ? const Color(0xFF14181F).withValues(alpha: 0.92)
        : const Color(0xFFFFFFFF).withValues(alpha: 0.88);
    final titleC = dark ? const Color(0xFFF2F4F8) : const Color(0xFF14171D);
    final subC = dark ? const Color(0xFF9AA2AE) : const Color(0xFF868C97);
    final ringBg = widget.ok
        ? (dark ? const Color(0xFF16301F) : const Color(0xFFE9F6EC))
        : (dark ? const Color(0xFF232A34) : const Color(0xFFEFF1F5));
    final iconC = widget.ok
        ? (dark ? const Color(0xFF34D399) : const Color(0xFF1FA34A))
        : (dark ? const Color(0xFFA6AEBB) : const Color(0xFF5B6370));
    final trackC = dark ? const Color(0xFF232A34) : const Color(0xFFEDEFF3);
    final fillC = dark ? const Color(0xFF3A4351) : const Color(0xFFC9CFDA);

    return IgnorePointer(
      child: SafeArea(
        child: DefaultTextStyle.merge(
          style: widget.baseStyle,
          child: Center(
            child: AnimatedBuilder(
              animation: _in,
              builder: (_, child) {
                // 透明度按 t/0.4 映射：前 160ms 淡入，之后恒为 1；
                // 反播时前 160ms 归零、缩放继续走完剩余 240ms，天然等价 CSS 的
                // 0.16s 淡出 + 0.40s 缩放回退。
                final opacity = (_in.value / 0.4).clamp(0.0, 1.0);
                return Opacity(
                  opacity: opacity,
                  child: Transform.scale(scale: _scale.value, child: child),
                );
              },
              child: Container(
                width: _width,
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(20),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF0C101A).withValues(alpha: 0.40),
                      blurRadius: 60,
                      spreadRadius: -18,
                      offset: const Offset(0, 24),
                    ),
                    BoxShadow(
                      color: const Color(0xFF121418).withValues(alpha: 0.05),
                      blurRadius: 0,
                      spreadRadius: 1,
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
                        color: ringBg,
                        shape: BoxShape.circle,
                      ),
                      child: AnimatedBuilder(
                        animation: _tick,
                        builder: (_, __) => CustomPaint(
                          size: const Size.square(42),
                          painter: _StrokePainter(
                            // 延迟 80ms 在控制器里建模，禁止 initState + Future.delayed
                            progress:
                                ((_tick.value * _kTickMs - _kTickDelayMs) /
                                        (_kTickMs - _kTickDelayMs))
                                    .clamp(0.0, 1.0),
                            ok: widget.ok,
                            color: iconC,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      widget.message,
                      textAlign: TextAlign.center,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        height: 1.2,
                        letterSpacing: 0.3,
                        fontWeight: FontWeight.w600,
                        color: titleC,
                        // 防止根部 errorTextStyle 的黄色双下划线透上来
                        decoration: TextDecoration.none,
                      ),
                    ),
                    if (widget.subtitle != null &&
                        widget.subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        widget.subtitle!,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.45,
                          letterSpacing: 0.2,
                          color: subC,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    SizedBox(
                      height: 2,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: Stack(
                          children: [
                            Positioned.fill(child: ColoredBox(color: trackC)),
                            Positioned.fill(
                              child: AnimatedBuilder(
                                animation: _bar,
                                builder: (_, __) => FractionallySizedBox(
                                  // 必须显式 centerLeft：默认 center 会两端对称收缩
                                  alignment: Alignment.centerLeft,
                                  widthFactor: 1 - _bar.value,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: fillC,
                                      borderRadius: BorderRadius.circular(2),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 勾 / 感叹号描线：按路径长度线性绘制。
class _StrokePainter extends CustomPainter {
  final double progress;
  final bool ok;
  final Color color;

  const _StrokePainter({
    required this.progress,
    required this.ok,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0) return;
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.38
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    // 画布 22×22 居中放到 42×42 圆环里
    canvas.save();
    canvas.translate((size.width - 22) / 2, (size.height - 22) / 2);

    if (ok) {
      final path = Path()
        ..moveTo(4.6, 11.6)
        ..lineTo(9.0, 16.0)
        ..lineTo(17.4, 6.4);
      final total = _length(path);
      canvas.drawPath(_partial(path, total * progress), p);
    } else {
      final stem = Path()
        ..moveTo(11, 6.2)
        ..lineTo(11, 12.4);
      final total = _length(stem);
      canvas.drawPath(_partial(stem, total * progress), p);
      // 圆点在线段画完后浮现
      final dotT = ((progress - 0.82) / 0.18).clamp(0.0, 1.0);
      if (dotT > 0) {
        canvas.drawCircle(
          const Offset(11, 15.9),
          1.35 * dotT,
          Paint()..color = color,
        );
      }
    }
    canvas.restore();
  }

  static double _length(Path path) {
    var total = 0.0;
    for (final m in path.computeMetrics()) {
      total += m.length;
    }
    return total;
  }

  static Path _partial(Path path, double len) {
    final out = Path();
    var left = len;
    for (final m in path.computeMetrics()) {
      if (left <= 0) break;
      final take = math.min(m.length, left);
      out.addPath(m.extractPath(0, take), Offset.zero);
      left -= take;
    }
    return out;
  }

  @override
  bool shouldRepaint(covariant _StrokePainter old) =>
      old.progress != progress || old.ok != ok || old.color != color;
}
