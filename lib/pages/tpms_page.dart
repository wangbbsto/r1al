import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/proto/gauge_state.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';

/// TPMS 胎压页：数据取自 0xB0 车辆状态帧的 byte8-11（四轮 ×0.025 bar）。
/// 直读蓝牙胎压传感器的独立协议尚未还原，这里用车辆状态帧的胎压字段。
class TpmsPage extends StatefulWidget {
  const TpmsPage({super.key});

  @override
  State<TpmsPage> createState() => _TpmsPageState();
}

class _TpmsPageState extends State<TpmsPage> {
  GaugeState _g = GaugeState();
  bool _acquired = false;
  String _msg = '未订阅胎压数据';
  StreamSubscription? _rxSub;
  Timer? _idle;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _subscribe();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _idle?.cancel();
    if (_acquired) ble.ble.releaseGauge();
    super.dispose();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type != Op.gaugeSub || f.data.length < 12) return;
    _idle?.cancel();
    _idle = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _msg = '数据暂停，等待模块上报…');
    });
    if (!mounted) return;
    setState(() {
      _g = GaugeCodec.parse(f.data);
      _msg = '实时更新中';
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
    setState(() => _msg = '订阅中…');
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
        title: Text('TPMS 胎压',
            style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: R1Theme.main)),
        actions: [
          IconButton(
            tooltip: _acquired ? '停止订阅' : '订阅',
            onPressed: _acquired ? _stop : _subscribe,
            icon: Icon(_acquired ? Icons.pause_circle : Icons.play_circle,
                color: R1Theme.pri),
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
                  Row(
                    children: [
                      Expanded(child: _tireCard(0, '左前')),
                      const SizedBox(width: 10),
                      Expanded(child: _tireCard(1, '右前')),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(child: _tireCard(2, '左后')),
                      const SizedBox(width: 10),
                      Expanded(child: _tireCard(3, '右后')),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _grid([
                    ('车机 SOC', _g.batteryPercent),
                    ('剩余续航', _g.remainRange),
                    ('电池温度', _g.batteryTemp),
                    ('电芯电压', _g.cellVoltage),
                    ('里程', _g.odometer),
                    ('胎压单位', 'bar'),
                  ]),
                  const SizedBox(height: 8),
                  Text(
                    '胎压来源：0xB0 车辆状态帧 byte8-11（0x00/0xFF 视为无传感器）。'
                    '直读蓝牙胎压传感器需要模块额外协议支持。',
                    style: TextStyle(
                        color: R1Theme.sub, fontSize: 11, height: 1.6),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tireCard(int i, String name) {
    final p = i < _g.pressures.length ? _g.pressures[i] : '-';
    final t = i < _g.brakeTemp.length ? _g.brakeTemp[i] : -40;
    final ok = p != '-';
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(name, style: TextStyle(fontSize: 12, color: R1Theme.sub)),
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(ok ? p : '- -',
                    style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.w800,
                        color: ok ? R1Theme.main : R1Theme.sub)),
                Text(' bar',
                    style: TextStyle(fontSize: 12, color: R1Theme.sub)),
              ],
            ),
            const SizedBox(height: 4),
            Text(t <= -40 ? '刹车温度 - -' : '刹车温度 $t℃',
                style: TextStyle(fontSize: 11, color: R1Theme.sub)),
          ],
        ),
      ),
    );
  }

  Widget _grid(List<(String, String)> rows) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Column(
          children: [
            for (var i = 0; i < rows.length; i++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    Text(rows[i].$1,
                        style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                    const Spacer(),
                    Text(rows[i].$2,
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: R1Theme.main)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
