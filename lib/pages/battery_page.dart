import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/proto/battery.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';

/// 电池状态（0xD0）：进页自动订阅总览（[1]），帧到达即刷新，6s 无帧自动重订阅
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

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _subscribe();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _watchdog?.cancel();
    // 离开页面等同官方 release：0xD0 [0] 停止快照（不 await，页面已在销毁）
    if (_subscribed && ble.ble.isConnected) {
      unawaited(ble.ble.send(Op.gaugeDisp, const [0x00]).catchError((_) {}));
    }
    super.dispose();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.gaugeDisp) {
      final ov = BatteryCodec.parse(f.data);
      if (ov != null && mounted) {
        setState(() {
          _ov = ov;
          _msg = '数据实时更新中';
        });
      }
    }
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
    // 对齐官方 batteryHub（C5888240…js）三段式：
    //   ① 进入时先发 0xD0 [1] 启动快照（官方 acquire(...,{enter:true}) 的首包）；
    //   ② 之后每 500ms 发 0xD0 [2] 取总览（官方 DEFAULT_INTERVAL_MS = 500）；
    //   ③ 退出时发 0xD0 [0] 停止，否则模块侧快照一直挂着。
    // 旧实现只发 [2]、3s 一次且从不发 [1]/[0]，模块对孤立 [2] 常常不回应，
    // 表现就是"电池状态一直读不到"。
    Future<void> tx(List<int> p) async {
      if (!ble.ble.isConnected) return;
      try {
        await ble.ble.send(Op.gaugeDisp, p);
      } catch (e) {
        if (mounted) setState(() => _msg = '请求失败：$e');
      }
    }

    await tx(const [0x01]);
    await tx(const [0x02]);
    _watchdog = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      await tx(const [0x02]);
    });
  }

  Future<void> _stop() async {
    _watchdog?.cancel();
    _watchdog = null;
    if (ble.ble.isConnected) {
      try {
        await ble.ble.send(Op.gaugeDisp, const [0x00]);
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _subscribed = false;
      _msg = '已停止订阅';
    });
  }

  @override
  Widget build(BuildContext context) {
    final ov = _ov;
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('电池状态',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            tooltip: _subscribed ? '停止订阅' : '订阅',
            onPressed: _subscribed ? _stop : _subscribe,
            icon: Icon(_subscribed ? Icons.pause_circle : Icons.play_circle,
                color: const Color(0xFF3CBE7E)),
          ),
          IconButton(
            tooltip: '手动刷新',
            onPressed: () => ble.ble.send(Op.gaugeDisp, const [0x02]),
            icon: const Icon(Icons.refresh),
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
                          style: const TextStyle(
                              color: Colors.grey, fontSize: 12)),
                    ),
                  ],
                ),
              ),
            const Divider(height: 12),
            Expanded(
              child: ov == null
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.battery_unknown,
                              size: 48, color: Colors.grey),
                          const SizedBox(height: 12),
                          const Text('暂无电池数据',
                              style: TextStyle(color: Colors.grey)),
                          const SizedBox(height: 6),
                          TextButton.icon(
                            onPressed: () =>
                                ble.ble.send(Op.gaugeDisp, const [0x02]),
                            icon: const Icon(Icons.refresh),
                            label: const Text('重新请求'),
                          ),
                        ],
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        _overviewCard(ov),
                        const SizedBox(height: 12),
                        _grid(ov),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _overviewCard(BatteryOverview ov) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _big(ov.soc, '车机 SOC %'),
                _big(ov.voltage, '总电压'),
                _big(ov.current, '总电流'),
              ],
            ),
            const SizedBox(height: 12),
            if (ov.heating)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.orange.withValues(alpha: .15),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Text('电池预热中',
                    style: TextStyle(color: Colors.orange, fontSize: 12)),
              ),
          ],
        ),
      ),
    );
  }

  Widget _big(String v, String label) => Column(
        children: [
          Text(v,
              style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  fontFamily: 'monospace')),
          const SizedBox(height: 2),
          Text(label, style: const TextStyle(color: Colors.grey, fontSize: 11)),
        ],
      );

  Widget _grid(BatteryOverview ov) {
    final rows = <(String, String)>[
      ('总功率', ov.powerKw),
      ('总充电量', ov.chargeKwh),
      ('总放电量', ov.dischargeKwh),
      ('剩余电量', ov.remainingKwh),
      ('当前容量', ov.capacityKwh),
      ('单体最高', ov.cellMax),
      ('单体最低', ov.cellMin),
      ('电池压差', ov.cellDiffMv),
      ('电池温度', ov.temp),
      ('剩余里程', ov.rangeKm),
      ('总里程', ov.odometer),
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            for (final (k, v) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(k,
                        style:
                            const TextStyle(color: Colors.grey, fontSize: 13)),
                    Text(v,
                        style: const TextStyle(
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w600)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
