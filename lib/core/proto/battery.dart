/// 电池总览帧解析（0xD0，官方 batteryHub.parseOverview）
library;
///
/// 请求：0xD0 [0x02] → 模块回总览帧
/// 帧格式（小端）：
///  0..1  u16: 电压 0.01V        2..3  u16: 电流 -0.1A
///  4..7  u32: 总放电量 0.001KWH  8..11 u32: 总充电量 0.001KWH
///  12..13 u16: 剩余电量 0.02KWH(低16) / 当前容量 0.02KWH(高16)
///  16..17 u16: 保留电量 0.01KWH
///  18..20 u24: 单体最高 0.002V(低12) / 单体最低 0.002V(高12)
///  20..21 u16: 温度 = 0.5*((v>>22)&511)-40 ℃；预热 = 2==((v>>20)&3)
///  21..22 u16: 剩余里程 1.61*((v>>10)&1023) KM
///  24..25 u16: 车机SOC = (v>>7)&127 %
///  25..28 u24: 里程 = (v>>6)/10 KM
import 'dart:typed_data';

class BatteryOverview {
  final String voltage; // V
  final String current; // A
  final String powerKw; // KW
  final String chargeKwh; // 总充电量
  final String dischargeKwh; // 总放电量
  final String cellMax; // 单体最高 V
  final String cellMin; // 单体最低 V
  final String cellDiffMv; // 压差 mV
  final String remainingKwh; // 剩余电量
  final String capacityKwh; // 当前容量
  final String soc; // 车机 SOC %
  final String temp; // 电池温度 ℃
  final bool heating; // 预热中
  final String rangeKm; // 剩余里程
  final String odometer; // 总里程

  const BatteryOverview({
    required this.voltage,
    required this.current,
    required this.powerKw,
    required this.chargeKwh,
    required this.dischargeKwh,
    required this.cellMax,
    required this.cellMin,
    required this.cellDiffMv,
    required this.remainingKwh,
    required this.capacityKwh,
    required this.soc,
    required this.temp,
    required this.heating,
    required this.rangeKm,
    required this.odometer,
  });
}

class BatteryCodec {
  static int _u16(Uint8List b, int o) =>
      b[o] | (b[o + 1] << 8);

  static int _u32(Uint8List b, int o) =>
      b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

  static int _u24(Uint8List b, int o) =>
      b[o] | (b[o + 1] << 8) | (b[o + 2] << 16);

  static String _f(num v, int dec, String unit) =>
      '${v.toStringAsFixed(dec)} $unit';

  /// 解析总览帧；长度不足/字段越界一律返回 null（不抛 RangeError）
  static BatteryOverview? parse(Uint8List o) {
    try {
      return _parse(o);
    } catch (_) {
      return null;
    }
  }

  static BatteryOverview? _parse(Uint8List o) {
    if (o.length < 4) return null;
    final f0 = _u32(o, 0);
    // 按帧长分段取字段：短帧（4/12/21/25B）也能出前段数据
    final f12 = o.length >= 16 ? _u32(o, 12) : 0;
    final f21 = o.length >= 25 ? _u32(o, 21) : 0;
    final f2425 = o.length >= 26 ? (_u16(o, 24) >> 7) & 127 : 0;
    final f25 = o.length >= 28 ? _u24(o, 25) : 0;

    final v = 0.01 * (f0 & 0xFFFF);
    var p = -0.1 * ((f0 >> 16) & 0xFFFF);
    if (p < -3276.7) p += 6553.6;
    final pw = v * p / 1000;

    var cellMax = '--';
    var cellMin = '--';
    var diff = '--';
    if (o.length >= 21) {
      final f18 = _u24(o, 18);
      final h = 0.002 * (f18 & 0xFFF);
      final lo = 0.002 * ((f18 >> 12) & 0xFFF);
      cellMax = _f(h, 3, 'V');
      cellMin = _f(lo, 3, 'V');
      diff = _f(1000 * (h - lo), 0, 'mV');
    }

    var remaining = '--';
    var capacity = '--';
    if (o.length >= 16) {
      final F = 0.02 * (f12 & 0xFFFF);
      final x = 0.02 * ((f12 >> 16) & 0xFFFF);
      if (F > 0) remaining = _f(F, 2, 'KWH');
      if (x > 0) capacity = _f(x, 2, 'KWH');
    }

    // SOC：官方优先「(剩余-保留)/(容量-保留)*100」clamp，取不到才用位域值
    var soc = o.length >= 26 ? _f(f2425, 2, '%') : '--';
    if (o.length >= 16) {
      final rem = 0.02 * (f12 & 0xFFFF);
      final cap = 0.02 * ((f12 >> 16) & 0xFFFF);
      if (cap > 0) {
        final pct = (rem / cap * 100).clamp(0, 100).toDouble();
        soc = _f(pct, 2, '%');
      }
    }
    final temp =
        o.length >= 25 ? _f(0.5 * ((f21 >> 22) & 511) - 40, 1, '℃') : '--';
    final heating = o.length >= 25 && 2 == ((f21 >> 20) & 3);
    final range = o.length >= 25 ? _f(1.61 * ((f21 >> 10) & 1023), 2, 'KM') : '--';
    final odo = o.length >= 28 ? _f(((f25 >> 6) & 0x3FFFFFF) / 10, 1, 'KM') : '--';

    return BatteryOverview(
      voltage: _f(v, 2, 'V'),
      current: _f(p, 1, 'A'),
      powerKw: _f(pw, 2, 'KW'),
      chargeKwh: o.length >= 12 ? _f(0.001 * _u32(o, 8), 2, 'KWH') : '--',
      dischargeKwh: o.length >= 8 ? _f(0.001 * _u32(o, 4), 2, 'KWH') : '--',
      cellMax: cellMax,
      cellMin: cellMin,
      cellDiffMv: diff,
      remainingKwh: remaining,
      capacityKwh: capacity,
      soc: soc,
      temp: temp,
      heating: heating,
      rangeKm: range,
      odometer: odo,
    );
  }
}
