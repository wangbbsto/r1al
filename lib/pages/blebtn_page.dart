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
import 'widgets/ble_page_chrome.dart';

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
  static const _batteryKey = 'blebtn_battery';

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    ble.ble.connected.addListener(_onConn);
    _load();
  }

  @override
  void dispose() {
    ble.ble.connected.removeListener(_onConn);
    _rxSub?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  void _onConn() {
    if (!mounted) return;
    setState(() {});
    if (ble.ble.isConnected) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ble.ble.isConnected) _load();
      });
    }
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type != Op.addBleBtn) return;
    final data = f.data;
    if (data.length == BleButtonCodec.configLen) {
      _timer?.cancel();
      if (!mounted) return;
      setState(() {
        _raw = Uint8List.fromList(data);
        _items = BleButtonCodec.parse(data);
        _loading = false;
        _msg = _items.isEmpty ? '模块未配置蓝牙按钮' : '已加载 ${_items.length} 个蓝牙按钮';
      });
      _loadNames();
      return;
    }
    // [1] = 模块已进入添加模式，等待实体按键
    if (data.length == 1 && data[0] == 1) {
      if (_pendingName != null) {
        if (mounted) setState(() => _msg = '请点击实体蓝牙按钮完成添加');
      }
      return;
    }
    // 6B = 添加事件：id u32 + batt u16（batt 高位 0x80 = 支持双击）
    if (data.length == 6) {
      _handleAddEvent(Uint8List.fromList(data));
      return;
    }
    // 7B = 已有按钮被按下：id u32 + batt u16 + 单击/双击标志
    if (data.length >= 7) {
      _handleButtonEvent(Uint8List.fromList(data));
    }
  }

  void _handleAddEvent(Uint8List data) {
    final id = _u32be(data, 0);
    var raw5 = data[5] & 0xFF;
    final hasDouble = (raw5 & 0x80) != 0;
    raw5 &= 0x7F;
    final batt = BleButtonCodec.batteryFromValue(raw5 << 8 | (data[4] & 0xFF));
    final name = (_pendingName == null || _pendingName!.trim().isEmpty)
        ? '蓝牙按钮'
        : _pendingName!.trim();
    if (_items.any((e) => e.id == id)) {
      setState(() {
        for (final e in _items) {
          if (e.id == id) e.battery = batt;
        }
        _pendingName = null;
        _msg = '这个按键已经添加过了，请换一个键';
      });
      _toast('这个按键已经添加过了，请换一个键');
      _saveBattery(id, batt);
      return;
    }
    if (_items.length >= BleButtonCodec.maxButtons) {
      setState(() {
        _pendingName = null;
        _msg = '按键槽已满 ${BleButtonCodec.maxButtons} 个，请先删除不用的按钮';
      });
      _toast('按键槽已满 ${BleButtonCodec.maxButtons} 个');
      return;
    }
    setState(() {
      _items.add(BleButton(id,
          click: hasDouble ? 249 : 0,
          dbClick: hasDouble ? 248 : 0,
          name: name,
          battery: batt));
      _pendingName = null;
      _msg = '已识别蓝牙按钮 ${BleButton.macOf(id)}，正在写入配置';
    });
    _saveName(id, name);
    _saveBattery(id, batt);
    _save(silent: true);
  }

  void _handleButtonEvent(Uint8List data) {
    final id = _u32be(data, 0);
    var raw5 = data[5] & 0xFF;
    raw5 &= 0x7F;
    final batt = BleButtonCodec.batteryFromValue(raw5 << 8 | (data[4] & 0xFF));
    final isDouble = (data[6] & 0xFF) != 0;
    BleButton? hit;
    for (final e in _items) {
      if (e.id == id) hit = e;
    }
    if (hit == null) return;
    hit.battery = batt;
    _saveBattery(id, batt);
    final code = isDouble ? hit.dbClick : hit.click;
    final action = _actionName(code);
    if (mounted) {
      setState(() {
        _msg = '${hit!.name.isEmpty ? '蓝牙按钮' : hit!.name} '
            '${isDouble ? '双击' : '单击'}：$action';
      });
    }
    _toast('${hit!.name.isEmpty ? '蓝牙按钮' : hit!.name} '
        '${isDouble ? '双击' : '单击'}\n$action');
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
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '按钮名称（可选）'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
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

  Future<void> _save({bool silent = false}) async {
    final bytes = BleButtonCodec.build(_items, _raw);
    try {
      await ble.ble.send(Op.addBleBtn, bytes);
      if (!mounted) return;
      setState(() {
        _raw = bytes;
        _msg = '已保存 ${_items.length} 个蓝牙按钮';
      });
      if (!silent) _toast('已保存');
    } catch (e) {
      if (mounted) _toast('写入失败：$e');
    }
  }

  Future<void> _rename(int idx) async {
    final ctrl = TextEditingController(text: _items[idx].name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改按钮名称'),
        content: TextField(controller: ctrl, autofocus: true),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (name == null || !mounted) return;
    setState(() => _items[idx] = BleButton(_items[idx].id,
        click: _items[idx].click,
        dbClick: _items[idx].dbClick,
        name: name,
        battery: _items[idx].battery));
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
    final items =
        ModuleCatalog.actionGroups.firstWhere((g) => g.$1 == group).$2;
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
    if (label == null || !mounted) return;
    final code = items.firstWhere((e) => e.$1 == label).$2;
    setState(() {
      _items[idx] = BleButton(_items[idx].id,
          click: dbClick ? _items[idx].click : code,
          dbClick: dbClick ? code : _items[idx].dbClick,
          name: _items[idx].name,
          battery: _items[idx].battery);
      _msg = '配置已保存';
    });
    await _save(silent: true);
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

  Future<void> _remove(int idx) async {
    final b = _items[idx];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除按钮'),
        content: Text(
            '确定要删除蓝牙按钮 ${b.name.isEmpty ? BleButton.macOf(b.id) : b.name} 吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _items.removeAt(idx);
      _msg = '已删除';
    });
    await _save(silent: true);
  }

  Future<void> _clearAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除全部'),
        content: const Text('确定删除所有蓝牙按钮？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _clearLocalMaps();
    if (!mounted) return;
    setState(() => _items.clear());
    await _save();
  }

  String _actionName(int code) =>
      ModuleCatalog.actionName(code) ??
      '0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}';

  Future<void> _loadNames() async {
    final p = await SharedPreferences.getInstance();
    final nameMap = p.getString(_nameKey);
    final batMap = p.getString(_batteryKey);
    Map<String, dynamic> decodedNames = {};
    Map<String, dynamic> decodedBat = {};
    try {
      if (nameMap != null && nameMap.isNotEmpty) {
        decodedNames = jsonDecode(nameMap) as Map<String, dynamic>;
      }
    } catch (_) {}
    try {
      if (batMap != null && batMap.isNotEmpty) {
        decodedBat = jsonDecode(batMap) as Map<String, dynamic>;
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      for (final b in _items) {
        final name = decodedNames['${b.id}'];
        if (name is String && name.isNotEmpty) b.name = name;
        final bat = decodedBat['${b.id}'];
        if (bat is num) b.battery = bat.toInt();
      }
    });
  }

  Future<void> _saveBattery(int id, int battery) async {
    final p = await SharedPreferences.getInstance();
    Map<String, dynamic> m = {};
    try {
      final raw = p.getString(_batteryKey);
      if (raw != null && raw.isNotEmpty) {
        m = jsonDecode(raw) as Map<String, dynamic>;
      }
    } catch (_) {}
    m['$id'] = battery;
    await p.setString(_batteryKey, jsonEncode(m));
  }

  Future<void> _clearLocalMaps() async {
    final p = await SharedPreferences.getInstance();
    await p.remove(_nameKey);
    await p.remove(_batteryKey);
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
      ((b[o] & 0xFF) << 24) |
      ((b[o + 1] & 0xFF) << 16) |
      ((b[o + 2] & 0xFF) << 8) |
      (b[o + 3] & 0xFF);

  void _toast(String m) {
    R1Toast.show(context, m);
  }

  String get _headerSub {
    if (!ble.ble.isConnected) return '请先到蓝牙页连接模块';
    if (_pendingName != null) return '请按实体蓝牙按钮完成添加';
    if (_loading) return '正在同步模块按钮配置';
    return '外接按键绑定单击/双击动作';
  }

  Widget _addButton() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(17),
        child: InkWell(
          borderRadius: BorderRadius.circular(17),
          onTap: _pendingName != null ? null : _startAdd,
          child: Ink(
            height: 58,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [Color(0xFF18D8CE), Color(0xFF1DE38D)],
              ),
              borderRadius: BorderRadius.circular(17),
              boxShadow: [
                BoxShadow(
                  color: const Color(0xFF17D9B5)
                      .withValues(alpha: R1Theme.isDark ? 0.18 : 0.28),
                  blurRadius: 16,
                  offset: const Offset(0, 7),
                ),
              ],
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.add_rounded,
                    size: 21, color: Color(0xFF08312E)),
                const SizedBox(width: 4),
                Text(_pendingName != null ? '等待实体按钮…' : '添加蓝牙按钮',
                    style: const TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF08312E))),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _emptyCard() {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 42),
      decoration: BoxDecoration(
        color: R1Theme.isDark
            ? R1Theme.card.withValues(alpha: 0.96)
            : Colors.white.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(17),
        border: Border.all(color: R1Theme.line.withValues(alpha: 0.45)),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0F172A)
                .withValues(alpha: R1Theme.isDark ? 0.24 : 0.035),
            blurRadius: 18,
            offset: const Offset(0, 7),
          ),
        ],
      ),
      child: Column(
        children: [
          Text(_loading ? '正在同步…' : '暂无蓝牙按钮',
              style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  color: R1Theme.main)),
          const SizedBox(height: 10),
          Text(_loading ? '正在从模块读取按钮配置，请稍候' : '点击上方「添加蓝牙按钮」，输入名称后按实体蓝牙按钮完成添加',
              textAlign: TextAlign.center,
              style:
                  TextStyle(fontSize: 12.5, height: 1.65, color: R1Theme.sub)),
        ],
      ),
    );
  }

  Widget _itemCard(int idx) {
    final b = _items[idx];
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
      decoration: BoxDecoration(
        color: R1Theme.card,
        borderRadius: BorderRadius.circular(17),
        border: Border.all(color: R1Theme.line.withValues(alpha: 0.5)),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0F172A)
                .withValues(alpha: R1Theme.isDark ? 0.22 : 0.03),
            blurRadius: 14,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: const Color(0xFF22C3E6).withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: const Icon(Icons.keyboard_arrow_left_rounded,
                    size: 24, color: Color(0xFF13B7DE)),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(b.name.isEmpty ? '蓝牙按钮' : b.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                            color: R1Theme.main)),
                    const SizedBox(height: 2),
                    Text(BleButton.macOf(b.id),
                        style: TextStyle(
                            fontSize: 11.5,
                            color: R1Theme.sub,
                            fontFamily: 'monospace')),
                  ],
                ),
              ),
              if (b.battery != null)
                Container(
                  margin: const EdgeInsets.only(right: 2),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: R1Theme.green.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text('${b.battery}%',
                      style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: R1Theme.green)),
                ),
              IconButton(
                tooltip: '改名',
                iconSize: 18,
                onPressed: () => _rename(idx),
                icon: Icon(Icons.edit_outlined, color: R1Theme.sub),
              ),
              IconButton(
                tooltip: '删除',
                iconSize: 19,
                onPressed: () => _remove(idx),
                icon: Icon(Icons.close_rounded, color: R1Theme.sub),
              ),
            ],
          ),
          Divider(height: 14, color: R1Theme.line2),
          _actionRow('单击', b.click, () => _editAction(idx, dbClick: false),
              () => _exec(idx, dbClick: false)),
          _actionRow('双击', b.dbClick, () => _editAction(idx, dbClick: true),
              () => _exec(idx, dbClick: true)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return BlePageChrome(
      child: ListView(
        padding: const EdgeInsets.only(bottom: 28),
        children: [
          BlePageHeader(
            title: '蓝牙按钮',
            subtitle: _headerSub,
            icon: Icons.keyboard_arrow_left_rounded,
          ),
          BleStatusPill(
            connected: ble.ble.isConnected,
            text: ble.ble.isConnected ? '已连接 · 蓝牙按钮' : '未连接 · 请先连接模块',
          ),
          _addButton(),
          if (_items.isEmpty)
            _emptyCard()
          else ...[
            for (var i = 0; i < _items.length; i++) _itemCard(i),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
              child: Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: _clearAll,
                  style: TextButton.styleFrom(foregroundColor: R1Theme.danger),
                  child: const Text('清空全部蓝牙按钮'),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _actionRow(
      String label, int code, VoidCallback onEdit, VoidCallback onExec) {
    return Row(
      children: [
        SizedBox(
            width: 50,
            child: Text(label,
                style: TextStyle(fontSize: 12.5, color: R1Theme.sub))),
        Expanded(
          child: InkWell(
            borderRadius: BorderRadius.circular(7),
            onTap: onEdit,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 4),
              child: Text(
                code == 0
                    ? '无操作'
                    : (code == 249 || code == 248
                        ? '（待配置）'
                        : _actionName(code)),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main),
              ),
            ),
          ),
        ),
        IconButton(
          tooltip: '执行测试',
          iconSize: 18,
          onPressed: onExec,
          icon: const Icon(Icons.play_arrow_rounded, color: Color(0xFF22B573)),
        ),
      ],
    );
  }
}
