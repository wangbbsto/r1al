/// 模块激活码计算（官方 config 页「激活模块」直译）
///
/// 官方 module 060DB114…js 原文：`n = (n<<1) ^ 4129`——这里的 **4129 是十进制**，
/// 即多项式 **0x1021**（CRC-16/CCITT，MSB-first）。曾把 4129 误当十六进制写成
/// 0x4129，导致所有模块激活都回 00（校验失败）。
/// 实测校验（回 01 成功）：
///   04 DC 29 78 39 E3 39 E3 DC 41 49 5A → 0xB762
///   04 DC 87 78 39 E3 39 E3 3A 42 49 5A → 0x1F08
/// 初值 0x5AA5；UID 前 12 字节参与（14B UID 后 2 字节被固件忽略）；
/// 每字节做 3 轮 CRC：对原字节、对累加和 a=(a+b)&255、对当前结果低字节。
library;

int uidToKey(List<int> uid) {
  var o = 23205; // 0x5AA5
  var a = 0;
  for (var c = 0; c < 12 && c < uid.length; c++) {
    final i = uid[c];
    a = (a + i) & 0xFF;
    o = _crc16Byte(o, i);
    o = _crc16Byte(o, a);
    o = _crc16Byte(o, 255 & o);
  }
  return o;
}

int _crc16Byte(int crc, int byte) {
  var n = (crc ^ (byte << 8)) & 0xFFFF;
  for (var t = 0; t < 8; t++) {
    n = (n & 0x8000) != 0 ? ((n << 1) ^ 0x1021) & 0xFFFF : (n << 1) & 0xFFFF;
  }
  return n;
}
