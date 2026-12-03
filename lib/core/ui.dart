import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';


/// 居中胶囊轻提示（对齐官方 `wx.showToast`：无遮罩、居中、1~2 秒自动消失）。
///
/// 用法：`R1Toast.show(context, '已发送')` / `R1Toast.show(context, '成功', ok: true)`。
/// 统一走这里，避免各页面各用一套 SnackBar（位置/时长/样式不一致）。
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
    Duration duration = const Duration(milliseconds: 1600),
  }) {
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
    hide();

    final entry = OverlayEntry(
      builder: (_) => IgnorePointer(
        child: SafeArea(
          child: Center(
            child: _ToastBubble(message: message, ok: ok),
          ),
        ),
      ),
    );
    _entry = entry;
    overlay.insert(entry);
    _timer = Timer(duration, hide);
  }
}

class _ToastBubble extends StatelessWidget {
  final String message;
  final bool ok;
  const _ToastBubble({required this.message, required this.ok});

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
      builder: (_, v, child) => Opacity(
        opacity: v,
        child: Transform.scale(scale: 0.94 + 0.06 * v, child: child),
      ),
      child: Material(
        color: Colors.transparent,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
            child: Container(
              // 宽度随内容收缩（13/20 内边距），长文案到 300 自动换行。
              // 旧版写死 minWidth 156 + Row 默认 start 对齐，短文案会贴左。
              constraints: const BoxConstraints(maxWidth: 300),
              padding:
                  const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
              decoration: BoxDecoration(
                // 屏幕正中 · 半透明磨砂
                color: const Color(0xFF101014).withValues(alpha: 0.66),
                borderRadius: BorderRadius.circular(16),
                border:
                    Border.all(color: Colors.white.withValues(alpha: 0.10)),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.20),
                    blurRadius: 24,
                    spreadRadius: 2,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                // 图标 + 文字整体居中（旧版默认 start，是"文字不居中"的根因）
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (ok) ...[
                    const Icon(Icons.check_circle,
                        size: 17, color: Color(0xFF34D399)),
                    const SizedBox(width: 7),
                  ],
                  Flexible(
                    child: Text(
                      message,
                      textAlign: TextAlign.center,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xF2FFFFFF),
                        fontSize: 14,
                        height: 1.45,
                        letterSpacing: 0.2,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
