import 'package:flutter/material.dart';

/// R1al 主题（浅色 = 官方 `.theme-light` 变量；深色 = 官方默认变量）。
///
/// 官方 4.0.2 默认就是深色（`pages/set` 里 `settings.dark` 默认 true，
/// `app-wxss` 的 `body{--page-bg:#05070b;…}`），浅色是 `.theme-light` 变体。
/// 因此这里把两套色板都按官方变量落地，由 [AppTheme] 在运行时切换。
///
/// ⚠️ 颜色是 **可变的全局 getter**（随 [R1Theme.applyDark] 切换），
/// 所以引用 `R1Theme.xxx` 的表达式不能再放在 `const` 上下文里。
class R1Theme {
  R1Theme._();

  // ---------------------------------------------------------------- 调色板
  static bool _dark = false;
  static bool get isDark => _dark;
  static void applyDark(bool v) => _dark = v;

  // 浅色：官方 .theme-light
  static const Color _lBg = Color(0xFFE8EEF6); // --page-bg
  static const Color _lCard = Color(0xFFFFFFFF); // --panel-bg .92 over bg
  static const Color _lCardSoft = Color(0xFFF3F7FC); // --card-bg-soft
  static const Color _lMain = Color(0xFF0F172A); // --text-strong
  static const Color _lSub = Color(0xFF475569); // --text-sub
  static const Color _lPri = Color(0xFF0891B2);
  static const Color _lPri2 = Color(0xFF0EA5E9);
  static const Color _lLine = Color(0xFFD7E2EE); // --card-border
  static const Color _lLine2 = Color(0xFFE9EFF7); // --card-line
  static const Color _lSwOff = Color(0xFFCBD7E4);

  // 深色：官方默认（body 变量）
  static const Color _dBg = Color(0xFF05070B); // --page-bg
  static const Color _dCard = Color(0xFF0B1220); // --panel-bg over bg
  static const Color _dCardSoft = Color(0xFF080C16); // --card-bg-soft
  static const Color _dMain = Color(0xFFFFFFFF); // --text-strong
  static const Color _dSub = Color(0xFF94A3B8); // --text-sub
  static const Color _dPri = Color(0xFF22D3EE);
  static const Color _dPri2 = Color(0xFF38BDF8);
  static const Color _dLine = Color(0xFF232E42); // --card-border
  static const Color _dLine2 = Color(0xFF1B2434); // --card-line
  static const Color _dSwOff = Color(0xFF334155);

  static Color get bg => _dark ? _dBg : _lBg;
  static Color get card => _dark ? _dCard : _lCard;
  static Color get cardSoft => _dark ? _dCardSoft : _lCardSoft;
  static Color get main => _dark ? _dMain : _lMain;
  static Color get sub => _dark ? _dSub : _lSub;
  static Color get pri => _dark ? _dPri : _lPri;
  static Color get pri2 => _dark ? _dPri2 : _lPri2;
  static Color get green => _dark ? const Color(0xFF34D399) : const Color(0xFF059669);
  static Color get greenBright => const Color(0xFF22D37E);
  static Color get danger => _dark ? const Color(0xFFF87171) : const Color(0xFFDC2626);
  static Color get warn => _dark ? const Color(0xFFFBBF24) : const Color(0xFFD97706);
  static Color get swon => _dark ? _dPri : _lPri;
  static Color get swoff => _dark ? _dSwOff : _lSwOff;
  static Color get line => _dark ? _dLine : _lLine;
  static Color get line2 => _dark ? _dLine2 : _lLine2;
  static Color get purple => const Color(0xFF8B5CF6);

  /// 非颜色常量，保持 const
  static const double radius = 12;

  // 兼容旧引用
  static Color get brand => pri;
  static Color get brandBright => pri2;
  static Color get textStrong => main;
  static Color get textSub => sub;
  static Color get fill => cardSoft;

  // ---------------------------------------------------------------- ThemeData
  static ThemeData light({String? fontFamily}) =>
      _build(dark: false, fontFamily: fontFamily);

  static ThemeData dark({String? fontFamily}) =>
      _build(dark: true, fontFamily: fontFamily);

