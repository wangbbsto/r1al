import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/proto/adv_volume.dart';

void main() {
  test('音量 UI 百分比映射到 beep raw', () {
    expect(advBeepRaw(5), 1);
    expect(advBeepRaw(10), 2);
    expect(advBeepRaw(25), 5);
    expect(advBeepRaw(35), 7);
    expect(advBeepRaw(100), 255);
    expect(advBeepPercent(1), 5);
    expect(advBeepPercent(5), 25);
  });

  test('D9 回包只判断 S1-S4', () {
    final allOn = AdvD9Status.parse(Uint8List.fromList(
      [0xD9, 0x38, 0x01, 0x01, 0x01, 0x01, 0x01, 0xE3],
    ));
    expect(allOn?.values, [true, true, true, true]);

    final only13 = AdvD9Status.parse(Uint8List.fromList(
      [0xD9, 0x38, 0x01, 0x01, 0x00, 0x01, 0x00, 0xE3],
    ));
    expect(only13?.values, [true, false, true, false]);
  });

  test('D9 回包允许外层 07 FE 与校验位不同', () {
    final s = AdvD9Status.parse(Uint8List.fromList(
      [0x07, 0xFE, 0xD9, 0x38, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00],
    ));
    expect(s?.values, [false, true, false, true]);
  });
}
