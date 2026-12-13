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
///  25..28 u24 / 25..28 u32: 里程 = (v>>6)/10 KM（29B 帧为 32bit）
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
  final String keepKwh; // 保留电量（官方 batteryInfo 第 12 项）
  final String capacityKwh; // 当前容量
  final String soc; // 车机 SOC %（扣保留电量反算）
  final String realSoc; // 实际 SOC %（剩余/当前容量）
  final String health; // 电池健康 %（当前容量/出厂容量）
  final String factoryKwh; // 出厂容量 KWH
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
    required this.keepKwh,
    required this.capacityKwh,
    required this.soc,
    required this.realSoc,
    required this.health,
    required this.factoryKwh,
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
  static BatteryOverview? parse(Uint8List o, {double? factoryOverride}) {
    if (o.length < 4) return null;
    try {
      return _parse(o, factoryOverride: factoryOverride);
    } catch (_) {
      return null; // 畸形/超短帧：丢弃，等下一帧（官方同样静默）
    }
  }

  static BatteryOverview? _parse(Uint8List o, {double? factoryOverride}) {
    final f0 = _u32(o, 0);
    final f12 = o.length >= 16 ? _u32(o, 12) : 0;
    final f21 = o.length >= 25 ? _u32(o, 21) : 0;
    final f25 = o.length >= 29
        ? _u32(o, 25)
        : (o.length >= 28 ? _u24(o, 25) : 0);

    final volt = 0.01 * (f0 & 0xFFFF);
    var amp = -0.1 * ((f0 >> 16) & 0xFFFF);
    if (amp < -3276.7) amp += 6553.6;

    // 单体最高 / 最低：u24@18，各 12bit、0.002V（官方 len>=21）
    var cellMax = '--';
    var cellMin = '--';
    var diff = '--';
    if (o.length >= 21) {
      final f18 = _u24(o, 18);
      final hi = 0.002 * (f18 & 0xFFF);
      final lo = 0.002 * ((f18 >> 12) & 0xFFF);
      cellMax = _f(hi, 3, 'V');
      cellMin = _f(lo, 3, 'V');
      diff = _f(1000 * (hi - lo), 0, 'mV');
    }

    // 容量 / 电量 / SOC / 健康：官方 len>=25 段
    var remainingKwh = '--';
    var capacityKwh = '--';
    var keepKwh = '--';
    var soc = '--';
    var realSoc = '--';
    var health = '--';
    var factoryKwh = '--';
    var rangeKm = '--';
    var temp = '--';
    var heating = false;

    if (o.length >= 25) {
      // 剩余电量 / 当前容量：0.02KWH 定点；剩余大于容量视为脏数据 → 归零
      var remain = 0.02 * (f12 & 0xFFFF);
      var cap = 0.02 * ((f12 >> 16) & 0xFFFF);
      if (remain > cap) remain = 0;

      final keep = 0.01 * _u16(o, 16);
      // 剩余里程 bit10-19（1.61KM），出厂容量 bit0-9（0.1KWH），
      // 预热 bit20-21，温度 bit22-30（0.5℃ 偏移 -40）
      final range = 1.61 * ((f21 >> 10) & 1023);
      // 出厂容量：用户手填值优先（模块位域只有 10bit / 0.1KWH 步长，常报不准）
      double factoryRaw;
      bool hasFactory;
      if (factoryOverride != null && factoryOverride > 0) {
        factoryRaw = factoryOverride;
        hasFactory = true;
      } else {
        factoryRaw = 0.1 * (f21 & 0x3FF);
        hasFactory = factoryRaw > 0 && (factoryRaw - 0.1).abs() > 1e-9;
      }
      if (hasFactory && cap > factoryRaw) cap = factoryRaw;

      final socRaw = (remain - keep) / (cap - keep) * 100;
      soc = _f(socRaw.isFinite ? socRaw.clamp(0, 100) : 0, 2, '%');

      factoryKwh = hasFactory ? _f(factoryRaw, 2, 'KWH') : '--';
      capacityKwh = _f(cap, 2, 'KWH');
      if (remain > 0) remainingKwh = _f(remain, 2, 'KWH');
      keepKwh = _f(keep, 2, 'KWH');
      rangeKm = _f(range, 2, 'KM');

      // 剩余电量为 0（短帧/未上报）时退回位域 SOC
      if (remain == 0) {
        final bits = ((o[25] << 8) | o[24]) >> 7 & 127;
        soc = _f(bits, 2, '%');
      }
      if (remain > 0 && cap > 0) {
        realSoc = _f((remain / cap * 100).clamp(0, 100), 2, '%');
      }
      health = hasFactory ? _f(cap / factoryRaw * 100, 2, '%') : '--';
      temp = _f(0.5 * ((f21 >> 22) & 511) - 40, 1, '℃');
      heating = 2 == ((f21 >> 20) & 3);
    }

    return BatteryOverview(
      voltage: _f(volt, 2, 'V'),
      current: _f(amp, 1, 'A'),
      powerKw: _f(volt * amp / 1000, 2, 'KW'),
      chargeKwh: o.length >= 12 ? _f(0.001 * _u32(o, 8), 2, 'KWH') : '--',
      dischargeKwh: o.length >= 8 ? _f(0.001 * _u32(o, 4), 2, 'KWH') : '--',
      cellMax: cellMax,
      cellMin: cellMin,
      cellDiffMv: diff,
      remainingKwh: remainingKwh,
      keepKwh: keepKwh,
      capacityKwh: capacityKwh,
      soc: soc,
      realSoc: realSoc,
      health: health,
      factoryKwh: factoryKwh,
      temp: temp,
      heating: heating,
      rangeKm: rangeKm,
      odometer: o.length >= 28 ? _f((f25 >> 6) / 10, 1, 'KM') : '--',
    );
  }
}
