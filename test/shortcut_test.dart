// 快捷指令 256B 编解码 + 电池总览帧解析
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:tsl_control/core/data/module_catalog.dart';
import 'package:tsl_control/core/proto/battery.dart';
import 'package:tsl_control/core/proto/shortcut.dart';

void main() {
  test('256B 编解码：槽结构 127×2B 末 2 字节保留', () {
    final base = Uint8List(256);
    // 槽 0: btn=10, fun=20；槽 5: btn=30, fun=40
    base[0] = 10;
    base[1] = 20;
    base[10] = 30;
    base[11] = 40;
    // 末 2 字节保留值
    base[254] = 0xAA;
    base[255] = 0xBB;

    final entries = ShortcutCodec.parseEntries(base);
    expect(entries.length, 2);
    expect(entries[0].slot, 0);
    expect(entries[0].btn, 10);
    expect(entries[0].fun, 20);
    expect(entries[1].slot, 5);
    expect(entries[1].btn, 30);
    expect(entries[1].fun, 40);

    // 重建：2 条 → 槽0/槽1，其余清零，末 2 字节保留
    final rebuilt = ShortcutCodec.buildBytes(entries, base);
    expect(rebuilt.length, 256);
    expect(rebuilt[0], 10);
    expect(rebuilt[1], 20);
    expect(rebuilt[2], 30);
    expect(rebuilt[3], 40);
    expect(rebuilt[4], 0);
    expect(rebuilt[254], 0xAA);
    expect(rebuilt[255], 0xBB);
  });

  test('中文表：按钮/动作码反查', () {
    expect(ModuleCatalog.buttonName(38), '左前车窗升键 拉2次');
    expect(ModuleCatalog.buttonName(2), '左滚轮 双击');
    expect(ModuleCatalog.actionName(1), '主驾坐椅 前移');
    expect(ModuleCatalog.actionName(202), '主驾座椅 记忆3');
    // 未知码
    expect(ModuleCatalog.actionName(255), isNull);
  });

  test('电池总览帧解析', () {
    // u32 小端读取。电压 400.00V(0x9C40)，电流 -10.0A(0x64)
    // u32(21) 布局：bit0-9 出厂容量，bit10-19 里程(1.61)，bit20-21 预热，bit22-30 温度
    // 温度 25℃ → >>22&511=130；里程 100KM → >>10&1023=62
    // v = 130<<22 | 62<<10 = 0x2080F800 → b21=0x00 b22=0xF8 b23=0x80 b24=0x20
    final b = Uint8List(28);
    b[0] = 0x40;
    b[1] = 0x9C; // 电压 400.00
    b[2] = 0x64;
    b[3] = 0x00; // 电流 -10.0
    // 18..20: 单体最高 0.002*(低12)=2100→4.200V；最低 2000→4.000V
    b[18] = 0x34;
    b[19] = 0x08;
    b[20] = 0x7D; // f18=0x7D0834 → 低12=2100(4.2V) 高12=0x7D0(4.0V)
    b[21] = 0x00;
    b[22] = 0xF8;
    b[23] = 0x80;
    b[24] = 0x20;
    // 里程字段 u24(25)>>6：5000 → 0x4E200<<? (5000<<6)=0x4E200 → b25=0x00 b26=0xE2 b27=0x04
    b[25] = 0x00;
    b[26] = 0xE2;
    b[27] = 0x04;

    final ov = BatteryCodec.parse(b);
    expect(ov, isNotNull);
    expect(ov!.voltage, '400.00 V');
    expect(ov.current, '-10.0 A');
    expect(ov.powerKw, '-4.00 KW');
    expect(ov.cellMax, '4.200 V');
    expect(ov.cellMin, '4.000 V');
    expect(ov.temp, '25.0 ℃');
    expect(ov.heating, false);
    // 里程 = 1.61 * ((v>>10)&1023) = 1.61 * 62 = 99.82
    expect(ov.rangeKm, '99.82 KM');
  });
}