  static ThemeData _build({required bool dark, String? fontFamily}) {
    final bgc = dark ? _dBg : _lBg;
    final cardc = dark ? _dCard : _lCard;
    final cardSoftc = dark ? _dCardSoft : _lCardSoft;
    final mainc = dark ? _dMain : _lMain;
    final subc = dark ? _dSub : _lSub;
    final pric = dark ? _dPri : _lPri;
    final pri2c = dark ? _dPri2 : _lPri2;
    final linec = dark ? _dLine : _lLine;
    final line2c = dark ? _dLine2 : _lLine2;
    final swonc = dark ? _dPri : _lPri;
    final swoffc = dark ? _dSwOff : _lSwOff;

    return ThemeData(
      useMaterial3: true,
      brightness: dark ? Brightness.dark : Brightness.light,
      fontFamily: fontFamily,
      scaffoldBackgroundColor: bgc,
      colorScheme: ColorScheme.fromSeed(
        seedColor: pric,
        brightness: dark ? Brightness.dark : Brightness.light,
      ).copyWith(
        primary: pric,
        onPrimary: dark ? const Color(0xFF04222B) : Colors.white,
        secondary: pri2c,
        onSecondary: Colors.white,
        surface: cardc,
        onSurface: mainc,
        surfaceContainerHighest: cardSoftc,
        outline: linec,
        error: dark ? const Color(0xFFF87171) : const Color(0xFFDC2626),
        onError: Colors.white,
      ),
      cardColor: cardc,
      dividerColor: line2c,
      canvasColor: bgc,
      dividerTheme: DividerThemeData(color: line2c, thickness: 1, space: 1),
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
            fontSize: 22, fontWeight: FontWeight.w800, color: mainc,
            fontFamily: fontFamily),
        iconTheme: IconThemeData(color: pric),
      ),
      // 弹窗统一视觉（对齐提示卡规范：白卡 + 圆角 20 + 双层阴影 + 15/w600 标题）
      // 36 处 AlertDialog 全部继承，无需逐页改。
      dialogTheme: DialogThemeData(
        backgroundColor: cardc,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shadowColor: const Color(0xFF0C101A).withValues(alpha: 0.30),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: line2c),
        ),
        insetPadding:
            const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        clipBehavior: Clip.antiAlias,
        titleTextStyle: TextStyle(
          fontSize: 16,
          height: 1.3,
          letterSpacing: 0.3,
          fontWeight: FontWeight.w600,
          color: mainc,
          fontFamily: fontFamily,
        ),
        contentTextStyle: TextStyle(
          fontSize: 13.5,
          height: 1.6,
          letterSpacing: 0.2,
          color: dark ? const Color(0xFF9AA2AE) : const Color(0xFF5B6370),
          fontFamily: fontFamily,
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      ),
      cardTheme: CardThemeData(
        color: cardc,
        elevation: 0,
        margin: const EdgeInsets.only(bottom: 12),
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.all(Radius.circular(radius)),
          side: BorderSide(color: line2c),
        ),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: pric,
        textColor: mainc,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: const WidgetStatePropertyAll(Colors.white),
        trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected)
              ? swonc
              : swoffc.withValues(alpha: 0.9),
        ),
        trackOutlineColor:
            const WidgetStatePropertyAll(Colors.transparent),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: cardc,
        elevation: 0,
        height: 64,
        indicatorColor: cardSoftc,
        labelTextStyle: WidgetStateProperty.resolveWith(
          (s) => TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: s.contains(WidgetState.selected) ? pric : subc,
          ),
        ),
        iconTheme: WidgetStateProperty.resolveWith(
          (s) => IconThemeData(
            size: 23,
            color: s.contains(WidgetState.selected) ? pric : subc,
          ),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: pric,
          foregroundColor: dark ? const Color(0xFF04222B) : Colors.white,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(radius)),
          padding: const EdgeInsets.symmetric(vertical: 14),
          textStyle:
              const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: pric,
          side: BorderSide(color: linec),
          backgroundColor: cardc,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(radius)),
          padding: const EdgeInsets.symmetric(vertical: 13),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: cardSoftc,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: linec),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: linec),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: pric, width: 1.4),
        ),
        labelStyle: TextStyle(color: subc),
        hintStyle: TextStyle(color: subc.withValues(alpha: 0.7)),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: cardc,
        surfaceTintColor: Colors.transparent,
        showDragHandle: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: cardSoftc,
        labelStyle: TextStyle(color: mainc, fontSize: 12),
        side: BorderSide(color: line2c),
      ),
      sliderTheme: SliderThemeData(activeTrackColor: pric, thumbColor: pric),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: dark ? const Color(0xFF1E293B) : mainc,
        contentTextStyle: const TextStyle(
            color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }
}

/// 分区标题（官方小字灰标题）
class R1Section extends StatelessWidget {
  final String title;
  const R1Section(this.title, {super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
        child: Text(title,
            style: TextStyle(
                fontSize: 12,
                color: R1Theme.sub,
                fontWeight: FontWeight.w700)),
      );
}

/// 官方「功能宫格」卡片：图标块 + 名称 + 副标题
class R1FeatTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;
  const R1FeatTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return R1Pressable(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
        decoration: BoxDecoration(
          color: R1Theme.card,
          borderRadius: BorderRadius.circular(R1Theme.radius),
          border: Border.all(color: R1Theme.line2),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: R1Theme.cardSoft,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: R1Theme.pri, size: 20),
            ),
            const SizedBox(height: 8),
            Text(title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 13,
                    color: R1Theme.main,
                    fontWeight: FontWeight.w600)),
            const SizedBox(height: 2),
            Text(subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: R1Theme.sub)),
          ],
        ),
      ),
    );
  }
}

/// 按压缩放反馈（官方轻量交互：按压 0.97 + 140ms 回弹）
class R1Pressable extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  const R1Pressable(
      {super.key, required this.child, this.onTap, this.onLongPress});

  @override
  State<R1Pressable> createState() => _R1PressableState();
}

class _R1PressableState extends State<R1Pressable> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _down = true),
      onTapUp: (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: AnimatedScale(
        scale: _down ? 0.97 : 1.0,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOut,
        child: widget.child,
      ),
    );
  }
}

/// 淡入上移入场（列表项 staggered 用）
class R1FadeIn extends StatelessWidget {
  final Widget child;
  final Duration delay;
  const R1FadeIn({super.key, required this.child, this.delay = Duration.zero});

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 360),
      curve: Curves.easeOutCubic,
      child: child,
      builder: (_, v, c) => Opacity(
        opacity: v,
        child: Transform.translate(
          offset: Offset(0, (1 - v) * 10),
          child: c,
        ),
      ),
    );
  }
}
