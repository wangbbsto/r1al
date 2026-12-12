import 'package:flutter/material.dart';

import '../core/theme.dart';

/// 四页统一设计套件（氛围灯 / 电池状态 / 快捷指令 / 场景开关）。
///
/// 原则：
/// - 所有颜色取 [R1Theme]，浅色/深色随 `R1Theme.applyDark` 自动切换，页面里不再写死色值；
/// - 交互元素只用 App 已有的三种形态：主操作 = FilledButton（主色底、圆角 12、15/w700）；
///   次操作 = 软按钮（cardSoft 底、圆角 12、13.5/w600）；可选项 = 字段块（卡底 + 1px 边 + 圆角 10）；
/// - 不再使用胶囊（pill / StadiumBorder），避免文字被挤成两行还被裁掉。

class Rv {
  Rv._();

  static double get radius => R1Theme.radius;

  /// 页面底色
  static Color get bg => R1Theme.bg;
  static Color get card => R1Theme.card;
  static Color get soft => R1Theme.cardSoft;
  static Color get main => R1Theme.main;
  static Color get sub => R1Theme.sub;
  static Color get pri => R1Theme.pri;
  static Color get pri2 => R1Theme.pri2;
  static Color get line => R1Theme.line;
  static Color get line2 => R1Theme.line2;
  static Color get green => R1Theme.green;
  static Color get danger => R1Theme.danger;
  static Color get warn => R1Theme.warn;
  static Color get swon => R1Theme.swon;
  static Color get swoff => R1Theme.swoff;

  /// 主色淡底（选中态 / 编号徽标）
  static Color get priSoft =>
      pri.withValues(alpha: R1Theme.isDark ? 0.16 : 0.10);

  /// 危险淡底
  static Color get dangerSoft => danger.withValues(alpha: 0.12);
}

/// 卡片：卡底 + 1px 边 + 圆角 12（无重阴影，和 App 里 Card 一致）
class RvCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final VoidCallback? onTap;
  final Color? color;
  final Color? border;

  const RvCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.margin,
    this.onTap,
    this.color,
    this.border,
  });

  @override
  Widget build(BuildContext context) {
    final body = Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: color ?? Rv.card,
        borderRadius: BorderRadius.circular(Rv.radius),
        border: Border.all(color: border ?? Rv.line2),
      ),
      child: child,
    );
    final wrapped =
        margin == null ? body : Padding(padding: margin!, child: body);
    if (onTap == null) return wrapped;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(Rv.radius),
        onTap: onTap,
        child: wrapped,
      ),
    );
  }
}

/// 页面标题条：透明底 + 大字标题 + 右侧动作（App 的 AppBar 视觉）
class RvHeader extends StatelessWidget {
  final String title;
  final VoidCallback? onBack;
  final List<Widget> actions;

  const RvHeader({
    super.key,
    required this.title,
    this.onBack,
    this.actions = const [],
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 56,
      child: Row(
        children: [
          if (onBack != null)
            InkResponse(
              onTap: onBack,
              radius: 22,
              child: Padding(
                padding: const EdgeInsets.only(right: 6, top: 4, bottom: 4),
                child: Icon(Icons.chevron_left, size: 28, color: Rv.pri),
              ),
            ),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 21,
                height: 1.2,
                fontWeight: FontWeight.w800,
                color: Rv.main,
              ),
            ),
          ),
          ...actions,
        ],
      ),
    );
  }
}

/// 小图标按钮（刷新 / 更多），40×40，cardSoft 底
class RvIconBtn extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final Color? color;

  const RvIconBtn(this.icon, {super.key, this.onTap, this.tooltip, this.color});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip ?? '',
      child: Material(
        color: Rv.soft,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: SizedBox(
            width: 38,
            height: 38,
            child: Icon(icon, size: 19, color: color ?? Rv.sub),
          ),
        ),
      ),
    );
  }
}

