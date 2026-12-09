// 激活码算法验证：与 Python 独立实现交叉对比（官方 uidToKey 直译，poly=0x1021）
import 'package:flutter_test/flutter_test.dart';

import 'package:real_tsl/core/proto/activation.dart';

void main() {
  test('uidToKey 与独立实现一致', () {
    final uidBytes = List<int>.from([
      0x11,
      0x22,
      0x33,
      0x44,
      0x55,
      0x66,
      0x77,
      0x88,
      0x99,
      0xAA,
      0xBB,
      0xCC,
      0xDD,
      0xEE
    ]);
    expect(uidToKey(uidBytes), 0x26D8);
    expect((uidToKey(uidBytes) >> 8) & 0xFF, 0x26);
    expect(uidToKey(uidBytes) & 0xFF, 0xD8);

    final uid2 = List<int>.from([
      0xE0,
      0x4E,
      0x7A,
      0x1C,
      0x69,
      0x29,
      0x00,
      0x01,
      0x02,
      0x03,
      0x04,
      0x05,
      0xAA,
      0x06
    ]);
    expect(uidToKey(uid2), 0xD3CC);
  });

  test('UID 后 2 字节不参与计算', () {
    final uid14 = List<int>.from([
      0x11,
      0x22,
      0x33,
      0x44,
      0x55,
      0x66,
      0x77,
      0x88,
      0x99,
      0xAA,
      0xBB,
      0xCC,
      0xDD,
      0xEE
    ]);
    final uid12 = uid14.sublist(0, 12);
    expect(uidToKey(uid14), uidToKey(uid12));
  });
}
