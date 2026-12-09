/// 0xB0 车辆状态帧解析（逐字段对齐官方 `F8FB8B01…js` 的 `parseGaugeFrame`）
///
/// 帧 = 小端 u32 序列：
///    u32@0 : speed(bit0-8) gear(bit9-11) turn(bit12-13) AP(bit14-15)
///            door(bit16-19) light(bit20-23 + bit27) SOC(bit24-30)
///            light 还含 `(b[4]<<1)&32` 一位
///    u32@4 : keepScreenOn(bit0,1=关) frunk(bit1) aspect(bit2) sport(bit3)
///            trunk(bit5) odometer(bit6-31, /10 km)
///    b[8..11]  : 四轮胎压 ×0.025 bar（0/255 = 无效）
///    u32@12 : accel(bit0-7, /250*100%) 后电机(bit8-18 有符号/2)
///            前电机(bit19-29 有符号/2)
///    b[15..17]: 海拔 = (u24>>>6 &0x3FFF) 有符号；b17 高位含电池加热(>>4&3)、
///              单位(>>6&1)、手扶提醒(>>7&1)
///    u32@18 : 四轮刹车温度 (10bit - 40)，第 4 个跨 b[22]
///    u32@23 : 鼓风机 5×(bit0-9)、蒸发器 5×(bit10-20)、座舱温度 0.1×(bit21-31)-40
///    b[27]  : 环境温度 ×0.5 - 40
///    u32@28 : 电芯电压 0.002×(bit0-11)、剩余里程 1.61×(bit12-21)、
///             电池温度 0.5×(bit22-31)-40
///    u16@31 : 限速 5×(bit7-11)（仅 2≤gear≤4）、盲区 bit12-13 / bit14-15
library;

import 'dart:typed_data';

class GaugeState {
  // ---- u32@0 ----
  String speed = '--';
  int speedRaw = 0;
  bool speedType = false; // 档位有效（1..4）时才算有速度
  String unit = 'KM/H';
  int gear = 0;
  String gearLabel = '-';
  int turn = 0;
  String turnLabel = '关闭';
  bool turnLeftActive = false;
  bool turnRightActive = false;
  int autoPilot = 0;
  String autoPilotLabel = '-';
  int light = 0;
  int door = 0;
  List<({String name, bool open})> doors = const [
    (name: '左前门', open: false),
    (name: '右前门', open: false),
    (name: '左后门', open: false),
    (name: '右后门', open: false),
  ];
  String batteryPercent = '--';

  // ---- u32@4 ----
  bool keepScreenOn = true;
  bool aspect = false;
  bool sport = false;
  bool frunkOpen = false;
  bool trunkOpen = false;
  String odometer = '--';

  // ---- 胎压 / 功率 ----
  List<String> pressures = const ['--', '--', '--', '--'];
  String accel = '0%';
  int frontKw = 0;
  int rearKw = 0;
  int totalKw = 0;

  // ---- 扩展区（len>=33）----
  bool hasFullFrame = false;
  String altitude = '--';
  int battHeat = 0;
  String battHeatLabel = '关闭';
  bool speedUnitsKmh = true;
  bool handsOn = false;
  List<int> brakeTemp = const [-40, -40, -40, -40];
  int hvacBlowerRpm = 0;
  int evapWatts = 0;
  String cabinTemp = '--';
  String ambient = '--';
  String cellVoltage = '--';
  String remainRange = '--';
  String batteryTemp = '--';
  int speedLimit = 0;
  List<int> blindSpot = const [0, 0];

  // ---- 兼容旧字段 ----
  String get lightText => light == 0 ? '关闭' : lightHex;
  String get lightHex =>
      '0x${light.toRadixString(16).toUpperCase().padLeft(2, '0')}';
  String get frunk => frunkOpen ? '开' : '关';
  String get trunk => trunkOpen ? '开' : '关';

  /// 兼容：旧代码把胎压当单个字符串用（左前）
  String get pressure => pressures.first;
  String get powerKw => '$totalKw KW';
  String get hvac => '$hvacBlowerRpm RPM';
  String get blindSpotText =>
      blindSpot.map((v) => GaugeCodec.blindLabels[v]).join(' / ');
}

class GaugeCodec {
  static const gears = ['0', 'P', 'R', 'N', 'D'];
  static const turns = ['关闭', '左转', '右转', '双闪'];
  static const turnSignals = ['none', 'left', 'right', 'both'];
  static const apLabel = ['-', 'AP', 'AP', 'AP'];
  static const blindLabels = ['无', '近距', '中距', '危险'];
  static const heatLabels = ['关闭', '加热', '预热', '保温'];
  static const tireNames = ['左前', '右前', '左后', '右后'];

  /// 官方 doorList 位序：左前0 右前2 左后1 右后3
  static const doorBits = [
    ('左前门', 0),
    ('右前门', 2),
    ('左后门', 1),
    ('右后门', 3),
  ];

  static int _u8(Uint8List b, int i) => b.length > i ? b[i] & 0xFF : 0;

  /// 胎压：0x00/0xFF 视为无效，否则 ×0.025 bar
  static String _tire(Uint8List b, int i) {
    final v = _u8(b, i);
    if (v == 0 || v == 255) return '--';
    return (0.025 * v).toStringAsFixed(1);
  }

