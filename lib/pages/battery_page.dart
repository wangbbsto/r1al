import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/proto/battery.dart';
import '../core/proto/battery_cell.dart';
import '../core/proto/opcodes.dart';
import 'replica_kit.dart';

/// 电池信息（官方小程序 `pages/batteryInfo` 一比一结构）
///
/// 结构（照官方页）：
/// 1. 两张并列大卡：`当前状态`（车辆里程）+ `电芯均衡`（均值 / 压差）；
/// 2. 三列常驻窄条：整车电气（电压/电流/功率/温度）、容量四项、实际SOC/车机SOC/健康；
/// 3. 三页签：概览 / 电芯 / DC-DC；
/// 4. 概览 18 格、电芯 12 格 + 最高/最低/最近帧、DC-DC 4 格。
///
/// 协议：官方页订阅 `0xD0 / 0xD1 / 0xD2`（208/209/210）三个命令，
/// 本页进页发 `0xD0 [1]` 起快照、每 500ms 发 `[0xD0,2]` 取总览；
/// 切到「电芯」页发 `0xD1`、切到「DC-DC」页发 `0xD2`；离页发 `0xD0 [0]`。
class BatteryPage extends StatefulWidget {
  const BatteryPage({super.key});

  @override
  State<BatteryPage> createState() => _BatteryPageState();
}

class _BatteryPageState extends State<BatteryPage> {
  BatteryOverview? _ov;
  String _msg = '等待模块返回…';
  StreamSubscription? _rxSub;
  Timer? _watchdog;
  bool _subscribed = false;
  int _tab = 0;

  /// 电芯累积：官方 `parseCellFrame` 的 state 是不定长数组，串数由模块决定
  final CellState _cellState = BatteryCellCodec.createState();
  DcdcFrame? _dcdcData;

