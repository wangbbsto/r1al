import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/proto/activation.dart';
import 'package:real_tsl/core/proto/d933.dart';
import 'package:real_tsl/core/proto/frame.dart';
import 'package:real_tsl/core/proto/gauge_state.dart';
import 'package:real_tsl/core/proto/opcodes.dart';
import 'package:real_tsl/core/proto/ota.dart';
import 'package:real_tsl/core/proto/rgb_ambient.dart';
import 'package:real_tsl/core/proto/settings.dart';
import 'package:real_tsl/core/proto/shortcut.dart';

void main() {
  group('0x55 0x7F 帧', () {
    test('编码：头/长度/校验', () {
      final f = TslFrame.encode(0xA0, const [1, 2, 3]);
      expect(f[0], 0x55);
      expect(f[1], 0x7F);
      expect(f[2], 0xA0);
      expect(f[3], 0x00);
      expect(f[4], 0x03);
      // 校验 = type + lenHi + lenLo + data
      final sum = (0xA0 + 0x00 + 0x03 + 1 + 2 + 3) & 0xFF;
      expect(f.last, sum);
    });

    test('解析回环', () {
      final f = TslFrame.encode(0xA3, List<int>.generate(76, (i) => i));
      final r = TslFrame.tryParse(f);
      expect(r, isNotNull);
      expect(r!.type, 0xA3);
      expect(r.data.length, 76);
      expect(r.consumed, f.length);
    });

    test('脏字节重同步：前面混入 D933 裸回帧后仍能解析', () {
      final acc = FrameAccumulator();
      final dirty =
          Uint8List.fromList(const [0x07, 0xFE, 0xD9, 0x01, 0x20, 0xFF]);
      expect(acc.push(dirty), isEmpty);

      final good = TslFrame.encode(0xA0, List<int>.filled(76, 0x11));
      final frames = acc.push(good);
      expect(frames.length, 1);
      expect(frames.first.type, 0xA0);
      expect(frames.first.data.length, 76);
    });

    test('半包分片：先到一半再到另一半', () {
      final acc = FrameAccumulator();
      final f = TslFrame.encode(0xB0, List<int>.generate(33, (i) => i));
      expect(acc.push(Uint8List.sublistView(f, 0, 10)), isEmpty);
      final frames = acc.push(Uint8List.sublistView(f, 10));
      expect(frames.length, 1);
      expect(frames.first.data.length, 33);
    });

    test('校验错误只跳 1 字节，不丢后续合法帧', () {
      final acc = FrameAccumulator();
      final bad =
          Uint8List.fromList(const [0x55, 0x7F, 0xA0, 0x00, 0x01, 0x00, 0x00]);
      final good = TslFrame.encode(0xA8, const [1]);
      expect(acc.push(bad), isEmpty);
      final frames = acc.push(good);
      expect(frames.length, 1);
      expect(frames.first.type, 0xA8);
    });

    test('分片大小 = MTU-3，且不低于 20', () {
      final f = TslFrame.encode(0xA3, List<int>.filled(400, 0));
      expect(f.length, 406);
      expect(TslFrame.split(f, 244).first.length, 244);
      expect(TslFrame.split(f, 20).first.length, 20);
      expect(TslFrame.split(f, 5).first.length, 20); // 下限保护
      // 首尾分片拼回去必须等于原帧
      final parts = TslFrame.split(f, 244);
      final rebuilt = <int>[];
      for (final p in parts) {
        rebuilt.addAll(p);
      }
      expect(rebuilt, f);
    });
  });

  group('0xA3 参数表', () {
    test('字段数 = 58（官方 SETTINGS 45 项 + AP 设置页补充 13 项）', () {
      expect(A3Settings.fields.length, 58);
    });

    test('反逻辑字段：0=开', () {
      final mian = A3Settings.fields.firstWhere((f) => f.id == 'mianSwitch');
      expect((mian.offset, mian.shift, mian.mask), (28, 3, 1));
      expect(mian.swOn, 0);
      expect(mian.swOff, 1);

      final led = A3Settings.fields.firstWhere((f) => f.id == 'led');
      expect((led.offset, led.shift, led.mask), (27, 4, 1));
      expect(led.swOn, 0);

      for (final id in ['frontLeftBuckle', 'frontRightBuckle', 'rearBuckle']) {
        expect(A3Settings.fields.firstWhere((f) => f.id == id).swOn, 0);
      }
    });

    test('fsd = 28/5/1（EAP 辅助）', () {
      final fsd = A3Settings.fields.firstWhere((f) => f.id == 'fsd');
      expect((fsd.offset, fsd.shift, fsd.mask), (28, 5, 1));
    });

    test('beep 21 档且默认 255', () {
      final beep = A3Settings.fields.firstWhere((f) => f.id == 'beep');
      expect(beep.options.length, 21);
      expect(beep.defaultValue, 255);
      expect((beep.offset, beep.mask), (26, 255));
    });

    test('实验室功能是 localOnly + labToggle，不是 labOnly', () {
      final lab = A3Settings.fields.firstWhere((f) => f.labToggle);
      expect(lab.id, A3Settings.labSwitchId);
      expect(lab.localOnly, isTrue);
      expect(lab.labOnly, isFalse);
      expect(lab.offset, -1);
    });

    test('decode / merge 位域回环', () {
      var buf = Uint8List(A3Settings.frameLen);
      buf = A3Settings.merge(buf, {'mianSwitch': 1, 'led': 1, 'fsd': 1});
      final mian = A3Settings.fields.firstWhere((f) => f.id == 'mianSwitch');
      final led = A3Settings.fields.firstWhere((f) => f.id == 'led');
      final fsd = A3Settings.fields.firstWhere((f) => f.id == 'fsd');
      expect(A3Settings.decodeField(buf, mian), 1);
      expect(A3Settings.decodeField(buf, led), 1);
      expect(A3Settings.decodeField(buf, fsd), 1);
      // 改回 0 不应影响其它位
      final buf2 = A3Settings.merge(buf, {'fsd': 0});
      expect(A3Settings.decodeField(buf2, fsd), 0);
      expect(A3Settings.decodeField(buf2, mian), 1);
      expect(A3Settings.decodeField(buf2, led), 1);
    });

    test('可见性：hideInSettings / labOnly / hw_ver', () {
      final arid = A3Settings.fields.firstWhere((f) => f.id == 'airAutoArid');
      // 座舱便利按需求回到参数设置页，不受 hideInSettings 隐藏
      expect(
          A3Settings.visibleInSettings(arid, labOn: false, hwVer: 0), isTrue);

      final buckle =
          A3Settings.fields.firstWhere((f) => f.id == 'frontLeftBuckle');
      expect(A3Settings.visibleInSettings(buckle, labOn: false, hwVer: 0),
          isFalse);
      expect(
          A3Settings.visibleInSettings(buckle, labOn: true, hwVer: 0), isTrue);

      final lr = A3Settings.fields.firstWhere((f) => f.id == 'lr');
      expect(A3Settings.visibleInSettings(lr, labOn: false, hwVer: 0), isTrue);
      expect(A3Settings.visibleInSettings(lr, labOn: false, hwVer: 7), isTrue);
      expect(A3Settings.visibleInSettings(lr, labOn: false, hwVer: 9), isFalse);
    });

    test('模块总开关语义：byte28 bit3 = 0 为启用', () {
      final enabled = Uint8List(76);
      expect(A3Settings.moduleEnabled(enabled), isTrue);
      final disabled = A3Settings.setModuleEnabled(enabled, false);
      expect(A3Settings.moduleEnabled(disabled), isFalse);
    });
  });

  group('激活码（官方 060DB114.uidToKey）', () {
    // 官方 JS 里多项式写的是十进制 4129 = 0x1021（CRC-16/CCITT），初值 0x5AA5，取前 12B
    test('UID 00..0B → 0xB468', () {
      final uid = List<int>.generate(14, (i) => i);
      expect(uidToKey(uid), 0xB468);
    });

    test('实测向量：04DC2978… → 0xB762（模块回 01）', () {
      const hex = '04DC297839E339E3DC41495A';
      final u = [
        for (var i = 0; i < 24; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16)
      ];
      expect(uidToKey(u), 0xB762);
    });

    test('实测向量：04DC8778… → 0x1F08（模块回 01）', () {
      const hex = '04DC877839E339E33A42495A';
      final u = [
        for (var i = 0; i < 24; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16)
      ];
      expect(uidToKey(u), 0x1F08);
    });

    test('只取前 12 字节，后 2 字节无关', () {
      final a = List<int>.generate(14, (i) => i);
      final b = List<int>.generate(14, (i) => i);
      b[12] = 0xFF;
      b[13] = 0xFE;
      expect(uidToKey(a), uidToKey(b));
    });
  });

  group('D933（0xC0 数据调试通道）', () {
    test('eap 开 = D9 33 01 01 01 01 00 EA', () {
      final f = D933Frame.encode(D933Frame.subBitOp, 0x01, 0x01);
      expect(f.length, 8);
      expect(f.sublist(0, 7), [0xD9, 0x33, 0x01, 0x01, 0x01, 0x01, 0x00]);
      expect(f[7], 0xEA);
    });

    test('全部打开 = …0F 00 E6 / 全部关闭 = …00 00 E9', () {
      expect(D933Frame.encode(D933Frame.subAll, 0x0F, 0x00)[7], 0xE6);
      expect(D933Frame.encode(D933Frame.subAll, 0x00, 0x00)[7], 0xE9);
    });

    test('CAN ID + 数据拆分', () {
      final f = D933Frame.encode(D933Frame.subBitOp, 0x02, 0x01);
      expect((f[0] << 8) | f[1], 0xD933);
      expect(f.sublist(2).length, 6);
    });

    test('调试输入串与解析回环', () {
      final f0 = D933Frame.encode(D933Frame.subBitOp, 0x02, 0x01);
      final txt = 'D933,' +
          f0
              .sublist(2)
              .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
              .join(' ');
      expect(txt.startsWith('D933,'), isTrue);
      final bytes = parseDebugInput(txt);
      expect(bytes, isNotNull);
      expect(bytes!.length, 8);
      expect(bytes[0], 0xD9);
      expect(bytes[1], 0x33);
    });
  });

  group('0xAB 快捷指令 256B', () {
    test('解析空配置', () {
      expect(ShortcutCodec.parseEntries(Uint8List(256)), isEmpty);
    });

    test('写入 + 解析回环', () {
      final bytes = ShortcutCodec.buildBytes(
        const [ShortcutEntry(0, 2, 91), ShortcutEntry(1, 3, 94)],
        Uint8List(256),
      );
      final list = ShortcutCodec.parseEntries(bytes);
      expect(list.length, 2);
      expect(list[0].btn, 2);
      expect(list[0].fun, 91);
      expect(list[1].fun, 94);
    });
  });

  group('OTA', () {
    test('页大小 1026 = 1024 内容 + 2B 页号', () {
      final bin = Uint8List(1024 * 2 + 10);
      final b = OtaBuilder(pageSize: 1026, uid: Uint8List(14), isApp: 1);
      final pages = b.buildPages(bin);
      expect(pages.length, 3);
      expect(pages.every((p) => p.raw.length == 1026), isTrue);
      expect((pages[1].raw[0] << 8) | pages[1].raw[1], 1);
    });

    test('准备/开始/完成帧 = [isApp] + 14B UID', () {
      final b = OtaBuilder(
          pageSize: 1026,
          uid: Uint8List.fromList(List<int>.generate(14, (i) => i)));
      expect(b.buildPrepare().length, 15);
      expect(b.buildStart().length, 15);
      expect(b.buildDone().length, 15);
      expect(b.buildVerify(3).length, 16);
      expect(b.buildVerify(3)[1], 3);
    });
  });

  group('0xB0 车辆状态帧', () {
    // 由官方 parseGaugeFrame 的位定义构造：速度60 D档 左转 SOC80 里程1234.5
    // 四轮 0x2C(44 → 1.1bar) 电门125/250 后电机20kW 前电机10kW
    final hex = [
      0x3c,
      0x18,
      0x00,
      0x50,
      0x40,
      0x0e,
      0x0c,
      0x00,
      0x2c,
      0x2c,
      0x2c,
      0x2c,
      0x7d,
      0x28,
      0xa0,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
      0x00,
    ];

    test('基础字段', () {
      final g = GaugeCodec.parse(Uint8List.fromList(hex));
      expect(g.speed, '60');
      expect(g.gearLabel, 'D');
      expect(g.turnLabel, '左转');
      expect(g.turnLeftActive, isTrue);
      expect(g.batteryPercent, '80%');
      expect(g.odometer, '1234.5 km');
      expect(g.pressures, ['1.1', '1.1', '1.1', '1.1']);
      expect(g.accel, '50%');
      expect(g.rearKw, 20);
      expect(g.frontKw, 10);
      expect(g.totalKw, 30);
      expect(g.hasFullFrame, isTrue);
    });

    test('短帧只解析前段（len>=4 即可出速度/档位）', () {
      final g = GaugeCodec.parse(Uint8List.fromList(hex.sublist(0, 4)));
      expect(g.speed, '60');
      expect(g.hasFullFrame, isFalse);
      expect(g.odometer, '--');
    });
  });

  group('opcode 常量', () {
    test('官方 4.0.2 实际发送的 16 个', () {
      expect(Op.queryInfo, 0xA0);
      expect(Op.writeParams, 0xA3);
      expect(Op.restoreDefault, 0xA4);
      expect(Op.reboot, 0xA5);
      expect(Op.vehicleCtrl, 0xA7);
      expect(Op.bleKey, 0xA8);
      expect(Op.shortcutCfg, 0xAB);
      expect(Op.deactivate, 0xAD);
      expect(Op.activate, 0xAF);
      expect(Op.gaugeSub, 0xB0);
      expect(Op.rgb, 0xB9);
      expect(Op.addBleBtn, 0xBA);
      expect(Op.execFun, 0xBB);
      expect(Op.custom, 0xC0);
      expect(Op.gaugeDisp, 0xD0);
      expect(Op.bleHost, 0xF0);
    });

    // 官方 pages/vehicleControl/services/seatMemorySlots.js：
    // 主驾 52/54/56 + 女王 58 + 露营 60；副驾 62/64/66 + 女王 68 + 露营 70
    test('座椅记忆：主驾女王 58 / 露营 60，副驾女王 68 / 露营 70', () {
      expect(VehicleCmd.memoryDriverQueen, 58);
      expect(VehicleCmd.memoryDriverCamp, 60);
      expect(VehicleCmd.memoryPassengerQueen, 68);
      expect(VehicleCmd.memoryPassengerCamp, 70);
      expect(VehicleCmd.memoryDriver1, 52);
      expect(VehicleCmd.memoryPassenger3, 66);
    });

    test('座椅按摩：主驾 18/19，副驾 20/21（官方 data-code 18/20 +1 开）', () {
      expect(VehicleCmd.massageDriverOff, 18);
      expect(VehicleCmd.massageDriverOn, 19);
      expect(VehicleCmd.massagePassengerOff, 20);
      expect(VehicleCmd.massagePassengerOn, 21);
    });

    test('滚轮走 0xBB 功能码', () {
      expect(FunCmd.wheelLeftUp, 141);
      expect(FunCmd.wheelLeftDown, 142);
      expect(FunCmd.wheelLeftLeft, 143);
      expect(FunCmd.wheelLeftRight, 144);
      expect(FunCmd.wheelLeftCenter, 140);
      expect(FunCmd.wheelRightUp, 146);
      expect(FunCmd.wheelRightCenter, 24);
    });
  });

  test('氛围灯 ambient 8B×31：头尾/位域/回环', () {
    final base = Uint8List(RgbAmbientCodec.len)..[3] = 0x81;
    final cfg = RgbAmbientCodec.encode([
      AmbientItem(slot: 0, trigger: 84, zones: 63, color: '22D3EE', bright: 18, breathe: 1),
      AmbientItem(slot: 1, trigger: 153, zones: 15, color: 'F472B6', bright: 14),
      AmbientItem(slot: 5, trigger: 104, zones: 21, color: 'FBBF24', bright: 20, breathe: 3, mode: 1),
    ], base);
    expect(cfg[0], 0xA5);
    expect(cfg[1], 0x4C);
    expect(cfg[2], 0x03);
    expect(cfg[3], 0x81); // 已安装 + 启用
    expect(cfg[255], 0x5A);
    // slot 0 首字节布局：trigger / (run<<1 | mode<<2) / zones / RGB / bright|breathe<<5
    expect(cfg[4], 84);
    expect(cfg[5], 0x02); // run=1 mode=0
    expect(cfg[6], 63);
    expect([cfg[7], cfg[8], cfg[9]], [0x22, 0xD3, 0xEE]);
    expect(cfg[10], (1 << 5) | 18);
    expect(cfg[11], 0); // blink 固定 0
    // slot 5
    final o = RgbAmbientCodec.offsetOf(5);
    expect(cfg[o], 104);
    expect(cfg[o + 1], 0x06); // run=1 mode=1
    expect(cfg[o + 2], 21);
    // 回环
    final back = RgbAmbientCodec.parse(cfg);
    expect(back.length, 3);
    expect(back[0].trigger, 84);
    expect(back[0].bright, 18);
    expect(back[0].breathe, 1);
    expect(back[2].slot, 5);
    expect(back[2].mode, 1);
    expect(back[2].zones, 21);
    // 写帧 257B：[1] + 256B
    final frame = RgbAmbientCodec.buildWritePayload(cfg);
    expect(frame.length, 257);
    expect(frame[0], 1);
    expect(frame[256], 0x5A);
  });

  test('氛围灯 ambient 校验：前两条必填 / 亮度 20 上限 / 呼吸 3 上限', () {
    final only0 = [AmbientItem(slot: 0, trigger: 84)];
    expect(RgbAmbientCodec.validate(only0), isNotNull); // 缺 slot 1
    expect(
        RgbAmbientCodec.validate(
            [AmbientItem(slot: 0), AmbientItem(slot: 1)]),
        isNull);
    expect(
        RgbAmbientCodec.validate([
          AmbientItem(slot: 0),
          AmbientItem(slot: 1),
          AmbientItem(slot: 2, bright: 21),
        ]),
        isNotNull);
    expect(
        RgbAmbientCodec.validate([
          AmbientItem(slot: 0),
          AmbientItem(slot: 1),
          AmbientItem(slot: 2, breathe: 4),
        ]),
        isNotNull);
    // 头不对不当成 ambient
    expect(RgbAmbientCodec.isAmbient(Uint8List(256)), isFalse);
  });
}
