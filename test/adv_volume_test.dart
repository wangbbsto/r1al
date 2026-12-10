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

  test('实机 D9 3B 回包只判断 S1-S4', () {
    final allOn = AdvD9Status.parse(Uint8List.fromList(
      [0xD9, 0x3B, 0x01, 0x01, 0x01, 0x01, 0x01, 0xE3],
    ));
    expect(allOn?.values, [true, true, true, true]);

    final only13 = AdvD9Status.parse(Uint8List.fromList(
      [0xD9, 0x3B, 0x01, 0x01, 0x00, 0x01, 0x00, 0xE3],
    ));
    expect(only13?.values, [true, false, true, false]);
  });

  test('实机 D9 3B 回包允许外层 07 FE，第1路开其余关', () {
    final s = AdvD9Status.parse(Uint8List.fromList(
      [0x07, 0xFE, 0xD9, 0x3B, 0x01, 0x01, 0x00, 0x00, 0x00, 0xE2],
    ));
    expect(s?.values, [true, false, false, false]);
  });

  test('保留旧 D9 38 回包兼容', () {
    final s = AdvD9Status.parse(Uint8List.fromList(
      [0x07, 0xFE, 0xD9, 0x38, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00],
    ));
    expect(s?.values, [false, true, false, true]);
  });

  test('D9 查询帧固定为 CAN ID 0xD93B + 01 00 00 00 00 E3', () {
    final frame = <int>[
      (advD9QueryId >> 8) & 0xFF,
      advD9QueryId & 0xFF,
      ...advD9QueryData,
    ];
    expect(frame, [0xD9, 0x3B, 0x01, 0x00, 0x00, 0x00, 0x00, 0xE3]);
  });

  test('D9 无有效回包时最多发送三条，C0 接收态只开一次', () async {
    var opens = 0;
    var sends = 0;
    final waits = <Duration>[];
    await runAdvD9Query(
      openChannel: () async => opens++,
      sendQuery: () async => sends++,
      shouldContinue: () => true,
      delay: (d) async => waits.add(d),
    );
    expect(opens, 1);
    expect(sends, 3);
    expect(waits, [advD9OpenDelay, advD9RetryDelay, advD9RetryDelay]);
  });

  test('D9 第一条就收到有效回包时不再补发', () async {
    var active = true;
    var sends = 0;
    await runAdvD9Query(
      openChannel: () async {},
      sendQuery: () async {
        sends++;
        active = false;
      },
      shouldContinue: () => active,
      delay: (_) async {},
    );
    expect(sends, 1);
  });

  test('D9 第二条收到有效回包时停止第三条', () async {
    var active = true;
    var sends = 0;
    await runAdvD9Query(
      openChannel: () async {},
      sendQuery: () async {
        sends++;
        if (sends == 2) active = false;
      },
      shouldContinue: () => active,
      delay: (_) async {},
    );
    expect(sends, 2);
  });

  test('裸 D9 3B 在任意字节位置拆成两包都能恢复状态', () {
    final data = [0xD9, 0x3B, 0x01, 0x01, 0x00, 0x01, 0x00, 0xE3];
    for (var split = 1; split < data.length; split++) {
      final parser = AdvD9StreamParser();
      final early = parser.push(data.sublist(0, split));
      final status = early ?? parser.push(data.sublist(split));
      expect(status, isNotNull, reason: 'split=$split');
      expect(status!.values, [true, false, true, false],
          reason: 'split=$split');
    }
  });

  test('07 FE 外层、无关帧和跨包 D9 3B 头可一起拼接', () {
    final parser = AdvD9StreamParser();
    expect(
      parser.push([0x07, 0xFE, 0xD9, 0x33, 0x01, 0x01, 0x00, 0x00, 0x00, 0xEA]),
      isNull,
    );
    expect(parser.push([0x07, 0xFE, 0xD9]), isNull);
    final status = parser.push([0x3B, 0x01, 0x00, 0x01, 0x00, 0x01, 0xE2]);
    expect(status, isNotNull);
    expect(status!.values, [false, true, false, true]);
  });
}
