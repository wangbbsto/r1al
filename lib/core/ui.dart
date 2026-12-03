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
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 10, sigmaY: 10),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 300),
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
            decoration: BoxDecoration(
              color: const Color(0xA8101014), // #101014 · 66%
              border: Border.all(color: const Color(0x1AFFFFFF)), // 10% 白边
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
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
                      fontWeight: FontWeight.w500,
                      letterSpacing: .2,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
