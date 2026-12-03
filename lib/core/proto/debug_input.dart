/// 调试输入解析（"ID,数据" → 帧字节），与具体 CAN ID 无关。
library;

/// 解析调试框输入 "ID,数据" 为完整帧字节：
/// - ID：紧凑 hex，两字符一字节（D933 → D9 33；0x07FE → 07 FE）
/// - 数据：空格分隔的 hex 字节
/// - 无逗号：整体按空格分隔字节解析
/// 例：D933,01 01 01 01 00 EA → [D9 33 01 01 01 01 00 EA]
List<int>? parseDebugInput(String s) {
  final parts = s.split(RegExp(r'[,，]'));
  final bytes = <int>[];
  for (var i = 0; i < parts.length; i++) {
    var body = parts[i].trim();
    if (body.isEmpty) continue;
    if (body.toLowerCase().startsWith('0x')) body = body.substring(2);
    if (i == 0 && parts.length > 1) {
      if (body.length.isOdd) return null;
      for (var k = 0; k < body.length; k += 2) {
        final v = int.tryParse(body.substring(k, k + 2), radix: 16);
        if (v == null) return null;
        bytes.add(v);
      }
    } else {
      for (final u in body.split(RegExp(r'[\s]+'))) {
        if (u.isEmpty) continue;
        final v = int.tryParse(u, radix: 16);
        if (v == null || v > 0xFF) return null;
        bytes.add(v);
      }
    }
  }
  return bytes;
}
