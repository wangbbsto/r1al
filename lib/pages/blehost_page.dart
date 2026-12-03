import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/proto/blehost.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';

/// BLE Host 蓝牙按钮管理（0xF0，对齐官方 pages/bleHost）
class BleHostPage extends StatefulWidget {
  const BleHostPage({super.key});

  @override
  State<BleHostPage> createState() => _BleHostPageState();
}

class _BleHostPageState extends State<BleHostPage> {
  Uint8List? _uid;
  List<BleHostDevice> _devices = [];
  List<BleHostDevice> _found = [];
  String _msg = '正在读取模块 UID…';
  String? _status;
  bool _searching = false;
  StreamSubscription? _rxSub;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _init();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _init() async {
    // 读 UID：0xA0 无数据回包（前 14B 为 UID）
    if (!ble.ble.isConnected) {
      setState(() => _msg = '未连接蓝牙');
      return;
    }
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => _msg = '读取 UID 超时');
    });
    try {
      await ble.ble.send(Op.queryInfo, const []);
    } catch (e) {
      if (mounted) setState(() => _msg = '读取失败：$e');
    }
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length >= 18 && _uid == null) {
      _timer?.cancel();
      setState(() {
        _uid = BleHostCodec.uidOf(f.data);
        _msg = '已就绪，可搜索或查询已配对蓝牙按钮';
      });
      return;
    }
    if (f.type == Op.bleHost) {
      final r = BleHostCodec.parse(f.data);
      if (r == null) return;
      _timer?.cancel();
      if (!mounted) return;
      setState(() {
          _searching = false;
        _status = r.status;
        if (r.type == 4) {
          _devices = r.devices;
          _msg = '已配对 ${r.devices.length} 个设备';
        } else if (r.type == 3) {
          _found = r.devices;
          _msg = r.loading ? '搜索中…（点击「停止搜索」结束）' : '搜索完成';
        } else if (r.type == 6) {
          _msg = r.status ?? '操作完成';
        }
      });
    }
  }

  Future<void> _action(int action) async {
    final uid = _uid;
    if (uid == null) {
      _toast('未取得 UID，请稍候重试');
      return;
    }
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    setState(() {
      _searching = action == BleHostCodec.actions['find'];
      _status = null;
      _msg = action == BleHostCodec.actions['find'] ? '正在搜索…' : '正在执行…';
    });
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 8), () {
      if (mounted) {
        setState(() {
              _searching = false;
          _msg = '操作超时';
        });
      }
    });
    try {
      await ble.ble.send(Op.bleHost, BleHostCodec.createCommand(uid, action));
    } catch (e) {
      _timer?.cancel();
      if (mounted) {
        setState(() {
              _searching = false;
          _msg = '发送失败：$e';
        });
      }
    }
  }

  Future<void> _connect(BleHostDevice d) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('连接 ${d.name}'),
        content: Text('MAC：${d.mac}\n类型：${d.addrTypeText}\n信号：${d.signalLevel}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('连接')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    // 连接命令：UID + 5 + MAC 字节
    final uid = _uid!;
    final macBytes = [
      for (final part in d.mac.split(':')) int.parse(part, radix: 16),
    ];
    final cmd = Uint8List(uid.length + 1 + 6);
    cmd.setRange(0, uid.length, uid);
    cmd[uid.length] = BleHostCodec.actions['connect']!;
    cmd.setRange(uid.length + 1, uid.length + 7, macBytes);
    setState(() {
      _msg = '正在连接 ${d.name}…';
    });
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 8), () {
      if (mounted) {
        setState(() {
              _msg = '连接超时';
        });
      }
    });
    try {
      await ble.ble.send(Op.bleHost, cmd);
    } catch (e) {
      _timer?.cancel();
      if (mounted) setState(() => _msg = '发送失败：$e');
    }
  }

  Future<void> _delete(BleHostDevice d) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除 ${d.name}'),
        content: Text('MAC：${d.mac}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final uid = _uid!;
    final macBytes = [
      for (final part in d.mac.split(':')) int.parse(part, radix: 16),
    ];
    final cmd = Uint8List(uid.length + 1 + 6);
    cmd.setRange(0, uid.length, uid);
    cmd[uid.length] = BleHostCodec.actions['delete']!;
    cmd.setRange(uid.length + 1, uid.length + 7, macBytes);
    setState(() {
      _msg = '正在删除 ${d.name}…';
    });
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 8), () {
      if (mounted) {
        setState(() {
              _msg = '删除超时';
        });
      }
    });
    try {
      await ble.ble.send(Op.bleHost, cmd);
    } catch (e) {
      _timer?.cancel();
      if (mounted) setState(() => _msg = '发送失败：$e');
    }
  }

  void _toast(String m) {
    if (!mounted) return;
    R1Toast.show(context, m);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('BLE 按钮管理',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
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
            child: ListView(
              padding: const EdgeInsets.all(12),
              children: [
                // 已配对列表
                Text('已配对 ${_devices.length} 个',
                    style: const TextStyle(
                        fontWeight: FontWeight.w600, color: Colors.grey)),
                const SizedBox(height: 4),
                if (_devices.isEmpty)
                  Container(
                    padding: const EdgeInsets.all(16),
                    alignment: Alignment.center,
                    child: const Text('暂无已配对设备',
                        style: TextStyle(color: Colors.grey)),
                  )
                else
                  for (final d in _devices)
                    Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: ListTile(
                        leading: const Icon(Icons.bluetooth,
                            color: Color(0xFF3CBE7E)),
                        title: Text(d.name),
                        subtitle: Text(
                            '${d.mac} · ${d.addrTypeText} · ${d.rssiText} · 电量 ${d.battText}',
                            style: const TextStyle(fontSize: 11)),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '连接',
                              iconSize: 20,
                              onPressed: () => _connect(d),
                              icon: const Icon(Icons.link,
                                  color: Color(0xFF3CBE7E)),
                            ),
                            IconButton(
                              tooltip: '删除',
                              iconSize: 20,
                              onPressed: () => _delete(d),
                              icon: const Icon(Icons.delete_outline,
                                  color: Colors.redAccent),
                            ),
                          ],
                        ),
                      ),
                    ),
                const SizedBox(height: 12),
                // 搜索区
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _searching ? null : () => _action(BleHostCodec.actions['find']!),
                        icon: Icon(_searching
                            ? Icons.hourglass_top
                            : Icons.radar),
                        label: Text(_searching ? '搜索中…' : '搜索新设备'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _searching
                            ? () => _action(BleHostCodec.actions['stop']!)
                            : null,
                        icon: const Icon(Icons.stop),
                        label: const Text('停止搜索'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                // 搜索结果
                if (_found.isNotEmpty) ...[
                  Text('搜索到 ${_found.length} 个设备',
                      style: const TextStyle(
                          fontWeight: FontWeight.w600, color: Colors.grey)),
                  const SizedBox(height: 4),
                  for (final d in _found)
                    Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: ListTile(
                        leading: const Icon(Icons.bluetooth_searching),
                        title: Text(d.name),
                        subtitle: Text(
                            '${d.mac} · ${d.addrTypeText} · ${d.rssiText}',
                            style: const TextStyle(fontSize: 11)),
                        trailing: FilledButton(
                          onPressed: () => _connect(d),
                          child: const Text('配对'),
                        ),
                      ),
                    ),
                ],
                if (_status != null)
                  Card(
                    color: const Color(0xFF1A2B22),
                    child: ListTile(
                      leading: const Icon(Icons.info_outline,
                          color: Color(0xFF3CBE7E)),
                      title: Text(_status!),
                    ),
                  ),
                const SizedBox(height: 8),
                const Text(
                  '说明：模块作为 BLE 主机直接管理外部蓝牙按钮。添加后仍可在「蓝牙按钮」页配置'
                  '单击/双击动作；需先激活模块并取得 UID（0xA0）。',
                  style: TextStyle(color: Colors.grey, fontSize: 12, height: 1.6),
                ),
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }
}
