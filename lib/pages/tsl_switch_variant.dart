import 'package:flutter/material.dart';

/// 保留实现：滑动开关（Switch）版首页行样式（2.2.x）
///
/// 为什么保留：2.3.0 起首页改用「开启 / 关闭」双按钮（方案 C），按钮不承载状态。
/// 后续若要接入**设备开关状态回读**，滑动开关比双按钮更适合表达
/// 「真实状态 + 手动切换」这层语义，届时直接复用本文件即可。
///
/// 当前没有任何路由或页面引用本文件（不会被编译进包），仅作源码留存。
/// 想切回时，把 [TslSwitchTile] 放进 `_card(children: [...])` 里，
/// 并把 `value / onChanged` 接到回读结果上。
///
/// 协议与原实现完全一致：开 `s.onCmd`、关 `s.offCmd`，都走 0xC0 调试通道。
class TslSwitchTile extends StatelessWidget {
  const TslSwitchTile({
    super.key,
    required this.name,
    required this.sub,
    required this.icon,
    required this.value,
    required this.enabled,
    required this.onChanged,
    this.ink = const Color(0xFF111114),
    this.subColor = const Color(0xFF8E8E93),
    this.blue = const Color(0xFF1B7BE0),
    this.disabledColor = const Color(0xFFB0B0B5),
  });

  final String name;
  final String sub;
  final IconData icon;

  /// 外部驱动：本地记录，或设备回读到的真实状态
  final bool value;

  /// 未连接时为 false，开关整体置灰且不可点
  final bool enabled;

  final ValueChanged<bool>? onChanged;
  final Color ink;
  final Color subColor;
  final Color blue;
  final Color disabledColor;

  @override
  Widget build(BuildContext context) {
    final color = enabled ? ink : subColor;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Row(
        children: [
          Icon(icon, size: 22, color: enabled ? blue : const Color(0xFFC7C7CC)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  sub,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: enabled ? subColor : disabledColor,
                  ),
                ),
              ],
            ),
          ),
          Switch(
            value: value,
            onChanged: enabled ? onChanged : null,
          ),
        ],
      ),
    );
  }
}
