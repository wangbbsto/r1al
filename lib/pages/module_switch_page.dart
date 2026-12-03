import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';

/// 模块开关（对齐官方 pages/moduleSwitch）
/// 状态：0xA0 [] 回包 byte28 bit3（0=启用 1=停用）
/// 切换：0xBB [252] 启用 / [251] 停用 → 回读确认
class ModuleSwitchPage extends StatefulWidget {
  const ModuleSwitchPage({super.key});

  @override
  State<ModuleSwitchPage> createState() => _ModuleSwitchPageState();
}

class _ModuleSwitchPageState extends State<ModuleSwitchPage> {
  bool? _enabled; // null = 未知
  String _stateText = '状态未知';
  String _lastRead = '暂无';
  String _lastAction = '暂无动作';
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
        _stateText = en ? '已启用' : '已停用';
        _lastRead = _now();
      });
    }
  }

  Future<void> _readState() async {
    if (!ble.ble.isConnected) {
      setState(() {
        _enabled = null;
        _stateText = '未连接';
      });
      return;
    }
    _readTimer?.cancel();
    _readTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => _stateText = '读取超时，请重试');
    });
    try {
      await ble.ble.send(Op.queryInfo, const []);
    } catch (_) {}
  }

  Future<void> _toggle(bool enable) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (_busy) return;
    setState(() => _busy = true);
    try {
      // 启用 → 0xBB [252]；停用 → 0xBB [251]
      await ble.ble.send(Op.shortcutTest, [enable ? 252 : 251]);
      // 回读确认
      await Future.delayed(const Duration(milliseconds: 400));
      await ble.ble.send(Op.queryInfo, const []);
      if (!mounted) return;
      setState(() {
        _lastAction = '${enable ? '启用' : '停用'}指令已发送 · 等待回读';
      });
      _toast(enable ? '模块启用指令已发送' : '模块停用指令已发送');
    } catch (e) {
      _toast('发送失败：$e');
    }
    setState(() => _busy = false);
  }

  String _now() {    final t = DateTime.now();
    return '${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} '
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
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
        title: const Text('模块开关',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
      ),
      body: SafeArea(
        child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('模块总开关（0xA0 状态 · 0xBB 251/252 切换）',
              style: TextStyle(color: Colors.grey, fontSize: 13)),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        _enabled == null
                            ? Icons.help_outline
                            : (_enabled! ? Icons.check_circle : Icons.cancel),
                        color: _enabled == null
                            ? Colors.grey
                            : (_enabled! ? const Color(0xFF3CBE7E) : Colors.redAccent),
                        size: 28,
                      ),
                      const SizedBox(width: 10),
                      Text(_stateText,
                          style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                              color: _enabled == null
                                  ? Colors.grey
                                  : (_enabled!
                                      ? const Color(0xFF3CBE7E)
                                      : Colors.redAccent))),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text('上次读取：$_lastRead',
                      style: const TextStyle(color: Colors.grey, fontSize: 12)),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton(
                          onPressed: _busy || (_enabled ?? false) ? null : () => _toggle(true),
                          child: const Text('启用模块'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.redAccent,
                          ),
                          onPressed: _busy || !(_enabled ?? true) ? null : () => _toggle(false),
                          child: const Text('停用模块'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(_lastAction,
                      style: const TextStyle(color: Colors.grey, fontSize: 12)),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _readState,
            icon: const Icon(Icons.refresh),
            label: const Text('重新读取状态'),
          ),
          const SizedBox(height: 8),
          const Text(
            '说明：状态来自模块参数表 byte28 bit3（0=启用）。切换通过 0xBB 执行内建槽 251/252，发送后自动回读确认。',
            style: TextStyle(color: Colors.grey, fontSize: 12, height: 1.6),
          ),
        ],
      ),
      ),
    );
  }
}
