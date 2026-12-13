import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/proto/battery.dart';
import 'package:real_tsl/core/proto/battery_cell.dart';

/// 0xD1 电芯帧：`[帧序号, ?, v0Lo, v0Hi, v1Lo, v1Hi, v2Lo, v2Hi]`
Uint8List cellFrame(int index, List<int> mv10) {
  final b = BytesBuilder();
  b.addByte(index);
  b.addByte(0);
  for (final v in mv10) {
    b.addByte(v & 0xFF); // 0.1mV 单位
    b.addByte((v >> 8) & 0xFF);
  }
  return b.toBytes();
}

/// 30B 总览帧：剩余 40Kwh / 当前容量 50Kwh / 出厂容量 55Kwh
Uint8List overviewFrame({int factoryRaw = 550}) {
  final o = Uint8List(30);
  void u16(int at, int v) {
    o[at] = v & 0xFF;
    o[at + 1] = (v >> 8) & 0xFF;
  }

  u16(0, 40000); // 电压 400.00V
  u16(2, 0); // 电流
  u16(12, 2000); // 剩余 40.0Kwh（0.02Kwh）
  u16(14, 2500); // 当前容量 50.0Kwh
  u16(16, 0); // 保留电量
  o[21] = factoryRaw & 0xFF;
  o[22] = (factoryRaw >> 8) & 0xFF;
  return o;
}

void main() {
  group('0xD1 电芯：串数不止 12', () {
    test('第 13–15 串能写进去（旧实现固定 12 槽会整帧丢弃）', () {
      final st = BatteryCellCodec.createState();
      // 帧序号 4 = 第 13、14、15 串
      BatteryCellCodec.parse(cellFrame(4, [33000, 33010, 33020]), st);
      expect(st.filled.length, 3);
      expect(st.filled.first.$1, 12); // 0-based 串号 12 = Cell 13
      expect(st.filled.map((e) => e.$1).toList(), [12, 13, 14]);
      expect(st.filled.first.$2, closeTo(3.3, 1e-6));
    });

    test('多帧累积：0/1/2/3/4 共 15 串，按串号升序', () {
      final st = BatteryCellCodec.createState();
      for (var i = 0; i < 5; i++) {
        BatteryCellCodec.parse(
            cellFrame(i, [33000 + i * 10, 33005 + i * 10, 33010 + i * 10]), st);
      }
      expect(st.count, 15);
      expect(st.filled.length, 15);
      expect(st.filled.last.$1, 14);
      expect(st.cells.length, 15);
    });

    test('没读到的串不占位（空洞跳过）', () {
      final st = BatteryCellCodec.createState();
      BatteryCellCodec.parse(cellFrame(2, [33000, 33000, 33000]), st);
      BatteryCellCodec.parse(cellFrame(0, [33000, 33000, 33000]), st);
      expect(st.count, 6);
      expect(st.filled.map((e) => e.$1).toList(), [0, 1, 2, 6, 7, 8]);
    });

    test('电压为 0 的串视为未读到', () {
      final st = BatteryCellCodec.createState();
      BatteryCellCodec.parse(cellFrame(0, [33000, 0, 33000]), st);
      expect(st.filled.map((e) => e.$1).toList(), [0, 2]);
    });

    test('帧序号超 300 钳到 300（官方 s>300 上限）', () {
      final st = BatteryCellCodec.createState();
      final r = BatteryCellCodec.parse(cellFrame(200, [33000, 33000, 33000]), st);
      expect(r!.index, 300);
      expect(st.filled.first.$1, 300);
    });

    test('reset 清空累积', () {
      final st = BatteryCellCodec.createState();
      BatteryCellCodec.parse(cellFrame(0, [33000, 33000, 33000]), st);
      st.reset();
      expect(st.count, 0);
      expect(st.filled, isEmpty);
      expect(st.maxVol, 0);
      expect(st.minVol, 255);
    });
  });

  group('出厂容量', () {
    test('默认用模块上报值算健康', () {
      final ov = BatteryCodec.parse(overviewFrame());
      expect(ov!.factoryKwh, '55.00 KWH');
      expect(ov.capacityKwh, '50.00 KWH');
      expect(ov.remainingKwh, '40.00 KWH');
      expect(ov.realSoc, '80.00 %');
      expect(ov.health, '90.91 %');
    });

    test('手填出厂容量覆盖模块值，健康随之重算', () {
      final ov = BatteryCodec.parse(overviewFrame(), factoryOverride: 60);
      expect(ov!.factoryKwh, '60.00 KWH');
      expect(ov.health, '83.33 %');
      expect(ov.realSoc, '80.00 %'); // 实际 SOC 不受出厂容量影响
    });

    test('手填 0 或缺省视为不覆盖', () {
      final a = BatteryCodec.parse(overviewFrame(), factoryOverride: 0);
      expect(a!.factoryKwh, '55.00 KWH');
      final b = BatteryCodec.parse(overviewFrame());
      expect(b!.health, a.health);
    });
  });
}