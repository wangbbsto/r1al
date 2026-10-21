import 'package:flutter/material.dart';

import '../app.dart';
import '../core/proto/d933.dart';

/// D933 中文开关面板：4 个开关 + 全部关闭按钮
class D933Page extends StatefulWidget {
  const D933Page({super.key});

  @override
  State<D933Page> createState() => _D933PageState();
}

class _D933PageState extends State<D933Page> {
  final Map<String, bool> _switchState = {
    for (final p in D933Preset.presets.where((p) => p.asSwitch)) p.name: false,
  };

  Future<void> _send(D933Preset preset) async {
    if (!ble.ble.isConnected) {
      _toast('未连接');
      return;
    }
    try {
      await ble.ble.sendRaw(preset.build());
      // 发送成功即弹窗（不依赖回包确认状态）
      _toast('${preset.name}：操作成功');
    } catch (e) {
      _toast('发送失败: $e');
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        behavior: SnackBarBehavior.floating,
        backgroundColor: const Color(0xFF0B7A43),
        duration: const Duration(milliseconds: 1200),
      ),
    );
  }

  /// 点开关：跳转到目标状态（不做状态回读），弹成功
  void _toggle(D933Preset preset, bool target) {
    setState(() => _switchState[preset.name] = target);
    _send(preset);
  }

  @override
  Widget build(BuildContext context) {
    final switches = D933Preset.presets.where((p) => p.asSwitch).toList();
    final close = D933Preset.presets.firstWhere((p) => !p.asSwitch);

    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('D933 命令',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          const Text('大哥固件扩展命令 · 中文开关面板',
              style: TextStyle(color: Colors.grey, fontSize: 13)),
          const SizedBox(height: 20),
          for (final p in switches)
            Card(
              margin: const EdgeInsets.only(bottom: 12),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(p.name,
                              style: const TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.w600)),
                          const SizedBox(height: 2),
                          Text(
                            '子命令 ${p.sub} · A=${p.a} · B=${p.b}',
                            style: const TextStyle(
                                color: Colors.grey, fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                    // 开关：点击开/关 → 发送 + 成功弹窗
                    Switch(
                      value: _switchState[p.name] ?? false,
                      onChanged: (v) => _toggle(p, v),
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 12),
          // 全部关闭：单按钮发送
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: ListTile(
              leading: const Icon(Icons.power_settings_new,
                  color: Colors.redAccent),
              title: Text(close.name,
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w600)),
              subtitle: const Text('子命令 2 · 一次发送全部关闭',
                  style: TextStyle(color: Colors.grey, fontSize: 12)),
              trailing: FilledButton.icon(
                onPressed: () => _send(close),
                icon: const Icon(Icons.send, size: 16),
                label: const Text('发送'),
              ),
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            '说明：D933 命令无状态回读，点击后模块执行即弹「操作成功」；\n'
            '开关位置仅作记录，重启后不会同步。后续可升级为状态查询。',
            style: TextStyle(color: Colors.grey, fontSize: 12, height: 1.6),
          ),
        ],
      ),
    );
  }
}