/// 主操作按钮（App 主按钮视觉：主色底、圆角 12、15/w700）
/// 自绘而非 FilledButton：Material 按钮的 textStyle 会覆盖字体族，
/// 中文在测试/无 fallback 环境会掉成方块。
class RvPrimaryBtn extends StatelessWidget {
  final String text;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool enabled;
  final double height;

  const RvPrimaryBtn(
    this.text, {
    super.key,
    this.icon,
    this.onTap,
    this.enabled = true,
    this.height = 48,
  });

  @override
  Widget build(BuildContext context) {
    final fg = R1Theme.isDark ? const Color(0xFF04222B) : Colors.white;
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: Material(
        color: enabled ? Rv.pri : Rv.soft,
        borderRadius: BorderRadius.circular(Rv.radius),
        child: InkWell(
          borderRadius: BorderRadius.circular(Rv.radius),
          onTap: enabled ? onTap : null,
          child: SizedBox(
            height: height,
            width: double.infinity,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 19, color: enabled ? fg : Rv.sub),
                  const SizedBox(width: 6),
                ],
                Text(text,
                    style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: enabled ? fg : Rv.sub)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 紧凑主按钮（标题栏“保存”）
class RvCompactBtn extends StatelessWidget {
  final String text;
  final VoidCallback? onTap;
  const RvCompactBtn(this.text, {super.key, this.onTap});

  @override
  Widget build(BuildContext context) {
    final fg = R1Theme.isDark ? const Color(0xFF04222B) : Colors.white;
    return Material(
      color: Rv.pri,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          child: Text(text,
              style: TextStyle(
                  fontSize: 13.5, fontWeight: FontWeight.w700, color: fg)),
        ),
      ),
    );
  }
}

/// 次操作软按钮（App 的 BleSoftButton：cardSoft 底、42 高、13.5/w600）
class RvSoftBtn extends StatelessWidget {
  final String text;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool enabled;
  final bool danger;
  final double height;

  const RvSoftBtn(
    this.text, {
    super.key,
    this.icon,
    this.onTap,
    this.enabled = true,
    this.danger = false,
    this.height = 44,
  });

  @override
  Widget build(BuildContext context) {
    final fg = danger ? Rv.danger : Rv.main;
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: Material(
        color: danger ? Rv.dangerSoft : Rv.soft,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: enabled ? onTap : null,
          child: SizedBox(
            height: height,
            width: double.infinity,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 18, color: fg),
                  const SizedBox(width: 6),
                ],
                Text(
                  text,
                  style: TextStyle(
                      fontSize: 13.5, fontWeight: FontWeight.w600, color: fg),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 小号描边按钮（卡内操作，如“执行”“编辑”）
class RvMiniBtn extends StatelessWidget {
  final String text;
  final IconData? icon;
  final VoidCallback? onTap;
  final Color? color;

  const RvMiniBtn(this.text, {super.key, this.icon, this.onTap, this.color});

  @override
  Widget build(BuildContext context) {
    final c = color ?? Rv.pri;
    return Material(
      color: c.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (icon != null) ...[
              Icon(icon, size: 15, color: c),
              const SizedBox(width: 4),
            ],
            Text(text,
                style: TextStyle(
                    fontSize: 12.5, fontWeight: FontWeight.w700, color: c)),
          ]),
        ),
      ),
    );
  }
}

/// 字段块：替代小程序的胶囊。标签在上（11/w700 次文字），值在下（14/w700 主文字），右侧箭头。
class RvField extends StatelessWidget {
  final String label;
  final String value;
  final String? hint;
  final VoidCallback? onTap;
  final Color? accent;

  const RvField({
    super.key,
    required this.label,
    required this.value,
    this.hint,
    this.onTap,
    this.accent,
  });

