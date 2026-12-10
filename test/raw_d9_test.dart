import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/ble/ble_service.dart';
import 'package:real_tsl/core/proto/adv_volume.dart';
import 'package:real_tsl/core/proto/opcodes.dart';

void main() {
  test('实机裸 D9 3B 回包合成 0xC0 帧，调试页/音量面板都能收到', () async {
    final ble = BleService();
    final next = ble.rxFrames.first.timeout(const Duration(seconds: 2));
    ble.injectNotify([0xD9, 0x3B, 0x01, 0x01, 0x00, 0x00, 0x00, 0xE2]);
    final frame = await next;
    expect(frame.type, Op.custom);
    expect(frame.data[0], 0x07);
    expect(frame.data[1], 0xFE);
    expect(AdvD9Status.parse(frame.data)?.values, [true, false, false, false]);
  });

  test('旧 D9 38 回包已带 07 FE 时不重复拼 CAN ID', () async {
    final ble = BleService();
    final next = ble.rxFrames.first.timeout(const Duration(seconds: 2));
    ble.injectNotify(Uint8List.fromList(
      [0x07, 0xFE, 0xD9, 0x38, 0x01, 0x01, 0x01, 0x01, 0x01, 0xE3],
    ));
    final frame = await next;
    expect(frame.type, Op.custom);
    expect(frame.data.take(4).toList(), [0x07, 0xFE, 0xD9, 0x38]);
    expect(AdvD9Status.parse(frame.data)?.values, [true, true, true, true]);
  });
}
