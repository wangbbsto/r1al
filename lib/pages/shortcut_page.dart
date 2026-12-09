import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/data/module_catalog.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/shortcut.dart';
import '../core/theme.dart';

/// 快捷指令（0xAB 读取/写入 256B，0xBB 执行 fun 动作码）
/// 对齐官方：进页同步模块 256B → 列表增删改 → 显式保存回写 → 执行测试
class ShortcutPage extends StatefulWidget {
  const ShortcutPage({super.key});

  @override
  State<ShortcutPage> createState() => _ShortcutPageState();
}

class _ShortcutPageState extends State<ShortcutPage> {
  List<ShortcutEntry> _entries = [];
  Uint8List _base = Uint8List(ShortcutCodec.configLen);
  bool _loading = false;
  String _msg = '尚未同步模块快捷指令';
  StreamSubscription? _rxSub;
  Timer? _loadTimer;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _load();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _loadTimer?.cancel();
    super.dispose();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.shortcutCfg && f.data.length == ShortcutCodec.configLen) {
      _loadTimer?.cancel();
      if (!mounted) return;
      setState(() {
        _base = Uint8List.fromList(f.data);
        _entries = ShortcutCodec.parseEntries(_base);
        _loading = false;
        _msg = _entries.isEmpty ? '模块未配置快捷指令' : '已加载 ${_entries.length} 条快捷指令';
      });
    }
  }

  Future<void> _load() async {
    if (!ble.ble.isConnected) {
      setState(() {
        _msg = '未连接蓝牙';
        _loading = false;
      });
      return;
    }
    setState(() {
      _loading = true;
      _msg = '正在同步模块中的快捷指令配置…';
    });
    _loadTimer?.cancel();
    _loadTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) {
        setState(() {
          _loading = false;
          _msg = '未收到 256 字节配置回包，请确认蓝牙密码已通过且模块在线';
        });
      }
    });
    try {
      await ble.ble.send(Op.shortcutCfg, const [0x02]);
    } catch (e) {
      _loadTimer?.cancel();
      if (mounted) {
        setState(() {
          _loading = false;
          _msg = '同步快捷指令失败：$e';
        });
      }
    }
  }

  Future<void> _save() async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final bytes = ShortcutCodec.buildBytes(_entries, _base);
    try {
      await ble.ble.send(Op.shortcutCfg, bytes);
      setState(() {
        _base = Uint8List.fromList(bytes);
        _msg = '已保存 ${_entries.length} 条快捷指令';
      });
      _toast('已保存');
    } catch (e) {
      _toast('写入失败：$e');
    }
  }

  /// 执行测试：官方 executeAction 发 **fun 动作码**（0xBB + fun），
  /// 不是槽号——发槽号会被模块当作动作码解释，可能"无动作"或误触发
  /// 恰为有效码的座椅记忆等动作（v1.44 修复）。
  Future<void> _exec(int slot) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    ShortcutEntry? e;
    for (final x in _entries) {
      if (x.slot == slot) {
        e = x;
        break;
      }
    }
    if (e == null || e.fun == 0) {
      _toast('该槽位未配置动作（fun=0）');
      return;
    }
    try {
      await ble.ble.send(Op.shortcutTest, [e.fun & 0xFF]);
      _toast('已发送快捷指令动作 ${_funName(e.fun)}（码 ${e.fun}）');
    } catch (e2) {
      _toast('发送失败：$e2');
    }
  }

  /// 两级选择器：组 → 选项 → 返回码
  Future<int?> _pickCode(
    List<(String, List<(String, int)>)> groups,
    String title,
  ) async {
    final group = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          children: [
            ListTile(
                title: Text(title,
                    style: const TextStyle(fontWeight: FontWeight.w700))),
            for (final (name, _) in groups)
              ListTile(
                title: Text(name),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.pop(ctx, name),
              ),
          ],
        ),
      ),
    );
    if (group == null) return null;
    if (!mounted) return null;
    final items = groups.firstWhere((g) => g.$1 == group).$2;
    final label = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          children: [
            ListTile(
                title: Text(group,
                    style: const TextStyle(fontWeight: FontWeight.w700))),
            for (final (name, _) in items)
              ListTile(
                  title: Text(name), onTap: () => Navigator.pop(ctx, name)),
          ],
        ),
      ),
    );
    if (label == null) return null;
    return items.firstWhere((e) => e.$1 == label).$2;
  }

  Future<void> _add() async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (_entries.length >= ShortcutCodec.maxSlots) {
      _toast('快捷指令超过 ${ShortcutCodec.maxSlots} 条上限');
      return;
    }
    final btn = await _pickCode(ModuleCatalog.buttonGroups, '选择按钮/事件');
    if (btn == null || !mounted) return;
    final fun = await _pickCode(ModuleCatalog.actionGroups, '选择动作');
    if (fun == null || !mounted) return;
    setState(() {
      _entries.add(ShortcutEntry(_entries.length, btn, fun));
      _msg = '已添加（未保存）';
    });
  }

  Future<void> _edit(int index, {required bool btn}) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final code = await _pickCode(
        btn ? ModuleCatalog.buttonGroups : ModuleCatalog.actionGroups,
        btn ? '选择按钮/事件' : '选择动作');
    if (code == null || !mounted) return;
    setState(() {
      final e = _entries[index];
      _entries[index] =
          ShortcutEntry(e.slot, btn ? code : e.btn, btn ? e.fun : code);
      _msg = '已修改（未保存）';
    });
  }

  Future<void> _remove(int index) async {
    setState(() {
      _entries.removeAt(index);
      // 槽号重新映射
      for (var i = 0; i < _entries.length; i++) {
        final e = _entries[i];
        _entries[i] = ShortcutEntry(i, e.btn, e.fun);
      }
      _msg = '已删除（未保存）';
    });
  }

  Future<void> _removeAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除所有快捷指令？'),
        content: Text('将清空全部 ${_entries.length} 条快捷指令并写入模块'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child:
                  const Text('删除', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _entries.clear());
    await _save();
  }

  void _toast(String msg) {
    R1Toast.show(context, msg);
  }

  String _btnName(int code) =>
      ModuleCatalog.buttonName(code) ??
      'TSL 按钮 0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}';
  String _funName(int code) =>
      ModuleCatalog.actionName(code) ??
      '模块动作 0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('快捷指令',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            tooltip: '重新同步',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
          FilledButton.icon(
            onPressed: _save,
            icon: const Icon(Icons.save_outlined, size: 16),
            label: const Text('保存'),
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
                          style: TextStyle(
                              fontSize: 12,
                              color: _loading ? Colors.amber : Colors.grey)),
                    ),
                  ],
                ),
              ),
            const Divider(height: 12),
            Expanded(
              child: _entries.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.touch_app_outlined,
                              size: 48, color: Colors.grey),
                          const SizedBox(height: 12),
                          Text(_loading ? '同步中…' : '暂无快捷指令',
                              style: const TextStyle(color: Colors.grey)),
                          const SizedBox(height: 6),
                          if (!_loading)
                            TextButton.icon(
                              onPressed: _load,
                              icon: const Icon(Icons.refresh),
                              label: const Text('重新同步模块'),
                            ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: _entries.length,
                      itemBuilder: (_, i) {
                        final e = _entries[i];
                        return Card(
                          margin: const EdgeInsets.only(bottom: 8),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 6),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Text('槽 ${e.slot + 1}',
                                        style: const TextStyle(
                                            color: Colors.blueGrey,
                                            fontSize: 12,
                                            fontFamily: 'monospace')),
                                    const Spacer(),
                                    IconButton(
                                      tooltip: '删除',
                                      iconSize: 18,
                                      onPressed: () => _remove(i),
                                      icon: const Icon(Icons.close,
                                          color: Colors.grey),
                                    ),
                                  ],
                                ),
                                InkWell(
                                  onTap: () => _edit(i, btn: true),
                                  child: Padding(
                                    padding:
                                        const EdgeInsets.symmetric(vertical: 4),
                                    child: Row(
                                      children: [
                                        const SizedBox(
                                            width: 64, child: Text('按钮/事件')),
                                        Expanded(
                                            child: Text(_btnName(e.btn),
                                                style: const TextStyle(
                                                    fontWeight:
                                                        FontWeight.w600))),
                                        const Icon(Icons.chevron_right,
                                            size: 18, color: Colors.grey),
                                      ],
                                    ),
                                  ),
                                ),
                                InkWell(
                                  onTap: () => _edit(i, btn: false),
                                  child: Padding(
                                    padding:
                                        const EdgeInsets.symmetric(vertical: 4),
                                    child: Row(
                                      children: [
                                        const SizedBox(
                                            width: 64, child: Text('动作')),
                                        Expanded(
                                            child: Text(_funName(e.fun),
                                                style: const TextStyle(
                                                    fontWeight:
                                                        FontWeight.w600))),
                                        IconButton(
                                          tooltip: '执行测试',
                                          iconSize: 18,
                                          onPressed: () => _exec(e.slot),
                                          icon: const Icon(Icons.play_arrow,
                                              color: Color(0xFF3CBE7E)),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _add,
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('新增指令'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton(
                    onPressed: _entries.isEmpty ? null : _removeAll,
                    child: const Text('删除全部'),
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
