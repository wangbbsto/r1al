import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/theme.dart';

/// 蓝牙按钮 / 蓝牙配对共用页头：浅蓝渐变背景 + 白色悬浮页头 + 连接状态条。
class BlePageChrome extends StatelessWidget {
  final Widget child;
  const BlePageChrome({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final dark = R1Theme.isDark;
    return Scaffold(
      backgroundColor: R1Theme.bg,
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomCenter,
            colors: dark
                ? const [Color(0xFF071018), Color(0xFF05070B)]
                : const [
                    Color(0xFFEAF7FD),
                    Color(0xFFEDF0FC),
                    Color(0xFFEDF3FA),
                  ],
          ),
        ),
        child: SafeArea(bottom: false, child: child),
      ),
    );
  }
}

class BlePageHeader extends StatelessWidget {
  final String title;
  final String subtitle;
  final IconData icon;
  final VoidCallback? onBack;
  const BlePageHeader({
    super.key,
    required this.title,
    required this.subtitle,
    required this.icon,
    this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    final dark = R1Theme.isDark;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.fromLTRB(10, 12, 14, 12),
      decoration: BoxDecoration(
        color: dark
            ? R1Theme.card.withValues(alpha: 0.94)
            : Colors.white.withValues(alpha: 0.94),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: R1Theme.line.withValues(alpha: 0.55)),
        boxShadow: [
          BoxShadow(
            color:
                const Color(0xFF0F172A).withValues(alpha: dark ? 0.30 : 0.05),
            blurRadius: 22,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Row(
        children: [
          _BackCircle(onTap: onBack ?? () => Navigator.maybePop(context)),
          const SizedBox(width: 8),
          Container(
            width: 62,
            height: 62,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: dark
                    ? [
                        const Color(0xFF22D3EE).withValues(alpha: 0.20),
                        const Color(0xFF38BDF8).withValues(alpha: 0.10),
                      ]
                    : const [Color(0xFFE7FAFF), Color(0xFFC9F1FF)],
              ),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Icon(icon,
                size: icon == Icons.keyboard_arrow_left_rounded ? 40 : 32,
                color: const Color(0xFF23BDE5)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 17,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                        color: R1Theme.main)),
                const SizedBox(height: 5),
                Text(subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 12.5, height: 1.25, color: R1Theme.sub)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _BackCircle extends StatelessWidget {
  final VoidCallback onTap;
  const _BackCircle({required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: R1Theme.isDark ? R1Theme.card : Colors.white,
      shape: const CircleBorder(),
      elevation: 0,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: R1Theme.line.withValues(alpha: 0.65)),
            boxShadow: [
              BoxShadow(
                color: const Color(0xFF0F172A)
                    .withValues(alpha: R1Theme.isDark ? 0.20 : 0.06),
                blurRadius: 10,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child:
              Icon(Icons.chevron_left_rounded, size: 27, color: R1Theme.main),
        ),
      ),
    );
  }
}

class BleStatusPill extends StatelessWidget {
  final bool connected;
  final String text;
  const BleStatusPill({super.key, required this.connected, required this.text});

  @override
  Widget build(BuildContext context) {
    final color = connected ? R1Theme.greenBright : R1Theme.swoff;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14),
      height: 46,
      decoration: BoxDecoration(
        color: R1Theme.isDark
            ? R1Theme.card.withValues(alpha: 0.92)
            : Colors.white.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: R1Theme.line.withValues(alpha: 0.48)),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0F172A)
                .withValues(alpha: R1Theme.isDark ? 0.24 : 0.035),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              boxShadow: connected
                  ? [
                      BoxShadow(
                          color: color.withValues(alpha: 0.45),
                          blurRadius: 8,
                          spreadRadius: 1),
                    ]
                  : null,
            ),
          ),
          const SizedBox(width: 10),
          Text(text,
              style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: R1Theme.main)),
          const Spacer(),
          Transform.rotate(
            angle: math.pi / 4,
            child: Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(
                color: const Color(0xFF67DCEB).withValues(alpha: 0.85),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(width: 2),
        ],
      ),
    );
  }
}

/// 页面通用软按钮（浅灰底，深色字）。
class BleSoftButton extends StatelessWidget {
  final String text;
  final bool enabled;
  final VoidCallback onTap;
  const BleSoftButton({
    super.key,
    required this.text,
    required this.onTap,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: Material(
        color: R1Theme.isDark ? R1Theme.cardSoft : const Color(0xFFF1F4F9),
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: enabled ? onTap : null,
          child: SizedBox(
            height: 42,
            child: Center(
              child: Text(text,
                  style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: R1Theme.main)),
            ),
          ),
        ),
      ),
    );
  }
}