  /// 手填出厂容量（Kwh）：模块位域只有 10bit，常报不准，手填后优先用它算健康
  double? _factoryKwh;
  static const String _kFactoryKey = 'battery_factory_kwh';

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    ble.ble.connected.addListener(_onConn);
    _loadFactory();
    _subscribe();
  }

  @override
  void dispose() {
    ble.ble.connected.removeListener(_onConn);
    _rxSub?.cancel();
    _watchdog?.cancel();
    // 离开电池页 **不关快照订阅（0xD0[0]）**：那是模块级开关，关掉之后
    // 首页只发 [2]（取一帧）救不回订阅态，于是「进电池页再回首页，电池卡住」。
    // 这里停止发 [2]/[3]/[4] 就够了，模块自然不再推。
    super.dispose();
  }

  void _onConn() {
    if (!mounted) return;
    if (ble.ble.isConnected) {
      _subscribe();
    } else {
      _watchdog?.cancel();
      _watchdog = null;
      setState(() {
        _subscribed = false;
        _msg = '未连接蓝牙，已暂停订阅';
      });
    }
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (!mounted) return;
    if (f.type == Op.gaugeDisp) {
      final ov = BatteryCodec.parse(f.data, factoryOverride: _factoryKwh);
      if (ov == null) return;
      setState(() {
        _ov = ov;
        _msg = '数据实时更新中';
      });
    } else if (f.type == Op.gaugeCell) {
      final r = BatteryCellCodec.parse(f.data, _cellState);
      if (r == null) return;
      setState(() {
        _msg = '数据实时更新中';
      });
    } else if (f.type == Op.gaugeDcdc) {
      final d = DcdcCodec.parse(f.data);
      if (d == null) return;
      setState(() {
        _dcdcData = d;
        _msg = '数据实时更新中';
      });
    }
  }

  static double? _num(String? v) =>
      double.tryParse((v ?? '').replaceAll(RegExp(r'[^0-9.\-]'), ''));

  static String _fixed(double? v, int dec, String unit) =>
      v == null ? '--- $unit' : '${v.toStringAsFixed(dec)} $unit';

  Future<void> _loadFactory() async {
    try {
      final p = await SharedPreferences.getInstance();
      final v = p.getDouble(_kFactoryKey);
      if (mounted && (v == null || v > 0)) setState(() => _factoryKwh = v);
    } catch (_) {}
  }

  /// 出厂容量手填：留空 / 0 = 恢复用模块上报值
  Future<void> _editFactory() async {
    final cur = _factoryKwh ?? _num(_ov?.factoryKwh);
    final ctrl = TextEditingController(
        text: cur == null ? '' : cur.toStringAsFixed(1));
    final r = await showDialog<double>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('出厂容量'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('factory-kwh-input'),
              controller: ctrl,
              autofocus: true,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                suffixText: 'Kwh',
                hintText: '例如 78.8',
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            Text('填车辆的电池出厂容量，留空恢复模块上报值',
                style: TextStyle(color: Rv.sub, fontSize: 11)),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(0.0),
              child: const Text('清除')),
          FilledButton(
            key: const ValueKey('factory-kwh-save'),
            onPressed: () {
              final v = _num(ctrl.text);
              Navigator.of(ctx).pop(v ?? -1);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (r == null || !mounted) return;
    final v = r <= 0 ? null : r;
    try {
      final p = await SharedPreferences.getInstance();
      if (v == null) {
        await p.remove(_kFactoryKey);
      } else {
        await p.setDouble(_kFactoryKey, v);
      }
    } catch (_) {}
    if (mounted) setState(() => _factoryKwh = v);
  }

  /// 估算当前满容量：剩余电量 ÷ 实际 SOC（等价 BMS 上报的「当前容量」，
  /// 手填出厂容量时用这条口径避免模块位域脏值干扰）
  double? get _estCapacity {
    final remain = _num(_ov?.remainingKwh);
    final soc = _num(_ov?.realSoc);
    if (remain != null && soc != null && soc > 0) {
      final c = remain / (soc / 100);
      if (c > 0 && c < 400) return c;
    }
    return _num(_ov?.capacityKwh);
  }

  /// 电池健康：手填出厂容量时 = 估算满容量 / 出厂容量；否则用模块上报值
  String get _healthTxt {
    final f = _factoryKwh;
    final cap = _estCapacity;
    if (f != null && f > 0 && cap != null) {
      final h = cap / f * 100;
      if (h > 0 && h < 200) return h.toStringAsFixed(2);
      return '--';
    }
    return _ov?.health ?? '---';
  }

  Future<void> _subscribe() async {
    if (!ble.ble.isConnected) {
      setState(() {
        _subscribed = false;
        _msg = '未连接蓝牙';
      });
      return;
    }
    _watchdog?.cancel();
    setState(() {
      _subscribed = true;
      _msg = '订阅中，等待电池数据…';
    });
    Future<void> tx(List<int> p) async {
      if (!ble.ble.isConnected) return;
      try {
        await ble.ble.send(Op.gaugeDisp, p);
      } catch (e) {
        if (mounted) setState(() => _msg = '请求失败：$e');
      }
    }

    var tick = 0;
    Future<void> poll() async {
      // 进电池页就持续订阅：概览 [2] 与电芯 [3] 都常发，不随页签停
      await tx([2]);
      await tx([3]);
      // DC-DC 常驻显示，2s 补一发就够
      if (tick++ % 4 == 0) await tx([4]);
    }

    await tx(const [0x01]);
    await poll();
    _watchdog = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      await poll();
    });
  }

  void _selectTab(int index) {
    if (index == _tab) return;
    setState(() {
      _tab = index;
      if (index == 1) {
        // 电芯页重新累积，官方切页签时同样 reset cellState
        _cellState.reset();
      }
    });
    if (!ble.ble.isConnected) return;
    // 官方：三个页签都发 0xD0，只是子命令 = 页签序号 + 2
    unawaited(
        ble.ble.send(Op.gaugeDisp, [index + 2]).catchError((_) {}));
  }

  // ---- 概览取值 ----

  String get _odo => _ov?.odometer ?? '--- KM';

  double? get _cellMean {
    final hi = _num(_ov?.cellMax);
    final lo = _num(_ov?.cellMin);
    if (hi == null || lo == null) return null;
    return (hi + lo) / 2;
  }

  String get _diffTxt => _ov?.cellDiffMv ?? '--- mV';

  String get _socReal => _ov?.realSoc ?? '--';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Rv.bg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 18),
          children: [
            RvHeader(
              title: '电池信息',
              onBack: () {
                if (Navigator.of(context).canPop()) Navigator.of(context).pop();
              },
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _bigCard(
                    title: '当前状态',
                    badge: ble.ble.isConnected ? '验证连接' : '未连接',
                    badgeColor: ble.ble.isConnected ? Rv.green : Rv.sub,
                    value: _odo,
                    valueColor: Rv.pri,
                    sub: '车辆里程',
                    primary: true,
                  ),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: _bigCard(
                    title: '电芯均衡',
                    badge: 'BMS',
                    badgeColor: Rv.green,
                    value: _fixed(_cellMean, 3, 'V'),
                    sub: '压差 $_diffTxt',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            _summaryStrip(),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: Rv.soft,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Rv.line2),
              ),
              child: Row(
                children: [
                  _tabBtn('概览', Icons.battery_full_rounded, 0),
                  _tabBtn('电芯', Icons.grid_view_rounded, 1),
                ],
              ),
            ),
            const SizedBox(height: 9),
            if (_tab == 0) _overview() else _cells(),
            const SizedBox(height: 10),
            _statusLine(),
          ],
        ),
      ),
    );
  }

  // ---------- 概览 ----------

  Widget _overview() {
    final ov = _ov;
    if (ov == null) return _empty('暂无电池数据', '正在自动重试…');
    // 窄条承担电压/电流/功率/温度、容量四项、SOC/健康；这里 8 格 = 4 行 × 2 列
    String kwh(String v) {
      final x = _num(v);
      return x == null ? '--- Kwh' : '${x.toStringAsFixed(2)} Kwh';
    }

    final d = _dcdcData;
    String dv(double? x, int dec, String unit) =>
        x == null ? '--- $unit' : '${x.toStringAsFixed(dec)} $unit';

    final items = <_Tile>[
      _Tile('总充电量', kwh(ov.chargeKwh)),
      _Tile('总放电量', kwh(ov.dischargeKwh)),
      _Tile('单体最高', ov.cellMax, tint: Rv.green),
      _Tile('单体最低', ov.cellMin, tint: Rv.warn),
      _Tile('剩余里程', ov.rangeKm),
      _Tile('DCDC输出电压', dv(d?.outputV, 1, 'V')),
      _Tile('DCDC输出电流', dv(d?.outputA, 1, 'A')),
      _Tile('DCDC输出功率', dv(d?.outputW.roundToDouble(), 0, 'W')),
    ];
    return GridView.count(
      crossAxisCount: 2,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 7,
      crossAxisSpacing: 7,
      childAspectRatio: 2.7,
      children: [for (final t in items) _tile(t)],
    );
  }

  /// 三列常驻窄条：三个页签切换时都可见，分组承载整车电气 / 容量 / SOC 健康。
  // ---------- 电芯 ----------

  Widget _cells() {
    final st = _cellState;
    final list = st.filled; // 只取读到值的串，空洞不占位
    final vals = [for (final e in list) e.$2];
    final maxV = vals.isEmpty ? null : vals.reduce((a, b) => a > b ? a : b);
    final minV = vals.isEmpty ? null : vals.reduce((a, b) => a < b ? a : b);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        RvCard(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              _summary('最高', _fixed(maxV, 3, 'V')),
              _summary('最低', _fixed(minV, 3, 'V'), last: true),
            ],
          ),
        ),
        const SizedBox(height: 7),
        if (list.isEmpty)
          _empty('暂无电芯电压', '模块未上报 0xD1，读到即逐串显示')
        else
          GridView.count(
            crossAxisCount: 4,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 7,
            crossAxisSpacing: 7,
            childAspectRatio: 0.98,
            children: [
              // 按串号顺序排下去，没读到的串跳过
              for (final e in list) _cellTile(e.$1, e.$2, maxV, minV),
            ],
          ),
        const SizedBox(height: 8),
        Text(
            list.isEmpty
                ? '等待电芯电压…'
                : '已收 ${list.length} 串（最大串号 Cell ${list.last.$1 + 1}），最高与最低串自动着色',
            style: TextStyle(color: Rv.sub, fontSize: 10.5)),
      ],
    );
  }

  Widget _cellTile(int index, double? v, double? maxV, double? minV) {
    final isMax = v != null && maxV != null && v == maxV;
    final isMin = v != null && minV != null && v == minV;
    final tint = isMax ? Rv.green : (isMin ? Rv.warn : null);
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: tint == null ? Rv.card : tint.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: tint == null ? Rv.line2 : tint.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text('Cell ${index + 1}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: tint ?? Rv.sub,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700)),
          Text(v == null ? '--- V' : '${v.toStringAsFixed(3)} V',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: tint ?? Rv.main,
                  fontSize: 12,
                  fontWeight: FontWeight.w800)),
        ],
      ),
    );
  }

  Widget _summaryStrip() {
    final ov = _ov;
    String num(String? s, int dec) {
      final v = _num(s);
      return v == null ? '---' : v.toStringAsFixed(dec);
    }

    final cols = <List<List<String>>>[
      [
        ['总电压', num(ov?.voltage, 1), 'V'],
        ['总电流', num(ov?.current, 1), 'A'],
        ['总功率', num(ov?.powerKw, 2), 'KW'],
        ['电池温度', num(ov?.temp, 1), '℃'],
      ],
      [
        [
          '出厂容量',
          _factoryKwh?.toStringAsFixed(1) ?? num(ov?.factoryKwh, 1),
          'Kwh',
          'edit', // 点一下手填
        ],
        ['当前容量', num(ov?.capacityKwh, 1), 'Kwh'],
        ['剩余电量', num(ov?.remainingKwh, 1), 'Kwh'],
        ['保留电量', num(ov?.keepKwh, 1), 'Kwh'],
      ],
      [
        ['实际SOC', num(_socReal, 2), '%'],
        ['车机SOC', num(ov?.soc, 2), '%'],
        ['电池健康', _healthTxt, '%'],
        // 不在加热状态整行不显示；加热中高亮
        if (ov?.heating == true) ['电池加热', '进行中', '', 'warn'],
      ],
    ];
    return RvCard(
      padding: const EdgeInsets.symmetric(vertical: 11),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var c = 0; c < cols.length; c++)
              Expanded(
                  child: _summaryCol(cols[c], last: c == cols.length - 1)),
          ],
        ),
      ),
    );
  }

  Widget _summaryCol(List<List<String>> rows, {bool last = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
          border: last
              ? null
              : Border(
                  right: BorderSide(color: Rv.line.withValues(alpha: .5)))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const SizedBox(height: 7),
            Builder(builder: (_) {
              final warn = rows[i].length > 3 && rows[i][3] == 'warn';
              final editable = rows[i].length > 3 && rows[i][3] == 'edit';
              final row = Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(rows[i][0],
                      style: TextStyle(
                          color: warn ? Rv.warn : Rv.sub,
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600)),
                  const Spacer(),
                  Text(rows[i][1],
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: warn ? Rv.warn : Rv.main,
                          fontSize: 12,
                          fontWeight: FontWeight.w800)),
                  if (editable) ...[
                    const SizedBox(width: 1.5),
                    Icon(Icons.edit_rounded, size: 9.5, color: Rv.pri),
                  ],
                  if (rows[i][2].isNotEmpty) ...[
                    const SizedBox(width: 1.5),
                    Text(rows[i][2],
                        style: TextStyle(
                            color: Rv.sub,
                            fontSize: 9,
                            fontWeight: FontWeight.w700)),
                  ],
                ],
              );
              if (!editable) return row;
              return InkWell(
                key: const ValueKey('factory-kwh-row'),
                onTap: _editFactory,
                borderRadius: BorderRadius.circular(4),
                child: row,
              );
            }),
          ],
        ],
      ),
    );
  }

  // ---------- 组件 ----------

  Widget _bigCard({
    required String title,
    required String badge,
    required Color badgeColor,
    required String value,
    required String sub,
    Color? valueColor,
    bool primary = false,
  }) {
    return Container(
      constraints: const BoxConstraints(minHeight: 96),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Rv.card,
        borderRadius: BorderRadius.circular(Rv.radius),
        border: Border.all(
            color: primary ? Rv.pri.withValues(alpha: 0.45) : Rv.line2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(title,
                    style: TextStyle(
                        color: Rv.sub,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700)),
              ),
              RvTag(badge, color: badgeColor),
            ],
          ),
          const SizedBox(height: 10),
          Text(value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: valueColor ?? Rv.main,
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  height: 1.1)),
          const SizedBox(height: 6),
          Text(sub,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: Rv.sub,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  height: 1.3)),
        ],
      ),
    );
  }

  Widget _summary(String label, String value, {bool last = false}) {
    return Expanded(
      child: Container(
        constraints: const BoxConstraints(minHeight: 46),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 10),
        decoration: BoxDecoration(
            border: last
                ? null
                : Border(right: BorderSide(color: Rv.line.withValues(alpha: .5)))),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label,
                style: TextStyle(
                    color: Rv.sub,
                    fontSize: 10,
                    fontWeight: FontWeight.w700)),
            const SizedBox(height: 5),
            Text(value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    color: Rv.main,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w800)),
          ],
        ),
      ),
    );
  }

  Widget _tabBtn(String label, IconData icon, int index) {
    final selected = _tab == index;
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: selected ? Rv.priSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
          child: InkWell(
            key: ValueKey('battery-tab-$index'),
            splashFactory: NoSplash.splashFactory,
            highlightColor: Colors.transparent,
            borderRadius: BorderRadius.circular(9),
            onTap: () => _selectTab(index),
            child: SizedBox(
              height: 36,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 15, color: selected ? Rv.pri : Rv.sub),
                  const SizedBox(width: 4),
                  Text(label,
                      style: TextStyle(
                          color: selected ? Rv.pri : Rv.sub,
                          fontSize: 12.5,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _tile(_Tile t) {
    final tint = t.tint;
    return Container(
      padding: EdgeInsets.all(t.dense ? 8 : 10),
      decoration: BoxDecoration(
        color: tint == null ? Rv.card : tint.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: tint == null ? Rv.line2 : tint.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(t.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: tint == null ? Rv.sub : tint,
                  fontSize: t.dense ? 9.5 : 10.5,
                  fontWeight: FontWeight.w600)),
          Text(t.value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: tint ?? Rv.main,
                  fontSize: t.dense ? 12 : 16,
                  fontWeight: FontWeight.w800)),
        ],
      ),
    );
  }

  Widget _empty(String title, String hint) {
    return RvCard(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: SizedBox(
        height: 100,
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.battery_unknown, size: 26, color: Rv.sub),
              const SizedBox(height: 8),
              Text(title,
                  style: TextStyle(
                      color: Rv.main,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(hint, style: TextStyle(color: Rv.sub, fontSize: 10.5)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _statusLine() {
    final live = _ov != null && _subscribed;
    final color = live ? Rv.green : (ble.ble.isConnected ? Rv.warn : Rv.sub);
    return Row(
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            _msg,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: Rv.sub, fontSize: 10.5),
          ),
        ),
        Text(_subscribed ? '自动订阅 · 每 500ms' : '已暂停',
            style: TextStyle(color: Rv.sub, fontSize: 10)),
      ],
    );
  }
}

class _Tile {
  const _Tile(this.label, this.value, {this.tint});

  final String label;
  final String value;
  final Color? tint;
  final bool dense = false;
}