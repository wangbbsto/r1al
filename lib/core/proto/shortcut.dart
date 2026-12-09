/// 快捷指令 / 蓝牙按钮 256B 配置编解码（对齐官方 & 韩文复刻）
library;

///
/// 256B = 127 槽 × 2B，槽 N: [0]=按钮码(btn) [1]=动作码(fun)；末 2 字节保留。
/// 读取：0xAB [0x02] → 模块回 256B
/// 写入：0xAB [256B]
/// 执行：0xBB [fun]（官方 executeAction 发动作码，非槽号）
import 'dart:typed_data';

class ShortcutEntry {
  final int slot;
  final int btn;
  final int fun;
  const ShortcutEntry(this.slot, this.btn, this.fun);
}

class ShortcutCodec {
  static const int configLen = 256;
  static const int maxSlots = 127; // 0..126；末 2 字节保留

  /// 解析 256B → 非空槽列表（btn=0 为空槽）
  static List<ShortcutEntry> parseEntries(Uint8List bytes) {
    if (bytes.length != configLen) return const [];
    final out = <ShortcutEntry>[];
    for (var s = 0; s < maxSlots; s++) {
      final btn = bytes[s * 2];
      if (btn == 0) continue;
      out.add(ShortcutEntry(s, btn, bytes[s * 2 + 1]));
    }
    return out;
  }

  /// 由条目列表构建 256B（槽按 index 填，多余槽清零，末 2 字节保留原值）
  static Uint8List buildBytes(List<ShortcutEntry> entries, Uint8List base) {
    final b = base.length == configLen
        ? Uint8List.fromList(base)
        : Uint8List(configLen);
    for (var s = 0; s < maxSlots; s++) {
      if (s < entries.length) {
        b[s * 2] = entries[s].btn;
        b[s * 2 + 1] = entries[s].fun;
      } else {
        b[s * 2] = 0;
        b[s * 2 + 1] = 0;
      }
    }
    return b;
  }
}
