import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app.dart';

import '../core/proto/opcodes.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// 模块开关：只有一个总开关（0xA0 byte28 bit3 读，0xBB 251/252 写）
class ModuleSwitchPage extends StatefulWidget {
  const ModuleSwitchPage({super.key});

  @override
  State<ModuleSwitchPage> createState() => _ModuleSwitchPageState();
}

class _ModuleSwitchPageState extends State<ModuleSwitchPage> {
  bool? _enabled;
  String _lastRead = '--';
  bool _busy = false;
  StreamSubscription? _rxSub;
  Timer? _readTimer;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _readState();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _readTimer?.cancel();
    super.dispose();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length >= 29) {
      _readTimer?.cancel();
      final en = 0 == ((f.data[28] >> 3) & 1);
      if (!mounted) return;
      setState(() {
        _enabled = en;
        _lastRead = _now();
      });
    }
  }

  Future<void> _readState() async {
    if (!ble.ble.isConnected) {
      if (mounted) setState(() => _enabled = null);
      return;
    }
    _readTimer?.cancel();
    _readTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) R1Toast.show(context, '读取超时，请重试', err: true);
    });
    try {
      await ble.ble.send(Op.queryInfo, const []);
    } catch (_) {}
  }

  Future<void> _toggle(bool enable) async {
    if (!ble.ble.isConnected) {
      R1Toast.show(context, '先连接蓝牙', err: true);
      return;
    }
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await ble.ble.send(Op.shortcutTest, [enable ? 252 : 251]);
      await Future.delayed(const Duration(milliseconds: 400));
      await ble.ble.send(Op.queryInfo, const []);
      if (!mounted) return;
      R1Toast.show(context, enable ? '已开启模块总开关' : '已关闭模块总开关');
      _readState();
    } catch (e) {
      if (mounted) R1Toast.show(context, '发送失败：$e', err: true);
    }
    if (mounted) setState(() => _busy = false);
  }

  String _now() {
    final t = DateTime.now();
    return '${t.hour.toString().padLeft(2, '0')}:'
        '${t.minute.toString().padLeft(2, '0')}:'
        '${t.second.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final on = _enabled ?? false;
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(title: const Text('模块开关')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('总开关',
                              style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                  color: R1Theme.main)),
                          const SizedBox(height: 2),
                          Text('关闭后模块停止执行全部控制指令',
                              style: TextStyle(
                                  fontSize: 11.5, color: R1Theme.sub)),
                        ],
                      ),
                    ),
                    Switch(
                      value: on,
                      onChanged: (_busy || _enabled == null)
                          ? null
                          : (v) => _toggle(v),
                    ),
                  ],
                ),
              ),
            ),
            Card(
              child: Column(
                children: [
                  _row('当前状态', _enabled == null ? '未知' : (on ? '已开启' : '已关闭')),
                  Divider(
                      height: 1,
                      indent: 16,
                      endIndent: 16,
                      color: R1Theme.line),
                  _row('最近同步', _lastRead),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        child: Row(
          children: [
            Expanded(
                child: Text(label,
                    style: TextStyle(fontSize: 14, color: R1Theme.sub))),
            Text(value,
                style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
          ],
        ),
      );
}