  static int _u32(Uint8List b, int i) =>
      (_u8(b, i + 3) << 24) |
      (_u8(b, i + 2) << 16) |
      (_u8(b, i + 1) << 8) |
      _u8(b, i);

  /// 取 [bits] 位有符号数（官方 `p(v, bits)`）
  static int _signed(int v, int bits) {
    final m = 1 << bits;
    return v >= (1 << (bits - 1)) ? v - m : v;
  }

  static GaugeState parse(Uint8List b) {
    final g = GaugeState();
    if (b.length < 4) return g;

    // ---------------- u32@0 ----------------
    var P = _u32(b, 0);
    final speedRaw = P & 0x1FF; // 9 bit
    final gear = (P >> 9) & 7;
    final gearValid = gear >= 1 && gear <= 4;
    g.speedRaw = speedRaw;
    g.speedType = gearValid;
    g.speed = gearValid ? '$speedRaw' : '--';
    g.gear = gear;
    g.gearLabel = gear <= 4 ? gears[gear] : '--'; // 5-7 为非法值，官方同样不显示
    g.turn = (P >> 12) & 3;
    g.turnLabel = turns[g.turn];
    g.turnLeftActive = (g.turn & 1) != 0;
    g.turnRightActive = (g.turn & 2) != 0;
    g.autoPilot = (P >> 14) & 3;
    g.autoPilotLabel = apLabel[g.autoPilot];
    g.door = (P >> 16) & 15;
    g.doors = [
      for (final (name, bit) in doorBits)
        (name: name, open: ((g.door >> bit) & 1) == 1),
    ];
    g.light = ((P >> 20) & 15) | ((P >> 27) & 16) | ((_u8(b, 4) << 1) & 32);
    g.batteryPercent = '${(P >> 24) & 127}%';

    // ---------------- u32@4 ----------------
    if (b.length >= 8) {
      P = _u32(b, 4);
      g.frunkOpen = ((P >> 1) & 1) == 1;
      g.trunkOpen = ((P >> 5) & 1) == 1;
      g.keepScreenOn = ((P & 1) == 0);
      g.aspect = ((P >> 2) & 1) == 1;
      g.sport = ((P >> 3) & 1) == 1;
      final odo = ((P >> 6) & 0x3FFFFFF) / 10.0;
      g.odometer = '${odo.toStringAsFixed(1)} km';
    }

    // ---------------- 胎压 b[8..11] ----------------
    if (b.length >= 12) {
      g.pressures = [_tire(b, 8), _tire(b, 9), _tire(b, 10), _tire(b, 11)];
    }

    // ---------------- u32@12 ----------------
    if (b.length >= 16) {
      P = _u32(b, 12);
      g.accel = '${((P & 0xFF) / 250 * 100).clamp(0, 100).round()}%';
      g.rearKw = (_signed((P >> 8) & 0x7FF, 11) / 2).round();
      g.frontKw = (_signed((P >> 19) & 0x7FF, 11) / 2).round();
      g.totalKw = g.frontKw + g.rearKw;
    }

    // ---------------- 扩展区（b.length >= 33）----------------
    if (b.length >= 33) {
      g.hasFullFrame = true;

      final u24 = (_u8(b, 17) << 16) | (_u8(b, 16) << 8) | _u8(b, 15);
      final alt = _signed((u24 >> 6) & 0x3FFF, 14);
      g.altitude = '$alt m';
      g.battHeat = (_u8(b, 17) >> 4) & 3;
      g.battHeatLabel = heatLabels[g.battHeat];
      g.speedUnitsKmh = ((_u8(b, 17) >> 6) & 1) == 1;
      g.unit = g.speedUnitsKmh ? 'KM/H' : 'MPH';
      g.handsOn = ((_u8(b, 17) >> 7) & 1) == 1;

      // 刹车温度 u32@18（第 4 轮跨 b[22] 低 2 位）
      P = _u32(b, 18);
      g.brakeTemp = [
        (P & 1023) - 40,
        ((P >> 10) & 1023) - 40,
        ((P >> 20) & 1023) - 40,
        (((_u8(b, 22) << 2) | ((P >> 30) & 3)) & 1023) - 40,
      ];

      // 空调 u32@23
      P = _u32(b, 23);
      g.hvacBlowerRpm = 5 * (P & 1023);
      g.evapWatts = 5 * ((P >> 10) & 2047);
      g.cabinTemp = '${(0.1 * ((P >> 21) & 2047) - 40).toStringAsFixed(1)}℃';
      g.ambient = '${(0.5 * _u8(b, 27) - 40).toStringAsFixed(1)}℃';

      // 电池 / 续航 u32@28
      P = _u32(b, 28);
      g.cellVoltage = '${(0.002 * (P & 4095)).toStringAsFixed(2)} V';
      g.remainRange = '${(1.61 * ((P >> 12) & 1023)).toStringAsFixed(0)} km';
      g.batteryTemp = '${(0.5 * ((P >> 22) & 511) - 40).toStringAsFixed(1)}℃';

      // 限速 / 盲区 u16@31
      final u16 = (_u8(b, 32) << 8) | _u8(b, 31);
      g.speedLimit = (gear >= 2 && gear <= 4) ? 5 * ((u16 >> 7) & 31) : 0;
      g.blindSpot = [(u16 >> 12) & 3, (u16 >> 14) & 3];
    }

    return g;
  }
}
