/// 0xBA 蓝牙按钮配置（对齐官方 BE39F563 模块）
/// 256B = 42 条 × 6B；每条 = [Click 动作码][dbClick 动作码][id u32 BE]
/// 读：[0x02] 回 256B；添加：[0x01] 后等实体按钮事件帧（6/7B）
/// 执行：0xBB [id]（单击/双击动作码）
/// 名称/电量本地记录（SharedPreferences）
library;

import 'dart:typed_data';

class BleButton {
  final int id; // u32
  int click; // 单击动作码
  int dbClick; // 双击动作码
  String name;
  int? battery; // 电量 %
  BleButton(this.id,
      {this.click = 0, this.dbClick = 0, this.name = '', this.battery});

  static String macOf(int id) {
    final b = [
      (id >> 24) & 0xFF,
      (id >> 16) & 0xFF,
      (id >> 8) & 0xFF,
      id & 0xFF,
    ];
    return b
        .map((v) => v.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(':');
  }
}

class BleButtonCodec {
  static const int configLen = 256;
  static const int maxButtons = 42;
  static const int buttonBytes = 6;

  static List<BleButton> parse(Uint8List buf) {
    final out = <BleButton>[];
    for (var i = 0; i < maxButtons; i++) {
      final o = 6 * i;
      final id = _u32be(buf, o + 2);
      if (id == 0) continue;
      out.add(BleButton(id, click: buf[o], dbClick: buf[o + 1]));
    }
    return out;
  }

  static Uint8List build(List<BleButton> items, Uint8List base) {
    final out = Uint8List.fromList(base);
    for (var i = 0; i < maxButtons; i++) {
      final o = 6 * i;
      if (i < items.length) {
        final b = items[i];
        out[o] = b.click & 0xFF;
        out[o + 1] = b.dbClick & 0xFF;
        out[o + 2] = (b.id >> 24) & 0xFF;
        out[o + 3] = (b.id >> 16) & 0xFF;
        out[o + 4] = (b.id >> 8) & 0xFF;
        out[o + 5] = b.id & 0xFF;
      } else {
        out[o] = 0;
        out[o + 1] = 0;
        out[o + 2] = 0;
        out[o + 3] = 0;
        out[o + 4] = 0;
        out[o + 5] = 0;
      }
    }
    return out;
  }

  /// 事件帧电量：batt u16 毫伏 2200..3200 → 0..100%
  static int batteryFromBytes(Uint8List b, int o) =>
      batteryFromValue(((b[o + 1] & 0xFF) << 8) | (b[o] & 0xFF));

  /// 已剥离高位标志的毫伏值 → 百分比
  static int batteryFromValue(int millivolts) {
    var v = millivolts;
    if (v < 2200) v = 2200;
    if (v > 3200) v = 3200;
    return ((v - 2200) / 10).round();
  }

  static int _u32be(Uint8List b, int o) =>
      ((b[o] & 0xFF) << 24) |
      ((b[o + 1] & 0xFF) << 16) |
      ((b[o + 2] & 0xFF) << 8) |
      (b[o + 3] & 0xFF);
}
