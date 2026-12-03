import 'package:flutter/services.dart';

/// 强制升级模式（救砖）：手机模拟 FFKJ-BOOT 外设广播（serviceUuid 62B5）。
///
/// 对齐官方 `B0813077…`（forceBoot）模块：
/// - `start()`：断开当前连接 → 手机切外设广播（deviceName FFKJ-BOOT + 62B5）→
///   active=true；modeActive 先置位并通知监听者（官方 l() 顺序）。
/// - `stop()`：停止广播恢复中心模式；`exit()`：退出强制升级模式（modeActive=false）。
/// - 广播期间蓝牙扫描应被拒绝（"强制升级模式中，请先退出该模式再扫描"）。
///
/// Android 平台限制：BluetoothLeAdvertiser 只能广播系统蓝牙名称（无法自定义
/// "FFKJ-BOOT" 设备名）；关键触发条件为 serviceUuid 62B5（官方错误映射同样
/// 以 62b5 为识别依据）。
class ForceBoot {
  static const MethodChannel _ch = MethodChannel('tslmodule/peripheral');

  static bool _active = false; // 广播中
  static bool _modeActive = false; // 强制升级模式激活
  static final List<VoidCallback> _modeListeners = [];

  static bool isActive() => _active;

  /// 原生通道自检：true=已注册；null=通道不存在（MissingPluginException）。
  /// 用于「固件刷写」页把能力状态直接显示出来，避免盲点按钮看不到原因。
  static Future<bool?> probe() async {
    try {
      return await _ch.invokeMethod<bool>('ping') ?? true;
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }
  static bool isModeActive() => _modeActive;

  static void setModeCallback(VoidCallback cb) => _modeListeners.add(cb);
  static void removeModeCallback(VoidCallback cb) => _modeListeners.remove(cb);

  static void _notifyMode() {
    for (final cb in List.of(_modeListeners)) {
      try {
        cb();
      } catch (_) {}
    }
  }

  /// 官方 a()->l()：先置 modeActive，再开广播；失败回滚 modeActive。
  /// 错误经 PlatformException.code 返回，UI 层按官方 f() 映射文案：
  ///   peripheral/62b5 → "当前系统不支持外设广播模式"
  ///   not_available/10001 → "请先开启手机蓝牙"
  ///   location/permission/10004 → "请在系统设置中允许本应用使用蓝牙与定位"
  ///   already → "蓝牙适配器未就绪，请稍后重试"
  static Future<bool> start() async {
    _modeActive = true;
    _notifyMode();
    try {
      final ok = await _ch.invokeMethod<bool>('start') ?? false;
      _active = ok;
      if (!ok) {
        _modeActive = false;
        _notifyMode();
      }
      return _active;
    } on PlatformException {
      _active = false;
      _modeActive = false;
      _notifyMode();
      rethrow;
    } catch (_) {
      _active = false;
      _modeActive = false;
      _notifyMode();
      rethrow;
    }
  }

  /// 停止广播（官方 f()：停广播 + 恢复中心模式）
  static Future<void> stop() async {
    try {
      await _ch.invokeMethod<void>('stop');
    } finally {
      _active = false;
    }
  }

  /// 退出强制升级模式（官方 v()：modeActive=false + stop）
  static Future<void> exit() async {
    _modeActive = false;
    _notifyMode();
    await stop();
  }
}
