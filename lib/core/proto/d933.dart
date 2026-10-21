/// D9 33 大哥固件扩展命令帧（独立于 0x55 0x7F 业务帧）
///
/// 帧格式：D9 33 01 <子命令> <A> <B> 00 <XOR>
/// XOR = 自 D9 起全部字节（含 00）异或 & 0xFF
library;

import 'dart:typed_data';

class D933Frame {
  /// 子命令 1 = 位操作（开关）
  static const int subBitOp = 0x01;
  /// 子命令 2 = 写广播值
  static const int subWriteAdv = 0x02;

  /// 编码一帧 D933 命令。
  /// [sub] 子命令，[a]/[b] 两个操作数。
  static Uint8List encode(int sub, int a, int b) {
    final bytes = <int>[0xD9, 0x33, 0x01, sub & 0xFF, a & 0xFF, b & 0xFF, 0x00];
    var x = 0;
    for (final c in bytes) {
      x ^= c;
    }
    bytes.add(x & 0xFF);
    return Uint8List.fromList(bytes);
  }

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

/// 用户提供的 5 条 D933 命令（中文开关面板配置）
class D933Preset {
  final String name;
  final int sub;
  final int a;
  final int b;
  /// true = 做成开关（开/关）；false = 只一个发送按钮
  final bool asSwitch;

  const D933Preset(this.name, this.sub, this.a, this.b, {this.asSwitch = true});

  Uint8List build() => D933Frame.encode(sub, a, b);

  static const List<D933Preset> presets = [
    D933Preset('tlssc', 0x01, 0x02, 0x01),
    D933Preset('绿灯起步', 0x01, 0x03, 0x01),
    D933Preset('屏蔽摄像头', 0x01, 0x04, 0x01),
    D933Preset('eap', 0x01, 0x01, 0x01),
    D933Preset('全部关闭', 0x02, 0x00, 0x00, asSwitch: false),
  ];
}
