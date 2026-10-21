import 'dart:typed_data';
import 'package:flutter/material.dart';

import '../app.dart';
import '../core/ble/ble_service.dart';
import '../core/proto/opcodes.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _nameFilter = TextEditingController();
  List<BleDeviceInfo> _results = [];

  @override
  void initState() {
    super.initState();
    ble.ble.scanResults.addListener(_onScan);
    ble.ble.connected.addListener(_onConn);
    // 已连接时查询设备信息
    if (ble.ble.isConnected) {
      ble.ble.queryInfo();
    }
  }

  void _onScan() {
    if (mounted) setState(() => _results = ble.ble.scanResults.value);
  }

  void _onConn() {
    if (mounted) setState(() {});
  }

  Future<void> _scan() async {
    setState(() => _results = []);
    try {
      await ble.ble.startScan();
    } catch (_) {}
  }

  Future<void> _connect(BleDeviceInfo d) async {
    try {
      await ble.ble.connect(d);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已连接')),
      );
      await ble.ble.queryInfo();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('连接失败: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          _header(),
          Expanded(
            child: ble.ble.isConnected ? _controlPanel() : _scanPanel(),
          ),
        ],
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Row(
        children: [
          const Text('R1al',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
          const Spacer(),
          ValueListenableBuilder<bool>(
            valueListenable: ble.ble.connected,
            builder: (_, ok, __) => Row(
              children: [
                Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: ok ? const Color(0xFF3CBE7E) : Colors.redAccent,
                  ),
                ),
                const SizedBox(width: 6),
                ValueListenableBuilder<String>(
                  valueListenable: ble.ble.deviceName,
                  builder: (_, name, __) => Text(
                    ok ? (name.isEmpty ? '已连接' : name) : '未连接',
                    style: const TextStyle(fontSize: 13, color: Colors.grey),
                  ),
                ),
                if (ok)
                  IconButton(
                    icon: const Icon(Icons.link_off, size: 18),
                    onPressed: () => ble.ble.disconnect(),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _scanPanel() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _nameFilter,
          decoration: const InputDecoration(
            labelText: '过滤设备名（留空扫全部）',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _scan,
          icon: const Icon(Icons.radar),
          label: const Text('扫描设备'),
        ),
        const SizedBox(height: 16),
        for (final d in _results)
          Card(
            child: ListTile(
              leading: const Icon(Icons.bluetooth),
              title: Text(d.name),
              subtitle: Text(d.address),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _connect(d),
            ),
          ),
        if (_results.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 32),
            child: Center(
              child: Text('点击扫描查找模块\n（默认名称形如 TSL...）',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey)),
            ),
          ),
      ],
    );
  }

  Widget _controlPanel() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _section('车辆控制'),
        Row(children: [
          for (final (cmd, label) in const [
            (0, '左前门'),
            (1, '右前门'),
            (2, '左后门'),
            (3, '右后门'),
          ])
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: FilledButton.tonal(
                  onPressed: () => ble.vehicle(cmd),
                  child: Text(label),
                ),
              ),
            ),
        ]),
        const SizedBox(height: 8),
        _section('模拟滚轮（按住=动作，松开=停止）'),
        _wheelPad(),
        const SizedBox(height: 16),
        _section('实时参数（来自 0xA0 查询）'),
        const _ParamStrip(),
      ],
    );
  }

  Widget _wheelPad() {
    Widget keyBtn(String label, int key) => GestureDetector(
          onTapDown: (_) => ble.wheel(key),
          onTapUp: (_) => ble.wheel(WheelKey.release),
          onTapCancel: () => ble.wheel(WheelKey.release),
          child: Container(
            width: 76,
            height: 76,
            decoration: BoxDecoration(
              color: const Color(0xFF1E2230),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFF2E3448)),
            ),
            child: Center(
                child: Text(label,
                    style: const TextStyle(
                        fontSize: 15, fontWeight: FontWeight.w600))),
          ),
        );

    return Column(
      children: [
        keyBtn('上', WheelKey.up),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            keyBtn('左', WheelKey.left),
            const SizedBox(width: 8),
            keyBtn('OK', WheelKey.ok),
            const SizedBox(width: 8),
            keyBtn('右', WheelKey.right),
          ],
        ),
        const SizedBox(height: 8),
        keyBtn('下', WheelKey.down),
      ],
    );
  }

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 8),
        child: Text(title,
            style: const TextStyle(
                fontSize: 14, color: Colors.grey, fontWeight: FontWeight.w600)),
      );
}

/// 实时参数条：监听 0xA0 响应解析电压/电流/SOC/温度
class _ParamStrip extends StatefulWidget {
  const _ParamStrip();

  @override
  State<_ParamStrip> createState() => _ParamStripState();
}

class _ParamStripState extends State<_ParamStrip> {
  Map<String, String> _vals = {};

  @override
  void initState() {
    super.initState();
    ble.ble.rxFrames.listen(_onFrame);
    // 定时刷新
    Future.delayed(const Duration(seconds: 1), _tick);
  }

  void _tick() async {
    if (!mounted) return;
    await ble.ble.queryInfo();
    Future.delayed(const Duration(seconds: 3), _tick);
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length >= 24) {
      ble.setDeviceInfo(f.data);
      final d = f.data;
      final hw = ble.ble.connected.value ? d[0] : 0;
      // hw_ver 3/5/6/7/8/19：状态区 i[18..23]
      final esp = d[3];
      final on = d[19];
      final countMs = ((d[21] << 8) | d[20]) / 1000;
      final dat0 = d[22];
      final dat1 = d[23];
      if (!mounted) return;
      setState(() {
        _vals = {
          '硬件版本': '$hw',
          'ESP': '$esp',
          '自动操作': on == 1 ? '进行中' : '空闲',
          '倒计时': '${countMs.toStringAsFixed(1)}s',
          'dat0': '$dat0',
          'dat1': '$dat1',
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_vals.isEmpty) {
      return const Text('等待数据…', style: TextStyle(color: Colors.grey));
    }
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final e in _vals.entries)
          Chip(
            label: Text('${e.key}: ${e.value}'),
            backgroundColor: const Color(0xFF1E2230),
          ),
      ],
    );
  }
}