  @override
  Widget build(BuildContext context) {
    final c = accent ?? Rv.pri;
    return Material(
      color: Rv.soft,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 58),
          padding: const EdgeInsets.fromLTRB(11, 9, 7, 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Rv.line2),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(children: [
                Container(
                  width: 4,
                  height: 4,
                  decoration: BoxDecoration(color: c, shape: BoxShape.circle),
                ),
                const SizedBox(width: 5),
                Text(label,
                    style: TextStyle(
                        fontSize: 11, fontWeight: FontWeight.w700, color: c)),
              ]),
              const SizedBox(height: 3),
              Row(children: [
                Expanded(
                  child: Text(
                    value,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 14,
                        height: 1.25,
                        fontWeight: FontWeight.w700,
                        color: value == hint ? Rv.sub : Rv.main),
                  ),
                ),
                Icon(Icons.chevron_right, size: 16, color: Rv.line),
              ]),
            ],
          ),
        ),
      ),
    );
  }
}

/// 标签（圆角小方块，不是胶囊）
class RvTag extends StatelessWidget {
  final String text;
  final Color? color;

  const RvTag(this.text, {super.key, this.color});

  @override
  Widget build(BuildContext context) {
    final c = color ?? Rv.pri;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2.5),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(text,
          style:
              TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c)),
    );
  }
}

/// 分区小标题（12/w700 次文字）
class RvSection extends StatelessWidget {
  final String text;
  const RvSection(this.text, {super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 14, 4, 8),
        child: Text(text,
            style: TextStyle(
                fontSize: 12, fontWeight: FontWeight.w700, color: Rv.sub)),
      );
}

/// 说明文字
class RvNote extends StatelessWidget {
  final String text;
  const RvNote(this.text, {super.key});

  @override
  Widget build(BuildContext context) => Text(
        text,
        style: TextStyle(fontSize: 11.5, height: 1.5, color: Rv.sub),
      );
}

/// 空状态
class RvEmpty extends StatelessWidget {
  final IconData icon;
  final String text;
  final String? action;
  final VoidCallback? onAction;

  const RvEmpty({
    super.key,
    required this.icon,
    required this.text,
    this.action,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 64,
          height: 64,
          decoration: BoxDecoration(color: Rv.soft, shape: BoxShape.circle),
          child: Icon(icon, size: 28, color: Rv.sub),
        ),
        const SizedBox(height: 12),
        Text(text, style: TextStyle(fontSize: 13.5, color: Rv.sub)),
        if (action != null) ...[
          const SizedBox(height: 6),
          TextButton(
            onPressed: onAction,
            child: Text(action!,
                style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: Rv.pri)),
          ),
        ],
      ]),
    );
  }
}

/// 滑动开关（App 视觉：主色轨道 + 白色滑块，160ms 动画）。
/// 不用 Material Switch：它在 Transform.scale 内出图会沿用旧帧，
/// 截图与真实状态对不上；自绘可以保证画出来的就是 value。
class RvSwitch extends StatelessWidget {
  final bool value;
  final ValueChanged<bool>? onChanged;
  final double width;
  final double height;
  final Key? switchKey;

  const RvSwitch({
    super.key,
    required this.value,
    this.onChanged,
    this.width = 46,
    this.height = 28,
    this.switchKey,
  });

  @override
  Widget build(BuildContext context) {
    final knob = height - 4;
    return GestureDetector(
      key: switchKey,
      behavior: HitTestBehavior.opaque,
      onTap: onChanged == null ? null : () => onChanged!(!value),
      child: Semantics(
        toggled: value,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          width: width,
          height: height,
          padding: const EdgeInsets.all(2),
          alignment: value ? Alignment.centerRight : Alignment.centerLeft,
          decoration: BoxDecoration(
            color: onChanged == null
                ? Rv.swoff.withValues(alpha: 0.5)
                : (value ? Rv.pri : Rv.swoff),
            borderRadius: BorderRadius.circular(height),
          ),
          child: Container(
            width: knob,
            height: knob,
            decoration: BoxDecoration(
              color: Colors.white,
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                    color: Colors.black.withValues(alpha: 0.18),
                    blurRadius: 2,
                    offset: const Offset(0, 1)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
