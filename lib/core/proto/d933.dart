/// D933 扩展命令（走官方「数据调试」通道 0xC0，不是 0x55 0x7F 业务帧）
///
/// 官方 4.0.2 的调试发送格式是 `tx(192, [idHi, idLo, data…])`，即：
///   0xC0 载荷 = 2B CAN ID + 最多 8B 数据
/// 本命令把 `D9 33` 当作 CAN ID、后面 6B 当作数据：
///   `D9 33 | 01 <子命令> <A> <B> 00 <XOR>`（XOR = 前 7 字节异或）
///
/// ⚠️ 该通道**没有回执**：发出即生效。发完必须再发 `0xC0 [0]` 关闭调试通道，
/// 否则通道常开会持续影响正常业务帧收发（官方 canHub.release 语义）。
library;

import 'dart:typed_data';

class D933Frame {
  /// CAN ID（调试通道的数据 ID）
  static const int canId = 0xD933;

  /// 子命令 1 = 位操作（单功能开关）
  static const int subBitOp = 0x01;

  /// 子命令 2 = 全开/全关
  static const int subAll = 0x02;

  /// 编码一帧 D933 命令（完整 8 字节 = 2B CAN ID + 6B 数据）。
  static Uint8List encode(int sub, int a, int b) {
    final bytes = <int>[0xD9, 0x33, 0x01, sub & 0xFF, a & 0xFF, b & 0xFF, 0x00];
    var x = 0;
    for (final c in bytes) {
      x ^= c;
    }
    bytes.add(x & 0xFF);
    return Uint8List.fromList(bytes);
  }

  /// 命令数据部分（去掉 2B CAN ID，共 6B），供 0xC0 载荷使用
  static List<int> payloadOf(int sub, int a, int b) =>
      encode(sub, a, b).sublist(2);

  /// 解析 D933 帧（含 XOR 校验），返回 (sub, a, b)。
  static ({int sub, int a, int b})? tryParse(Uint8List buf) {
    if (buf.length != 8) return null;
    if (buf[0] != 0xD9 || buf[1] != 0x33 || buf[2] != 0x01) return null;
    var x = 0;
    for (var i = 0; i < 7; i++) {
      x ^= buf[i];
    }
    if (x != buf[7]) return null;
    return (sub: buf[3], a: buf[4], b: buf[5]);
  }
}

/// R20 / V14 固件专用开关（后台 0xC0 调试通道发送，与原 D933 同一编码规则，
/// 仅 CAN ID 不同）。
/// 帧格式：<CAN ID 2B> | 01 <sub> <a> 00 00 <XOR>（开 a=01 / 关 a=00，XOR = 前 7 字节异或）
/// 用户提供：
///   D93D,01 01 01 00 00 E5  eap开 / D93D,01 01 00 00 00 E4  eap关
///   D93B,01 01 01 00 00 E3  其他全开(不含eap) / D93B,01 01 00 00 00 E2  其他全关(不含eap)
///   D93C,01 01 01 00 00 E4  解除限速开 / D93C,01 01 00 00 00 E5  解除限速关
///   fsd：娱乐开关，canId=0 表示**不发送任何指令**（纯本地状态）
class R20Preset {
  final String name;
  final String desc;
  final int canId;
  final int sub;
  final int a; // 仅作语义标注：开=0x01 / 关=0x00（编码用 b 位）

  const R20Preset(this.name, this.desc, this.canId, this.sub, this.a);

  /// 完整 8 字节帧（CAN ID + 01 sub a 00 00 XOR）
  Uint8List build(bool on) {
    final bytes = <int>[
      (canId >> 8) & 0xFF,
      canId & 0xFF,
      0x01,
      sub & 0xFF,
      on ? 0x01 : 0x00,
      0x00,
      0x00,
    ];
    var x = 0;
    for (final c in bytes) {
      x ^= c;
    }
    bytes.add(x & 0xFF);
    return Uint8List.fromList(bytes);
  }

  /// 高级功能开关（用户 2026-11-27 提供，命令格式 ID + 01 sub a 00 00 XOR）
  ///   红绿灯感知   D934 开 01 01 01 00 00 EC / 关 01 01 00 00 00 ED
  ///   屏蔽道路限速 D93B 开 01 01 01 00 00 E3 / 关 01 01 00 00 00 E2
  ///   Eap         D93D 开 01 01 01 00 00 E5 / 关 01 01 00 00 00 E4
  ///   解锁85米召唤 D93E 开 01 01 01 00 00 E6 / 关 01 01 00 00 00 E7（同规则推算）
  static const List<R20Preset> switches = [
    R20Preset('红绿灯感知', '绿灯丝滑起步Pro', 0xD934, 0x01, 0x01),
    R20Preset('屏蔽道路限速', '含车内摄像头屏蔽', 0xD93B, 0x01, 0x01),
    R20Preset('Eap', 'D93D · EAP 开关', 0xD93D, 0x01, 0x01),
    R20Preset('解锁 85 米召唤', 'D93E · 解锁 85 米召唤', 0xD93E, 0x01, 0x01),
    // Fsd 固定排在最后：娱乐开关，canId=0 不发任何指令，仅本地状态
    R20Preset('Fsd', '智能辅助驾驶', 0x0000, 0x01, 0x01),
  ];
}

/// 解析官方调试框输入 "ID,数据" 为完整帧字节：
/// - ID：紧凑 hex，两字符一字节（D933 → D9 33；0x07FE → 07 FE）
/// - 数据：空格分隔的 hex 字节
/// - 无逗号：整体按空格分隔字节解析
/// 例：D933,01 01 01 01 00 EA → [D9 33 01 01 01 01 00 EA]
List<int>? parseDebugInput(String s) {
  final parts = s.split(RegExp(r'[,，]'));
  if (parts.length == 1) {
    // 无逗号：保持裸字节解析（D933 页面等旧用法）
    final bytes = <int>[];
    for (final u in parts[0].trim().split(RegExp(r'[\s]+'))) {
      if (u.isEmpty) continue;
      var body = u;
      if (body.toLowerCase().startsWith('0x')) body = body.substring(2);
      final v = int.tryParse(body, radix: 16);
      if (v == null || v > 0xFF) return null;
      bytes.add(v);
    }
    return bytes;
  }

  // 官方调试格式：CAN ID（3-4 位 hex）,数据（最多 8 字节）
  var id = parts[0].trim();
  if (id.toLowerCase().startsWith('0x')) id = id.substring(2);
  if (!RegExp(r'^[0-9a-fA-F]{3,4}$').hasMatch(id)) return null;
  final canId = int.parse(id, radix: 16);
  final bytes = <int>[(canId >> 8) & 0xFF, canId & 0xFF];
  for (final part in parts.skip(1)) {
    for (final u in part.trim().split(RegExp(r'[\s]+'))) {
      if (u.isEmpty) continue;
      var body = u;
      if (body.toLowerCase().startsWith('0x')) body = body.substring(2);
      if (body.length > 2) return null;
      final v = int.tryParse(body, radix: 16);
      if (v == null) return null;
      bytes.add(v);
    }
  }
  return bytes;
}
