import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/proto/gauge_state.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';

/// 仪表盘（官方 `pages/gauge`）：0xB0 车辆状态帧实时渲染。
///
/// 订阅走 [BleService.acquireGauge]（引用计数 + 1.5s 保活 + 退出注销），
/// 与官方 `gaugeHub` 语义一致；数据解析见 `gauge_state.dart`（逐字段对齐官方）。
class VehicleStatePage extends StatefulWidget {
  const VehicleStatePage({super.key});

  @override
  State<VehicleStatePage> createState() => _VehicleStatePageState();
}

class _VehicleStatePageState extends State<VehicleStatePage> {
  GaugeState _g = GaugeState();
  bool _acquired = false;
  String _msg = '未订阅车辆状态';
  DateTime? _lastAt;
  StreamSubscription? _rxSub;
  Timer? _idleTimer;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _subscribe();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _idleTimer?.cancel();
    if (_acquired) ble.ble.releaseGauge();
    super.dispose();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type != Op.gaugeSub) return;
    if (f.data.length < 4) return; // 官方 len>=4 就开始出速度/档位/SOC
    _idleTimer?.cancel();
    _idleTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted) return;
      setState(() => _msg = '数据暂停，等待模块上报…');
    });
    if (!mounted) return;
    setState(() {
      _g = GaugeCodec.parse(f.data);
      _lastAt = DateTime.now();
      _msg = _g.hasFullFrame ? '实时更新中（完整帧）' : '实时更新中（简帧 ≥4B）';
    });
  }

  Future<void> _subscribe() async {
    if (!ble.ble.isConnected) {
      setState(() => _msg = '未连接蓝牙');
      return;
    }
    if (!_acquired) {
      _acquired = true;
      await ble.ble.acquireGauge();
    }
    if (!mounted) return;
    setState(() => _msg = '订阅中，等待车辆数据…');
  }

  Future<void> _stop() async {
    if (_acquired) {
      _acquired = false;
      await ble.ble.releaseGauge();
    }
    if (!mounted) return;
    setState(() => _msg = '已停止订阅');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text('仪表盘',
            style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: R1Theme.main)),
        actions: [
          if (_lastAt != null)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Center(
                child: Text(
                  '${_lastAt!.hour.toString().padLeft(2, '0')}:${_lastAt!.minute.toString().padLeft(2, '0')}:${_lastAt!.second.toString().padLeft(2, '0')}',
                  style: TextStyle(color: R1Theme.sub, fontSize: 12),
                ),
              ),
            ),
          IconButton(
            tooltip: _acquired ? '停止订阅' : '订阅',
            onPressed: _acquired ? _stop : _subscribe,
            icon: Icon(_acquired ? Icons.pause_circle : Icons.play_circle,
                color: R1Theme.green),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_msg.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(_msg,
                          style: TextStyle(color: R1Theme.sub, fontSize: 12)),
                    ),
                  ],
                ),
              ),
            Divider(height: 12, color: R1Theme.line2),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.all(12),
                children: [
                  _gaugeCard(),
                  const SizedBox(height: 10),
                  _tireCard(),
                  const SizedBox(height: 10),
                  _doorsCard(),
                  const SizedBox(height: 10),
                  _gridCard([
                    ('档位', _g.gearLabel),
                    ('转向', _g.turnLabel),
                    ('自动驾驶', _g.autoPilotLabel),
                    ('超速', _g.speedLimit > 0 ? '${_g.speedLimit} km/h' : '- -'),
                  ]),
                  const SizedBox(height: 10),
                  _gridCard([
                    ('加速踏板', _g.accel),
                    ('前电机', '${_g.frontKw} kW'),
                    ('后电机', '${_g.rearKw} kW'),
                    ('合计功率', '${_g.totalKw} kW'),
                  ]),
                  const SizedBox(height: 10),
                  _gridCard([
                    ('里程', _g.odometer),
                    ('海拔', _g.altitude),
                    ('灯光', _g.lightHex),
                    ('手扶提醒', _g.handsOn ? '提示' : '正常'),
                  ]),
                  const SizedBox(height: 10),
                  _gridCard([
                    ('电池加热', _g.battHeatLabel),
                    ('电芯电压', _g.cellVoltage),
                    ('电池温度', _g.batteryTemp),
                    ('剩余续航', _g.remainRange),
                  ]),
                  const SizedBox(height: 10),
                  _gridCard([
                    ('鼓风机', '${_g.hvacBlowerRpm} RPM'),
                    ('蒸发器', '${_g.evapWatts} W'),
                    ('座舱温度', _g.cabinTemp),
                    ('环境温度', _g.ambient),
                  ]),
                  const SizedBox(height: 10),
                  _gridCard([
                    ('盲区', _g.blindSpotText),
                    ('屏幕常亮', _g.keepScreenOn ? '开' : '关'),
                    ('前备箱', _g.frunk),
                    ('后备箱', _g.trunk),
                  ]),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 官方 gauge 主体：SOC 环 + 速度 + 续航
  Widget _gaugeCard() {
    final pct = int.tryParse(_g.batteryPercent.replaceAll('%', ''));
    final v = (pct == null || pct < 0) ? 0.0 : (pct.clamp(0, 100) / 100.0);
    final socText = pct == null ? '--' : '$pct';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            SizedBox(
              width: 104,
              height: 104,
              child: CustomPaint(
                painter: SocRingPainter(value: v),
                child: Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(socText,
                          style: TextStyle(
                              fontSize: 24,
                              fontWeight: FontWeight.w800,
                              color: R1Theme.main)),
                      Text('SOC %',
                          style: TextStyle(fontSize: 10, color: R1Theme.sub)),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Flexible(
                        child: Text(_g.speed,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 40,
                                fontWeight: FontWeight.w800,
                                color: R1Theme.main)),
                      ),
                      Text(' ${_g.unit}',
                          style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text('续航 ${_g.remainRange}',
                      style: TextStyle(fontSize: 13, color: R1Theme.sub)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      _pill('挡位 ${_g.gearLabel}'),
                      _pill(_g.sport ? '运动' : '标准'),
                      if (_g.battHeat > 0) _pill(_g.battHeatLabel),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _pill(String text) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: R1Theme.pri.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(text,
            style: TextStyle(
                color: R1Theme.pri, fontSize: 12, fontWeight: FontWeight.w700)),
      );

  /// 四轮胎压 + 刹车温度（官方 gauge tires 区）
  Widget _tireCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.tire_repair, size: 16, color: R1Theme.pri),
                const SizedBox(width: 6),
                Text('胎压 / 刹车温度',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: R1Theme.main)),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(child: _tire(GaugeCodec.tireNames[0], 0)),
                const SizedBox(width: 8),
                Expanded(child: _tire(GaugeCodec.tireNames[1], 1)),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(child: _tire(GaugeCodec.tireNames[2], 2)),
                const SizedBox(width: 8),
                Expanded(child: _tire(GaugeCodec.tireNames[3], 3)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _tire(String name, int i) {
    final p = i < _g.pressures.length ? _g.pressures[i] : '-';
    final t = i < _g.brakeTemp.length ? _g.brakeTemp[i] : -40;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: R1Theme.cardSoft,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: R1Theme.line2),
      ),
      child: Row(
        children: [
          Text(name, style: TextStyle(fontSize: 12, color: R1Theme.sub)),
          const Spacer(),
          Text(p == '-' ? '- -' : '$p bar',
              style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: R1Theme.main)),
          const SizedBox(width: 6),
          Text(t <= -40 ? '' : '$t℃',
              style: TextStyle(fontSize: 11, color: R1Theme.sub)),
        ],
      ),
    );
  }

  Widget _gridCard(List<(String, String)> rows) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Column(
          children: [
            for (var i = 0; i < rows.length; i += 2)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    Expanded(child: _kv(rows[i])),
                    if (i + 1 < rows.length) Expanded(child: _kv(rows[i + 1])),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _kv((String, String) row) {
    return Row(
      children: [
        Text(row.$1, style: TextStyle(fontSize: 12, color: R1Theme.sub)),
        const SizedBox(width: 6),
        Expanded(
          child: Text(row.$2,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: R1Theme.main)),
        ),
      ],
    );
  }

  Widget _doorsCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.sensor_door_outlined, size: 16, color: R1Theme.pri),
                const SizedBox(width: 6),
                Text('车门 / 前后备箱',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: R1Theme.main)),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final d in _g.doors) _doorChip(d.name, d.open),
                _doorChip('前备箱', _g.frunkOpen),
                _doorChip('后备箱', _g.trunkOpen),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _doorChip(String name, bool open) {
    final color = open ? R1Theme.danger : R1Theme.sub;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(open ? Icons.lock_open : Icons.lock, size: 13, color: color),
          const SizedBox(width: 5),
          Text('$name ${open ? '开' : '关'}',
              style: TextStyle(
                  fontSize: 12, color: color, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

/// SOC 环形进度（官方 gauge soc-ring 样式；首页电量模块共用）
class SocRingPainter extends CustomPainter {
  final double value; // 0.0 ~ 1.0
  const SocRingPainter({required this.value});

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 10.0;
    final rect = Rect.fromLTWH(
        stroke / 2, stroke / 2, size.width - stroke, size.height - stroke);
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = R1Theme.line2;
    canvas.drawArc(rect, -3.14159 / 2, 3.14159 * 2, false, track);
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = stroke
      ..color = value >= 0.8
          ? R1Theme.green
          : (value >= 0.4 ? R1Theme.pri : R1Theme.warn);
    canvas.drawArc(rect, -3.14159 / 2, 3.14159 * 2 * value, false, arc);
  }

  @override
  bool shouldRepaint(SocRingPainter old) => old.value != value;
}
