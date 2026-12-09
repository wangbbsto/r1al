import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import 'flavor.dart';

/// 启动验证（Lite 版专用）
///
/// 流程：连接设备 → 0xA0 配置帧取 VIN + 帧内 UID → 生成 8 位识别码
///       → 用「启动密码生成器」按识别码算出 8 位启动密码 → 输入解锁
///
/// 强化项：
/// - 识别码同时绑定车架号与设备 UID，换模块识别码即变，密码无法跨设备复用
/// - 密码扩到 8 位（空间 9000 万）
/// - 连续输错 5 次锁定 10 分钟，错误间隔递增延迟
class License {
  License._();

  /// 本次运行是否已通过启动验证（由 init() 从本地读取上次结果）
  static bool unlocked = false;

  /// 连续错误次数（本地持久化）
  static int failCount = 0;

  /// 锁定截止时间（毫秒时间戳）
  static int lockUntilMs = 0;

  /// 触发锁定的错误次数
  static const maxFails = 5;

  /// 锁定时长（秒）
  static const lockSeconds = 600;

  // Tsl控制 用独立存储键与独立盐，与 Tsl模块 的密码互不通用
  static const _kOk = kControl ? 'ctl_license_ok_v1' : 'r1al_license_ok_v1';
  static const _kId = kControl ? 'ctl_license_id_v1' : 'r1al_license_id_v1';
  static const _kFail =
      kControl ? 'ctl_license_fail_v1' : 'r1al_license_fail_v1';
  static const _kLock =
      kControl ? 'ctl_license_lock_v1' : 'r1al_license_lock_v1';

  /// 识别码 / 密码盐（两套算法不同，密码不可互换）
  static const _saltId2 = kControl ? '#TSLCTL' : '#R1AL';
  static const _saltPwd = kControl ? 'TSLCTL-PWD' : 'R1AL-PWD';

  static const _chars = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ';

  /// 启动时读取上次验证结果：已验证过就直接进主界面，不再要求输入
  static Future<void> init() async {
    final sp = await SharedPreferences.getInstance();
    unlocked =
        sp.getBool(_kOk) == true && (sp.getString(_kId) ?? '').isNotEmpty;
    failCount = sp.getInt(_kFail) ?? 0;
    lockUntilMs = sp.getInt(_kLock) ?? 0;
  }

  /// 32 位 FNV-1a（每步掩码到 32 位，保证 Dart / JS 结果一致）
  static int _fnv(String s, int seed) {
    var h = seed & 0xFFFFFFFF;
    for (var i = 0; i < s.length; i++) {
      h = (h ^ s.codeUnitAt(i)) & 0xFFFFFFFF;
      h = (h * 16777619) & 0xFFFFFFFF;
    }
    return h;
  }

  /// 32 位值转 4 位 36 进制（高位在前）
  static String _b36(int v, int len) {
    var n = v;
    final sb = StringBuffer();
    for (var i = 0; i < len; i++) {
      sb.write(_chars[n % 36]);
      n ~/= 36;
    }
    return sb.toString().split('').reversed.join();
  }

  /// 从 0xA0 配置帧取 VIN（偏移 46，长度 17，官方 param_table）
  /// 只保留 VIN 合法字符（排除 I / O / Q），不足 10 位视为无效。
  static String vinFromConfig(Uint8List? cfg) {
    if (cfg == null || cfg.length < 63) return '';
    final raw = cfg.sublist(46, 63);
    final s = String.fromCharCodes(raw).toUpperCase();
    final cleaned = s.replaceAll(RegExp(r'[^A-HJ-NPR-Z0-9]'), '');
    return cleaned.length >= 10 ? cleaned : '';
  }

  /// 设备 UID（14 字节）转 28 位大写十六进制；不足 14 字节返回空
  static String uidKey(Uint8List? uid) {
    if (uid == null || uid.length != 14) return '';
    return uid
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
  }

  /// 识别码：车架号 + 设备 UID → 两段 FNV → 8 位大写字母数字
  ///
  /// 同一台车换模块、或同一模块换车，识别码都会变。
  static String idCode(String vin, Uint8List? uid) {
    final u = vin.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    final k = uidKey(uid);
    if (u.length < 6 || k.isEmpty) return '';
    final a = _fnv('$u#$k', 0x811C9DC5);
    final b = _fnv('$u#$k$_saltId2', 0x01000193);
    return _b36(a, 4) + _b36(b, 4);
  }

  /// 启动密码：识别码 → FNV → 8 位数字（10000000~99999999）
  static String passwordFor(String idCode) {
    final h = _fnv('${idCode.toUpperCase()}$_saltPwd', 0x9E3779B9);
    return (h % 90000000 + 10000000).toString();
  }

  static bool verify(String idCode, String input) =>
      idCode.isNotEmpty && input.trim().toUpperCase() == passwordFor(idCode);

  /// 当前机器是否已解锁（识别码必须与已存记录一致）
  static Future<bool> isUnlocked(String idCode) async {
    if (idCode.isEmpty) return false;
    final sp = await SharedPreferences.getInstance();
    return sp.getBool(_kOk) == true && (sp.getString(_kId) ?? '') == idCode;
  }

  static Future<void> unlock(String idCode) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setBool(_kOk, true);
    await sp.setString(_kId, idCode);
    await resetFails();
  }

  /// 已解锁的识别码是不是"另一台设备"（空存档不算）
  static Future<bool> isForeign(String idCode) async {
    final sp = await SharedPreferences.getInstance();
    final saved = sp.getString(_kId) ?? '';
    return saved.isNotEmpty && saved != idCode.toUpperCase();
  }

  static Future<void> relock() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setBool(_kOk, false);
  }

  /// 记一次输错：满 5 次转成锁定，并把错误计数归零
  static Future<void> recordFail() async {
    final sp = await SharedPreferences.getInstance();
    failCount = (sp.getInt(_kFail) ?? 0) + 1;
    if (failCount >= maxFails) {
      lockUntilMs = DateTime.now().millisecondsSinceEpoch + lockSeconds * 1000;
      failCount = 0;
      await sp.setInt(_kLock, lockUntilMs);
    }
    await sp.setInt(_kFail, failCount);
  }

  /// 剩余锁定秒数（0 表示未锁定）
  static int lockRemainSeconds() {
    final left = lockUntilMs - DateTime.now().millisecondsSinceEpoch;
    return left > 0 ? (left + 999) ~/ 1000 : 0;
  }

  /// 本次错误后的等待秒数：1、2、4、8，最多 8 秒
  static int retryDelaySeconds() {
    if (failCount <= 0) return 0;
    final d = 1 << (failCount - 1);
    return d > 8 ? 8 : d;
  }

  /// 清空错误记录（解锁成功或手动重置时用）
  static Future<void> resetFails() async {
    failCount = 0;
    lockUntilMs = 0;
    final sp = await SharedPreferences.getInstance();
    await sp.setInt(_kFail, 0);
    await sp.remove(_kLock);
  }
}
