import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 全局外观控制器：深色 / 跟随系统 / 自动深色（18:00–06:00）+ 字体缩放。
///
/// 对齐官方 4.0.2 `pages/set`：三个开关互斥——
///   开「自动深色」→ 关「跟随系统」；开「跟随系统」→ 关「自动深色」；
///   手动拨「深色」→ 两个自动模式都关。
/// 官方深色是默认值（`settings.dark` 初值 true，`--page-bg:#05070b`）。
class AppTheme with WidgetsBindingObserver {
  AppTheme._();

  static final AppTheme instance = AppTheme._();

  /// 实际生效的深色状态（已按三种模式解析）
  static final ValueNotifier<bool> isDark = ValueNotifier<bool>(false);

  /// 全局字体缩放（官方 fontSize 20 为 1.0）
  static final ValueNotifier<double> fontScale = ValueNotifier<double>(1.0);

  static const double baseFontSize = 20;

  static bool manualDark = false;
  static bool followSystem = false;
  static bool autoDark = false;
  static double fontSize = baseFontSize;

  static Timer? _tick;
  static bool _inited = false;

  /// 启动时调用一次（main 里 await）
  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    // v1.36 及更早版本的深色开关只写存储、默认未真正生效，导致升级后
    // 部分设备残留深色状态。v1.37 起做一次性版本迁移：清除旧深色残留，
    // 回到产品默认浅色（用户锁定风格），之后三开关仍然真实生效。
    if (!(p.getBool('rl_v137_migrated') ?? false)) {
      await p.remove('ctrl_dark');
      await p.remove('ctrl_follow');
      await p.remove('ctrl_autoDark');
      await p.setBool('rl_v137_migrated', true);
    }
    // 本工程默认浅色（用户锁定风格），三个开关都关 = 浅色；
    // 官方小程序默认深色，这里保留浅色作为产品默认，可在设置页切换。
    manualDark = p.getBool('ctrl_dark') ?? false;
    followSystem = p.getBool('ctrl_follow') ?? false;
    autoDark = p.getBool('ctrl_autoDark') ?? false;
    fontSize = (p.getDouble('ctrl_fontSize') ?? baseFontSize)
        .clamp(14.0, 28.0)
        .toDouble();

    if (!_inited) {
      _inited = true;
      WidgetsBinding.instance.addObserver(instance);
    }
    fontScale.value = fontSize / baseFontSize;
    _recompute();
    _startTick();
  }

  static void _startTick() {
    _tick?.cancel();
    // 自动深色需要跨 18:00/06:00 切换；每分钟算一次，代价可忽略
    _tick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (autoDark && !manualDark && !followSystem) _recompute();
    });
  }

  static bool _nightNow() {
    final h = DateTime.now().hour;
    return h >= 18 || h < 6;
  }

  static bool _systemDark() {
    final d = WidgetsBinding.instance.platformDispatcher;
    return d.platformBrightness == Brightness.dark;
  }

  static void _recompute() {
    final v = followSystem
        ? _systemDark()
        : (autoDark ? _nightNow() : manualDark);
    if (isDark.value != v) isDark.value = v;
  }

  /// 手动深色开关：打开时同时关掉两个自动模式（与官方一致）
  static Future<void> setManualDark(bool v) async {
    manualDark = v;
    if (v) {
      autoDark = false;
      followSystem = false;
    }
    _recompute();
    final p = await SharedPreferences.getInstance();
    await p.setBool('ctrl_dark', manualDark);
    await p.setBool('ctrl_follow', followSystem);
    await p.setBool('ctrl_autoDark', autoDark);
  }

  /// 跟随系统：打开时关掉自动深色（与官方一致）
  static Future<void> setFollowSystem(bool v) async {
    followSystem = v;
    if (v) autoDark = false;
    _recompute();
    final p = await SharedPreferences.getInstance();
    await p.setBool('ctrl_follow', followSystem);
    await p.setBool('ctrl_autoDark', autoDark);
  }

  /// 自动深色（18:00–06:00）：打开时关掉跟随系统（与官方一致）
  static Future<void> setAutoDark(bool v) async {
    autoDark = v;
    if (v) followSystem = false;
    _recompute();
    final p = await SharedPreferences.getInstance();
    await p.setBool('ctrl_autoDark', autoDark);
    await p.setBool('ctrl_follow', followSystem);
  }

  static Future<void> setFontSize(double v) async {
    fontSize = v.clamp(14.0, 28.0).toDouble();
    fontScale.value = fontSize / baseFontSize;
    final p = await SharedPreferences.getInstance();
    await p.setDouble('ctrl_fontSize', fontSize);
  }

  @override
  void didChangePlatformBrightness() {
    if (followSystem) _recompute();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _recompute();
  }
}
