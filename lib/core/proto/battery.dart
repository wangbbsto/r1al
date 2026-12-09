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
  static int _u16(Uint8List b, int o) => b[o] | (b[o + 1] << 8);

  static int _u32(Uint8List b, int o) =>
      b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

  static int _u24(Uint8List b, int o) =>
      b[o] | (b[o + 1] << 8) | (b[o + 2] << 16);

  static String _f(num v, int dec, String unit) =>
      '${v.toStringAsFixed(dec)} $unit';

  /// 解析总览帧；长度 <4 返回 null
  ///
  /// ⚠️ 官方 `parseOverview` 的每个字段都按长度分段探测（4/12/21/25/29B），
  /// 不同固件回的总览帧长度差异很大（8B / 12B / 30B 都有）。旧实现上来就
  /// 读 o[12]、o[21]、o[25]，短帧直接抛 RangeError，隐患是整个页面
  /// 永远收不到数据（异常发生在 stream 回调里，UI 只显示"等待电池数据"）。
  static BatteryOverview? parse(Uint8List o) {
    if (o.length < 4) return null;
    try {
      return _parse(o);
    } catch (_) {
      return null; // 畸形/超短帧：丢弃，等下一帧（官方同样静默）
    }
  }

  static BatteryOverview? _parse(Uint8List o) {
    final f0 = _u32(o, 0);
    final f12 = o.length >= 16 ? _u32(o, 12) : 0;
    final f21 = o.length >= 25 ? _u32(o, 21) : 0;
    final f2425 = o.length >= 26 ? ((_u16(o, 24) >> 7) & 127) : 0;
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

    var socTxt = o.length >= 26 ? _f(f2425, 2, '%') : '--';
    // 官方算法：剩余电量/当前容量（扣掉保留电量）反算 SOC，比位域更准
    final remainNum = 0.02 * (f12 & 0xFFFF);
    final capNum = 0.02 * ((f12 >> 16) & 0xFFFF);
    final keepNum = o.length >= 18 ? 0.01 * _u16(o, 16) : 0.0;
    if (remainNum > 0 && capNum > keepNum) {
      final v = (remainNum - keepNum) / (capNum - keepNum) * 100;
      socTxt = _f(v.clamp(0, 100), 2, '%');
    }
    final temp =
        o.length >= 25 ? _f(0.5 * ((f21 >> 22) & 511) - 40, 1, '℃') : '--';
    final heating = o.length >= 25 && 2 == ((f21 >> 20) & 3);
    final range =
        o.length >= 25 ? _f(1.61 * ((f21 >> 10) & 1023), 2, 'KM') : '--';
    final odo =
        o.length >= 28 ? _f(((f25 >> 6) & 0x3FFFFFF) / 10, 1, 'KM') : '--';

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
      soc: socTxt,
      temp: temp,
      heating: heating,
      rangeKm: range,
      odometer: odo,
    );
  }
}
