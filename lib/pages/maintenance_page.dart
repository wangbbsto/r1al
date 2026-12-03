import 'package:flutter/material.dart';

import '../core/theme.dart';
import 'debug_page.dart';
import 'seatbelt_probe_page.dart';

/// 调试与维护入口（对齐官方 pages/maintenance）：
/// 数据调试 + 安全带采集实验 两个宫格。
class MaintenancePage extends StatelessWidget {
  const MaintenancePage({super.key});

  @override
  Widget build(BuildContext context) {
    final items = [
      (
        '数据调试',
        '查看收发原始帧',
        Icons.terminal,
        const [Color(0xFF22D3EE), Color(0xFF0EA5E9)],
        () => Navigator.push(context,
            MaterialPageRoute(builder: (_) => const DebugPage())),
      ),
      (
        '安全带采集实验',
        '临时采集 CAN 并复制报告',
        Icons.airline_seat_recline_extra,
        const [Color(0xFFA855F7), Color(0xFF6366F1)],
        () => Navigator.push(context,
            MaterialPageRoute(builder: (_) => const SeatbeltProbePage())),
      ),
    ];
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('调试与维护',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
      ),
      body: SafeArea(
        child: GridView.count(
          padding: const EdgeInsets.all(16),
          crossAxisCount: 2,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: 1.15,
          children: [
            for (final (name, desc, icon, colors, onTap) in items)
              _tile(context, name, desc, icon, colors, onTap),
          ],
        ),
      ),
    );
  }

  Widget _tile(BuildContext context, String name, String desc, IconData icon,
      List<Color> colors, VoidCallback onTap) {
    return R1Pressable(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          gradient: LinearGradient(colors: colors, begin: Alignment.topLeft, end: Alignment.bottomRight),
          boxShadow: [
            BoxShadow(
              color: colors.first.withValues(alpha: 0.35),
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, color: Colors.white, size: 26),
              const Spacer(),
              Text(name,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w700)),
              const SizedBox(height: 2),
              Text(desc,
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis),
            ],
          ),
        ),
      ),
    );
  }
}
