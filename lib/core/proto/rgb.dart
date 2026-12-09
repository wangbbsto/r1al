/// 0xB9 RGB 氛围灯配置（对齐官方 app-service.js 2430 段）
/// 256B = 36 条指令 × 7B + 4B 保留
/// 每条 7B：cmd(10bit)+run(1bit)+addr(6bit) | color RGB 3B | effect(1bit)+blink(5)+breathe(5)+bright(5)
/// 读：[0, select]（select 0=分区联动 1=整车效果）→ 回 256B
/// 写：buildWritePayload = [1, select] + 256B
/// 测试：[2, select, idx]；清空组：[3, select]
/// 1 字节 [0xFF] 回包 = 未安装氛围灯模块
library;

import 'dart:typed_data';

class RgbItem {
  int cmd; // 0..511 快捷指令码
  int run; // 0/1
  int addr; // 0..63（显示为 addr+1）
  String color; // "RRGGBB"
  int bright; // 0..31
  int breathe; // 0..31
  int blink; // 0..31
  int effect; // 0/1
  RgbItem(
      {this.cmd = 1,
      this.run = 1,
      this.addr = 1,
      this.color = 'FF00FF',
      this.bright = 20,
      this.breathe = 0,
      this.blink = 0,
      this.effect = 1});
}

class RgbCodec {
  static const int configLen = 256;
  static const int itemCount = 36;
  static const int itemSize = 7;

  static String normalizeColor(String s) => s
      .replaceAll(RegExp(r'[^0-9a-fA-F]'), '')
      .padRight(6, '0')
      .substring(0, 6)
      .toUpperCase();

  static int clamp(int v, int min, int max) =>
      v < min ? min : (v > max ? max : v);

  /// 解析 256B → 指令列表
  static List<RgbItem> parse(Uint8List buf, int select, String slot0Name) {
    final out = <RgbItem>[];
    for (var i = 0; i < itemCount; i++) {
      final c = 7 * i;
      final word = (buf[c + 1] << 8) | buf[c];
      final cmd = word & 0x3FF;
      if (i > 0 && cmd == 0) continue;
      final run = (word >> 9) & 1;
      final addr = ((word >> 10) & 0x3F);
      final effWord = (buf[c + 6] << 8) | buf[c + 5];
      out.add(RgbItem(
        cmd: cmd,
        run: run,
        addr: addr,
        color: _hex3(buf, c + 2),
        bright: effWord & 0x1F,
        breathe: (effWord >> 5) & 0x1F,
        blink: (effWord >> 10) & 0x1F,
        effect: (effWord >> 15) & 1,
      ));
    }
    return out;
  }

  /// 编码指令列表 → 256B
  static Uint8List encode(List<RgbItem> items, int select, Uint8List base) {
    final out = Uint8List.fromList(base);
    for (var i = 0; i < itemCount; i++) {
      final c = 7 * i;
      for (var k = 0; k < 7; k++) {
        out[c + k] = 0;
      }
    }
    items.take(itemCount).forEach((it) {
      final i = items.indexOf(it);
      final c = 7 * i;
      final addrField = (clamp(it.addr, 0, 63)) << 10 |
          (clamp(it.run, 0, 1) << 9) |
          (clamp(it.cmd, 0, 511));
      out[c] = addrField & 0xFF;
      out[c + 1] = (addrField >> 8) & 0xFF;
      final color = normalizeColor(it.color);
      out[c + 2] = int.parse(color.substring(0, 2), radix: 16) | 0;
      out[c + 3] = int.parse(color.substring(2, 4), radix: 16) | 0;
      out[c + 4] = int.parse(color.substring(4, 6), radix: 16) | 0;
      final eff = (clamp(it.effect, 0, 1) << 15) |
          (clamp(it.blink, 0, 31) << 10) |
          (clamp(it.breathe, 0, 31) << 5) |
          clamp(it.bright, 0, 31);
      out[c + 5] = eff & 0xFF;
      out[c + 6] = (eff >> 8) & 0xFF;
    });
    return out;
  }

  /// 写帧：[1, select] + 256B（258 字节）
  static Uint8List buildWritePayload(int select, Uint8List cfg) {
    final out = Uint8List(configLen + 2);
    out[0] = 1;
    out[1] = select & 0xFF;
    out.setRange(2, 2 + cfg.length, cfg);
    return out;
  }

  static String _hex3(Uint8List b, int o) => [b[o], b[o + 1], b[o + 2]]
      .map((v) => v.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join();
}
