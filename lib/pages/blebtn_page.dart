import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/data/module_catalog.dart';
import '../core/proto/blebtn.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';

/// 蓝牙按钮（0xBA，对齐官方 pages/bleBtn）
/// 读 [2] → 256B；添加 [1] 后等实体按钮事件帧（6/7B）；执行 0xBB [id]
class BleBtnPage extends StatefulWidget {
  const BleBtnPage({super.key});

  @override
  State<BleBtnPage> createState() => _BleBtnPageState();
}

class _BleBtnPageState extends State<BleBtnPage> {
  List<BleButton> _items = [];
  Uint8List _raw = Uint8List(BleButtonCodec.configLen);
  String _msg = '等待模块自动同步蓝牙按钮配置';
  bool _loading = false;
  String? _pendingName; // 添加模式等待按键
  StreamSubscription? _rxSub;
  Timer? _timer;

  static const _nameKey = 'blebtn_names';

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _load();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.addBleBtn) {
      if (f.data.length == BleButtonCodec.configLen) {
        _timer?.cancel();
        if (!mounted) return;
        setState(() {
          _raw = Uint8List.fromList(f.data);
          _items = BleButtonCodec.parse(f.data);
          _loading = false;
          _msg = _items.isEmpty ? '模块未配置蓝牙按钮' : '已加载 ${_items.length} 个蓝牙按钮';
        });
        _loadNames();
      } else if (_pendingName != null && f.data.length >= 6) {
        // 实体按钮事件帧：id u32 + 电量 u16（7B 时 bit6=双击）
        final id = _u32be(f.data, 0);
        final batt = BleButtonCodec.batteryFromBytes(f.data, 4);
        final isDb = f.data.length >= 7 && f.data[6] != 0;
        if (!mounted) return;
        setState(() {
          _items.add(BleButton(id,
              click: isDb ? 0 : 249, dbClick: isDb ? 248 : 0, battery: batt));
          _pendingName = null;
          _msg = '已识别蓝牙按钮 ${BleButton.macOf(id)}，正在写入配置';
        });
        _saveName(id, isDb ? '双击' : '单击');
        _save();
      } else if (f.data.length == 1 && f.data[0] == 1 && _pendingName != null) {
        // 等待按键提示
        _msg = '请点击实体蓝牙按钮完成添加';
        if (mounted) setState(() {});
      }
    }
  }

  Future<void> _load() async {
    if (!ble.ble.isConnected) {
      setState(() {
        _loading = false;
        _items = [];
        _msg = '未连接蓝牙';
      });
      return;
    }
    setState(() {
      _loading = true;
      _msg = '正在同步模块中的蓝牙按钮配置';
    });
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 6), () {
      if (mounted) {
        setState(() {
          _loading = false;
          _msg = '未收到 256 字节配置回包，请确认蓝牙密码已通过且模块在线';
        });
      }
    });
    try {
      await ble.ble.send(Op.addBleBtn, const [2]);
    } catch (e) {
      _timer?.cancel();
      if (mounted) {
        setState(() {
          _loading = false;
          _msg = '同步蓝牙按钮失败：$e';
        });
      }
    }
  }

  /// 添加：输入名称 → 发 [1] 进入添加模式
  Future<void> _startAdd() async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (_items.length >= BleButtonCodec.maxButtons) {
      _toast('已达 ${BleButtonCodec.maxButtons} 个上限');
      return;
    }
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('添加蓝牙按钮'),
        content: TextField(
          enableSuggestions: false,
          autocorrect: false,
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '按钮名称（可选）'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('下一步'),
          ),
        ],
      ),
    );
    if (name == null || !mounted) return;
    try {
      await ble.ble.send(Op.addBleBtn, const [1]);
      setState(() {
        _pendingName = name;
        _msg = name.isEmpty ? '请点击实体蓝牙按钮完成添加' : '请点击「$name」实体按钮完成添加';
      });
    } catch (e) {
      _toast('进入添加模式失败：$e');
    }
  }

  Future<void> _save() async {
    final bytes = BleButtonCodec.build(_items, _raw);
    try {
      await ble.ble.send(Op.addBleBtn, bytes);
      setState(() {
        _raw = bytes;
        _msg = '已保存 ${_items.length} 个蓝牙按钮';
      });
      _toast('已保存');
    } catch (e) {
      _toast('写入失败：$e');
    }
  }

  Future<void> _rename(int idx) async {
    final ctrl = TextEditingController(text: _items[idx].name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改按钮名称'),
        content: TextField(controller: ctrl, autofocus: true, enableSuggestions: false, autocorrect: false),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (name == null || !mounted) return;
    setState(() => _items[idx] = BleButton(_items[idx].id,
        click: _items[idx].click, dbClick: _items[idx].dbClick, name: name));
    await _saveName(_items[idx].id, name);
    _save();
  }

  Future<void> _editAction(int idx, {required bool dbClick}) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final group = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          children: [
            ListTile(
                title: Text(dbClick ? '双击动作' : '单击动作',
                    style: const TextStyle(fontWeight: FontWeight.w700))),
            for (final (name, _) in ModuleCatalog.actionGroups)
              ListTile(
                title: Text(name),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.pop(ctx, name),
              ),
          ],
        ),
      ),
    );
    if (group == null || !mounted) return;
    final items = ModuleCatalog.actionGroups.firstWhere((g) => g.$1 == group).$2;
    final label = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          children: [
            ListTile(
                title: Text(group,
                    style: const TextStyle(fontWeight: FontWeight.w700))),
            for (final (name, _) in items)
              ListTile(title: Text(name), onTap: () => Navigator.pop(ctx, name)),
          ],
        ),
      ),
    );
    if (label == null || !mounted) return;
    final code = items.firstWhere((e) => e.$1 == label).$2;
    setState(() {
      _items[idx] = BleButton(_items[idx].id,
          click: dbClick ? _items[idx].click : code,
          dbClick: dbClick ? code : _items[idx].dbClick,
          name: _items[idx].name,
          battery: _items[idx].battery);
      _msg = '配置已修改（未保存）';
    });
  }

  /// 执行测试：0xBB [id]（单击动作码作为 id 传）
  Future<void> _exec(int idx, {required bool dbClick}) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final code = dbClick ? _items[idx].dbClick : _items[idx].click;
    if (code == 0 || code == 249 || code == 248) {
      _toast('该动作为无操作');
      return;
    }
    try {
      await ble.ble.send(Op.shortcutTest, [code & 0xFF]);
      _toast('已发送动作（${_actionName(code)}）');
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  void _remove(int idx) {
    setState(() {
      _items.removeAt(idx);
      _msg = '已删除（未保存）';
    });
  }

  String _actionName(int code) =>
      ModuleCatalog.actionName(code) ?? '0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}';

  Future<void> _loadNames() async {
    final p = await SharedPreferences.getInstance();
    final map = p.getString(_nameKey);
    if (map == null || map.isEmpty) return;
    try {
      final decoded = jsonDecode(map) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        for (final b in _items) {
          final name = decoded['${b.id}'];
          if (name is String && name.isNotEmpty) b.name = name;
        }
      });
    } catch (_) {}
  }

  Future<void> _saveName(int id, String name) async {
    final p = await SharedPreferences.getInstance();
    final map = p.getString(_nameKey);
    Map<String, String> m = {};
    if (map != null && map.isNotEmpty) {
      try {
        m = (jsonDecode(map) as Map<String, dynamic>)
            .map((k, v) => MapEntry(k, v.toString()));
      } catch (_) {}
    }
    m['$id'] = name;
    await p.setString(_nameKey, jsonEncode(m));
  }

  int _u32be(Uint8List b, int o) =>
      ((b[o] & 0xFF) << 24) | ((b[o + 1] & 0xFF) << 16) |
      ((b[o + 2] & 0xFF) << 8) | (b[o + 3] & 0xFF);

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
        title: const Text('蓝牙按钮',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            tooltip: '重新同步',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
          FilledButton(
            onPressed: _save,
            child: const Text('保存'),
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
            child: _items.isEmpty
                ? Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.bluetooth_searching,
                            size: 48, color: Colors.grey),
                        const SizedBox(height: 12),
                        Text(_loading ? '同步中…' : '暂无蓝牙按钮',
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
                    itemCount: _items.length,
                    itemBuilder: (_, i) {
                      final b = _items[i];
                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 4),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Text(BleButton.macOf(b.id),
                                      style: const TextStyle(
                                          color: Colors.blueGrey,
                                          fontSize: 12,
                                          fontFamily: 'monospace')),
                                  if (b.battery != null)
                                    Padding(
                                      padding: const EdgeInsets.only(left: 8),
                                      child: Text('电量 ${b.battery}%',
                                          style: const TextStyle(
                                              fontSize: 11,
                                              color: Colors.grey)),
                                    ),
                                  const Spacer(),
                                  TextButton(
                                    onPressed: () => _rename(i),
                                    child: const Text('改名'),
                                  ),
                                  IconButton(
                                    tooltip: '删除',
                                    iconSize: 18,
                                    onPressed: () => _remove(i),
                                    icon: const Icon(Icons.close,
                                        color: Colors.grey),
                                  ),
                                ],
                              ),
                              if (b.name.isNotEmpty)
                                Padding(
                                  padding:
                                      const EdgeInsets.only(bottom: 4),
                                  child: Text(b.name,
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w600)),
                                ),
                              _actionRow('单击', b.click, () => _editAction(i, dbClick: false),
                                  () => _exec(i, dbClick: false)),
                              _actionRow('双击', b.dbClick, () => _editAction(i, dbClick: true),
                                  () => _exec(i, dbClick: true)),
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
                    onPressed: _startAdd,
                    icon: const Icon(Icons.add, size: 18),
                    label: Text(_pendingName != null ? '等待按键…' : '添加蓝牙按钮'),
                  ),
                ),
                const SizedBox(width: 12),
                OutlinedButton(
                  onPressed: _items.isEmpty ? null : () {
                    setState(() => _items.clear());
                    _save();
                  },
                  child: const Text('清空'),
                ),
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }

  Widget _actionRow(String label, int code, VoidCallback onEdit, VoidCallback onExec) {
    return Row(
      children: [
        SizedBox(width: 56, child: Text(label, style: const TextStyle(fontSize: 13, color: Colors.grey))),
        Expanded(
          child: InkWell(
            onTap: onEdit,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                code == 0
                    ? '无操作'
                    : (code == 249 || code == 248
                        ? '（待配置）'
                        : _actionName(code)),
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ),
        IconButton(
          tooltip: '执行测试',
          iconSize: 18,
          onPressed: onExec,
          icon: const Icon(Icons.play_arrow, color: Color(0xFF3CBE7E)),
        ),
      ],
    );
  }
}
