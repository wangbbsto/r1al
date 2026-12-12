/// 氛围灯 ambient 配置编解码（官方 `pages/rgb/services/ambientConfig.js`）
///
/// 走同一条 0xB9(185) 命令，靠 `source: "ambientConfig"` 与旧格式区分：
///   读：[0] / 清空：[3]  （1 字节，官方只认 0 / 3）
///   写：[1] + 256B → 共 257 字节
///   测试：[2, 序号]
///
/// 256B 结构：
///   [0]   0xA5  头
///   [1]   0x4C  类型
///   [2]   0x03  版本
///   [3]   bit0=启用  bit7=已安装（其余位为 0）
///   [4 + 8*slot] 每条 8 字节，slot 0..30 共 31 条
///     [+0] trigger 触发码
///     [+1] bit1=run  bit2=mode（低 3 位以外必须为 0）
///     [+2] zones 分区掩码 0..63
///     [+3..5] RGB
///     [+6] bright(0..20) | breathe(0..3) << 5，最大 127
///     [+7] blink（官方固定 0）
///   [255] 0x5A 尾
///
/// 硬性约束（官方 encode/decode 双端都校验）：
///   第 0、1 条必须存在（两种联动灯效各一条基准）；
///   这两条的 trigger 只能是 0 或 80/81/84/85/104/105/153/154/155/156。
library;

import 'dart:typed_data';

class AmbientItem {
  int slot;
  int trigger;
  int run; // 0/1
  int mode; // 0/1
  int zones; // 0..63
  String color; // RRGGBB
  int bright; // 0..20
  int breathe; // 0..3
  int blink; // 固定 0

  AmbientItem({
    required this.slot,
    this.trigger = 0,
    this.run = 1,
    this.mode = 0,
    this.zones = 63,
    this.color = 'FF00FF',
    this.bright = 20,
    this.breathe = 0,
    this.blink = 0,
  });
}

class RgbAmbientCodec {
  static const int len = 256;
  static const int maxSlots = 31;
  static const int head0 = 0xA5;
  static const int head1 = 0x4C;
  static const int head2 = 0x03;
  static const int tail = 0x5A;

  /// 前两条联动灯效允许的触发码（官方白名单）
  static const List<int> triggerWhitelist = [
    80, 81, 84, 85, 104, 105, 153, 154, 155, 156,
  ];

  static int clamp(int v, int lo, int hi) => v < lo ? lo : (v > hi ? hi : v);

  static String normalizeColor(String s) => s
      .replaceAll(RegExp(r'[^0-9a-fA-F]'), '')
      .padRight(6, '0')
      .substring(0, 6)
      .toUpperCase();

  static bool isAmbient(Uint8List b) =>
      b.length == len && b[0] == head0 && b[1] == head1 && b[2] == head2;

  static bool available(Uint8List b) => b.length == len && (b[3] & 0x80) != 0;

  static bool enabled(Uint8List b) => b.length == len && (b[3] & 0x01) != 0;

  static int offsetOf(int slot) => 4 + 8 * slot;

  /// 解析；结构不合法返回空表（页面按「未配置」显示）
  static List<AmbientItem> parse(Uint8List b) {
    if (!isAmbient(b) || b[255] != tail) return const [];
    final out = <AmbientItem>[];
    for (var s = 0; s < maxSlots; s++) {
      final o = offsetOf(s);
      final flag = b[o + 1];
      if ((flag & ~0x07) != 0) return const []; // 只允许低 3 位
      final trigger = b[o];
      final has = trigger != 0 || (flag & 0x02) != 0 || b[o + 2] != 0;
      if (!has && s >= 2) continue; // 空槽
      out.add(AmbientItem(
        slot: s,
        trigger: trigger,
        run: (flag >> 1) & 1,
        mode: (flag >> 2) & 1,
        zones: b[o + 2] & 0x3F,
        color: _hex3(b, o + 3),
        bright: b[o + 6] & 0x1F,
        breathe: (b[o + 6] >> 5) & 0x07,
        blink: b[o + 7],
      ));
    }
    return out;
  }

  /// 编码：items 按 slot 落位，其余槽清零；头尾与 enabled/available 位保留 base 里的值
  static Uint8List encode(
    List<AmbientItem> items,
    Uint8List base, {
    bool? enabled,
  }) {
    final out = Uint8List(len);
    if (base.length == len) out.setAll(0, base);
    out[0] = head0;
    out[1] = head1;
    out[2] = head2;
    final avail = (out[3] & 0x80);
    final on = enabled ?? ((out[3] & 0x01) != 0);
    out[3] = avail | (on ? 1 : 0);
    for (var s = 4; s < 252; s++) {
      out[s] = 0;
    }
    for (final it in items) {
      if (it.slot < 0 || it.slot >= maxSlots) continue;
      final o = offsetOf(it.slot);
      out[o] = it.trigger & 0xFF;
      out[o + 1] = ((clamp(it.run, 0, 1) << 1) | (clamp(it.mode, 0, 1) << 2)) & 0xFF;
      out[o + 2] = clamp(it.zones, 0, 63);
      final c = normalizeColor(it.color);
      out[o + 3] = int.parse(c.substring(0, 2), radix: 16);
      out[o + 4] = int.parse(c.substring(2, 4), radix: 16);
      out[o + 5] = int.parse(c.substring(4, 6), radix: 16);
      out[o + 6] = (clamp(it.breathe, 0, 3) << 5) | clamp(it.bright, 0, 20);
      out[o + 7] = 0; // 官方固定 0
    }
    out[255] = tail;
    return out;
  }

  /// 写入前自检：返回错误文案，null 表示通过（对齐官方 validate）
  static String? validate(List<AmbientItem> items) {
    final slots = items.map((e) => e.slot).toSet();
    if (!slots.contains(0) || !slots.contains(1)) {
      return '第 0、1 条是两种联动灯效的基准，不能删除';
    }
    for (final it in items) {
      if (it.slot <= 1) {
        if (it.trigger != 0 && !triggerWhitelist.contains(it.trigger)) {
          return '联动灯效的触发码不在白名单内';
        }
      }
      if (it.bright < 0 || it.bright > 20) return '亮度只能是 0–20';
      if (it.breathe < 0 || it.breathe > 3) return '呼吸只有 4 档（0–3）';
      if (it.zones < 0 || it.zones > 63) return '分区掩码只能是 0–63';
      final c = normalizeColor(it.color);
      if (c.length != 6 || !RegExp(r'^[0-9A-F]{6}$').hasMatch(c)) {
        return '颜色必须是 6 位十六进制';
      }
    }
    return null;
  }

  /// 写帧：[1] + 256B（257 字节）
  static Uint8List buildWritePayload(Uint8List cfg) {
    final out = Uint8List(len + 1);
    out[0] = 1;
    out.setRange(1, 1 + cfg.length, cfg);
    return out;
  }

  static String _hex3(Uint8List b, int o) => [b[o], b[o + 1], b[o + 2]]
      .map((v) => v.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join();
}