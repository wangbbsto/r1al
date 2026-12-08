// 高级功能命令集验证：R20/V14 5 行开关 + D933 调试帧编码
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:real_tsl/core/proto/d933.dart';

String _hexOf(Uint8List b) => b
    .map((x) => x.toRadixString(16).padLeft(2, '0').toUpperCase())
    .join(' ');

void main() {
  test('parseDebugInput 还原完整帧', () {
    // 官方输入格式 → 完整 8 字节帧
    expect(_hexOf(Uint8List.fromList(
            parseDebugInput('D933,01 01 01 01 00 EA')!)),
        'D9 33 01 01 01 01 00 EA');
    expect(_hexOf(Uint8List.fromList(
            parseDebugInput('D933,01 02 00 00 00 E9')!)),
        'D9 33 01 02 00 00 00 E9');
    // 0x 前缀 ID + 中文逗号
    expect(_hexOf(Uint8List.fromList(
            parseDebugInput('0x07FE，D9 01 0F 20 FF 00 00 00')!)),
        '07 FE D9 01 0F 20 FF 00 00 00');
    // 无逗号纯数据
    expect(_hexOf(Uint8List.fromList(parseDebugInput('01 02 03')!)),
        '01 02 03');
    // 官方允许 3 位 CAN ID（D93 → 0x0093）
    expect(_hexOf(Uint8List.fromList(parseDebugInput('D93,01 01')!)),
        '0D 93 01 01');
    // 少于 3 位的 ID 非法
    expect(parseDebugInput('D9,01 01'), isNull);
  });

  test('帧解析回环', () {
    final f = D933Frame.encode(D933Frame.subBitOp, 0x05, 0x01);
    final r = D933Frame.tryParse(f);
    expect(r, isNotNull);
    expect(r!.sub, D933Frame.subBitOp);
    expect(r.a, 0x05);
    expect(r.b, 0x01);
  });

  test('高级功能 4 项开关帧与用户提供一致', () {
    final expectOn = <String, String>{
      '红绿灯感知': 'D9 34 01 01 01 00 00 EC',
      '屏蔽道路限速': 'D9 3B 01 01 01 00 00 E3',
      'Eap': 'D9 3D 01 01 01 00 00 E5',
      '解锁 85 米召唤': 'D9 3E 01 01 01 00 00 E6',
    };
    final expectOff = <String, String>{
      '红绿灯感知': 'D9 34 01 01 00 00 00 ED',
      '屏蔽道路限速': 'D9 3B 01 01 00 00 00 E2',
      'Eap': 'D9 3D 01 01 00 00 00 E4',
      '解锁 85 米召唤': 'D9 3E 01 01 00 00 00 E7',
    };
    expect(R20Preset.switches.length, 5);
    expect(R20Preset.switches.first.name, '红绿灯感知');
    // Fsd 固定在最后一行，且不发任何指令（canId = 0）
    expect(R20Preset.switches.last.name, 'Fsd');
    expect(R20Preset.switches.last.desc, '智能辅助驾驶');
    expect(R20Preset.switches.last.canId, 0);
    for (final p in R20Preset.switches) {
      if (p.canId == 0) continue; // Fsd 娱乐开关，本地状态不发帧
      expect(_hexOf(p.build(true)), expectOn[p.name], reason: '${p.name} 开');
      expect(_hexOf(p.build(false)), expectOff[p.name], reason: '${p.name} 关');
    }
  });
}
