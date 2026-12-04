import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/data/module_catalog.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/shortcut.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// 场景开关（对齐官方 pages/scene）：
/// 同步模块 0xAB 快捷指令 → 场景（本地存储）绑定一组指令 → 开关时写入模块配置。
class ScenePage extends StatefulWidget {
  const ScenePage({super.key});

  @override
  State<ScenePage> createState() => _ScenePageState();
}

class _ScenePageState extends State<ScenePage> {
  static const String _storeKey = 'scene_rules';

  bool _connected = false;
  String _loadState = 'idle'; // idle/loading/ok/error
  String _loadMessage = '';
  List<ShortcutEntry> _moduleEntries = [];
  Uint8List? _moduleBytes;
  List<_SceneRule> _rules = [];

  // 绑定选择器
  bool _bindOpen = false;
  _SceneRule? _bindRule;
  final Set<String> _bindChecked = {}; // "btn:fun"

  @override
  void initState() {
    super.initState();
    ble.ble.connected.addListener(_onConn);
    _load();
  }

  @override
  void dispose() {
    ble.ble.connected.removeListener(_onConn);
    super.dispose();
  }

  void _onConn() {
    if (!mounted) return;
    setState(() => _connected = ble.ble.isConnected);
  }

  Future<void> _load() async {
    _onConn();
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storeKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
        if (mounted) {
          setState(() {
            _rules = list.map(_SceneRule.fromJson).toList();
          });
        }
      } catch (_) {}
    }
  }

  Future<void> _saveRules() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _storeKey, jsonEncode(_rules.map((e) => e.toJson()).toList()));
  }

  // ---- 模块 0xAB 同步（官方 requestConfig：4s 超时 + 上次数据兜底）----
  Future<bool> _requestConfig({String msg = '正在同步模块快捷指令…'}) async {
    if (!ble.ble.isConnected) {
      if (mounted) {
        setState(() {
          _loadState = 'error';
          _loadMessage = '模块未连接，无法同步快捷指令';
        });
      }
      return false;
    }
    setState(() {
      _loadState = 'loading';
      _loadMessage = msg;
    });
    final c = Completer<Uint8List>();
    final sub = ble.ble.rxFrames.listen((f) {
      if (f.type == Op.shortcutCfg && f.data.length == ShortcutCodec.configLen) {
        if (!c.isCompleted) c.complete(f.data);
      }
    });
    try {
      await ble.ble.send(Op.shortcutCfg, const [0x02]);
      final bytes = await c.future.timeout(const Duration(seconds: 4));
      final entries = ShortcutCodec.parseEntries(bytes);
      if (!mounted) return true;
      setState(() {
        _moduleBytes = bytes;
        _moduleEntries = entries;
        _loadState = entries.isEmpty ? 'ok' : 'ok';
        _loadMessage = '模块内快捷指令 ${entries.length} 条';
      });
      return true;
    } on TimeoutException {
      if (!mounted) return false;
      if (_moduleBytes != null) {
        setState(() {
          _loadState = 'ok';
          _loadMessage = '已用上次同步数据（同步超时）';
        });
        return true;
      }
      setState(() {
        _loadState = 'error';
        _loadMessage = '同步超时，请退出页面重试';
      });
      return false;
    } catch (e) {
      if (!mounted) return false;
      setState(() {
        _loadState = 'error';
        _loadMessage = '同步指令发送失败，请重试';
      });
      return false;
    } finally {
      await sub.cancel();
    }
  }

  Future<void> _writeModule(Uint8List bytes, String ack) async {
    setState(() {
      _loadState = 'loading';
      _loadMessage = '正在写入模块配置…';
    });
    try {
      await ble.ble.send(Op.shortcutCfg, bytes);
      if (!mounted) return;
      setState(() {
        _moduleBytes = bytes;
        _moduleEntries = ShortcutCodec.parseEntries(bytes);
        _loadState = 'ok';
        _loadMessage = ack;
      });
      _toast(ack);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadState = 'error';
        _loadMessage = '写入模块失败，请重试';
      });
      _toast('写入模块失败：$e');
    }
  }

  // ---- 场景操作（官方 addRule/renameRule/deleteRule/toggleRule/openBind）----
  void _addRule() {
    final id = DateTime.now().millisecondsSinceEpoch.toString();
    final rule = _SceneRule(id: id, name: '场景开关 ${_rules.length + 1}');
    setState(() => _rules.add(rule));
    unawaited(_saveRules());
    _openBind(rule);
  }

  void _renameRule(_SceneRule rule) {
    final ctrl = TextEditingController(text: rule.name);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名场景'),
        content: TextField(
          enableSuggestions: false,
          autocorrect: false,
          controller: ctrl,
          decoration: const InputDecoration(hintText: '场景名称', border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
              onPressed: () {
                final n = ctrl.text.trim();
                if (n.isNotEmpty) {
                  setState(() => rule.name = n);
                  unawaited(_saveRules());
                }
                Navigator.pop(ctx);
              },
              child: const Text('保存')),
        ],
      ),
    );
  }

  Future<void> _deleteRule(_SceneRule rule) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除场景'),
        content: Text('确定删除「${rule.name}」？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (rule.enabled && rule.shortcuts.isNotEmpty) {
      // 官方：删除前若已启用 → 先移除模块绑定
      final removed = await _disableOnModule(rule);
      if (!removed) return;
    }
    setState(() => _rules.remove(rule));
    unawaited(_saveRules());
    _toast('场景已删除');
  }

  void _toggleRule(_SceneRule rule) {
    if (!_connected) {
      _toast('模块未连接');
      return;
    }
    if (!rule.enabled) {
      if (rule.shortcuts.isEmpty) {
        _toast('请先为「${rule.name}」绑定快捷指令');
        _openBind(rule);
        return;
      }
      unawaited(_enableRule(rule));
    } else {
      unawaited(_disableRule(rule));
    }
  }

  Future<void> _enableRule(_SceneRule rule) async {
    final ok = await _requestConfig(msg: '正在读取模块快捷指令…');
    if (!ok || !mounted) return;
    final merged = _mergeEntries(_moduleEntries, rule.shortcuts);
    final bytes = ShortcutCodec.buildBytes(merged, _moduleBytes!);
    await _writeModule(bytes, '已启用「${rule.name}」');
    setState(() {
      rule.enabled = true;
      rule.cachedShortcuts = List.of(rule.shortcuts);
      rule.lastEnabledAt = DateTime.now();
    });
    unawaited(_saveRules());
  }

  Future<bool> _disableOnModule(_SceneRule rule) async {
    final ok = await _requestConfig(msg: '正在读取模块快捷指令…');
    if (!ok || !mounted) return false;
    final left = _removeEntries(_moduleEntries, rule.shortcuts);
    if (left.length == _moduleEntries.length) return true; // 模块中无此绑定
    final bytes = ShortcutCodec.buildBytes(left, _moduleBytes!);
    await _writeModule(bytes, '「${rule.name}」已删除，模块绑定已移除');
    return mounted;
  }

  Future<void> _disableRule(_SceneRule rule) async {
    final ok = await _requestConfig(msg: '正在读取模块快捷指令…');
    if (!ok || !mounted) return;
    final left = _removeEntries(_moduleEntries, rule.shortcuts);
    if (left.length == _moduleEntries.length) {
      setState(() {
        rule.enabled = false;
        rule.lastDisabledAt = DateTime.now();
      });
      unawaited(_saveRules());
      _toast('已停用「${rule.name}」');
      return;
    }
    final bytes = ShortcutCodec.buildBytes(left, _moduleBytes!);
    await _writeModule(bytes, '已停用「${rule.name}」');
    setState(() {
      rule.enabled = false;
      rule.lastDisabledAt = DateTime.now();
    });
    unawaited(_saveRules());
  }

  void _openBind(_SceneRule rule) {
    if (rule.enabled) {
      _toast('请先关闭场景开关，再调整绑定指令');
      return;
    }
    if (_moduleEntries.isEmpty) {
      _toast('正在同步模块快捷指令…');
      unawaited(_requestConfig().then((ok) {
        if (ok && mounted && _moduleEntries.isNotEmpty) _openBind(rule);
      }));
      return;
    }
    setState(() {
      _bindOpen = true;
      _bindRule = rule;
      _bindChecked
        ..clear()
        ..addAll(rule.shortcuts.map((e) => '${e.btn}:${e.fun}'));
    });
  }

  void _confirmBind() {
    final rule = _bindRule;
    if (rule == null) return;
    final sel = _moduleEntries
        .where((e) => _bindChecked.contains('${e.btn}:${e.fun}'))
        .toList();
    if (sel.isEmpty) {
      _toast('请至少选择一条快捷指令');
      return;
    }
    setState(() {
      rule.shortcuts = sel;
      rule.cachedShortcuts = List.of(sel);
      rule.enabled = false;
      rule.lastDisabledAt = DateTime.now();
      _bindOpen = false;
      _bindRule = null;
    });
    unawaited(_saveRules());
    _toast('已更新绑定 ${sel.length} 条');
  }

  // ---- 编解码（官方 C914FCA5 mergeEntries/removeEntries）----
  List<ShortcutEntry> _mergeEntries(List<ShortcutEntry> base, List<ShortcutEntry> add) {
    final out = List.of(base);
    for (final e in add) {
      if (!out.any((x) => x.btn == e.btn && x.fun == e.fun)) out.add(e);
    }
    return out;
  }

  List<ShortcutEntry> _removeEntries(List<ShortcutEntry> base, List<ShortcutEntry> rm) {
    return base
        .where((x) => !rm.any((e) => e.btn == x.btn && e.fun == x.fun))
        .toList();
  }

  String _btnName(int code) =>
      ModuleCatalog.buttonName(code) ?? 'TSL 按钮 0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}';
  String _funName(int code) =>
      ModuleCatalog.actionName(code) ?? '模块动作 0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}';

  void _toast(String msg) {
    if (!mounted) return;
    R1Toast.show(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('场景开关',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            tooltip: '重新同步',
            onPressed: _connected ? () => _requestConfig() : null,
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: '添加场景',
            onPressed: _addRule,
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_loadState != 'idle')
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: Text(_loadMessage,
                    style: TextStyle(
                        fontSize: 12,
                        color: _loadState == 'error'
                            ? Colors.redAccent
                            : _loadState == 'loading'
                                ? Colors.amber
                                : Colors.grey)),
              ),
            Expanded(
              child: _rules.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.toggle_off_outlined,
                              size: 48, color: Colors.grey),
                          const SizedBox(height: 8),
                          const Text('暂无场景，点击右上角 + 添加',
                              style: TextStyle(color: Colors.grey)),
                          const SizedBox(height: 12),
                          TextButton(
                            onPressed: () => _requestConfig(),
                            child: const Text('同步模块快捷指令'),
                          ),
                        ],
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(16),
                      itemCount: _rules.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 10),
                      itemBuilder: (_, i) => _ruleTile(_rules[i]),
                    ),
            ),
            if (_bindOpen) _bindSheet(),
          ],
        ),
      ),
    );
  }

  Widget _ruleTile(_SceneRule rule) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Switch(
              value: rule.enabled,
              onChanged: (_) => _toggleRule(rule),
              activeTrackColor: R1Theme.swon,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(rule.name,
                      style: const TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(
                    rule.shortcuts.isEmpty
                        ? '未绑定指令'
                        : '${rule.shortcuts.length} 条 · ${rule.shortcuts.map((e) => _funName(e.fun)).take(3).join('、')}${rule.shortcuts.length > 3 ? '…' : ''}',
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: '绑定指令',
              icon: const Icon(Icons.link, size: 18),
              onPressed: () => _openBind(rule),
            ),
            IconButton(
              tooltip: '重命名',
              icon: const Icon(Icons.edit_outlined, size: 18),
              onPressed: () => _renameRule(rule),
            ),
            IconButton(
              tooltip: '删除',
              icon: const Icon(Icons.delete_outline, size: 18),
              onPressed: () => _deleteRule(rule),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bindSheet() {
    final rule = _bindRule;
    return Material(
      color: Colors.black.withValues(alpha: 0.5),
      child: SafeArea(
        child: Container(
          constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.7),
          decoration: BoxDecoration(
            color: R1Theme.card,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '绑定快捷指令 · ${rule?.name ?? ''}',
                        style: const TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w600),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () =>
                          setState(() => _bindOpen = false),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _moduleEntries.length,
                  itemBuilder: (_, i) {
                    final e = _moduleEntries[i];
                    final key = '${e.btn}:${e.fun}';
                    return CheckboxListTile(
                      dense: true,
                      title: Text(
                        '${_btnName(e.btn)} → ${_funName(e.fun)}',
                        style: const TextStyle(fontSize: 13),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      value: _bindChecked.contains(key),
                      onChanged: (v) => setState(() {
                        if (v == true) {
                          _bindChecked.add(key);
                        } else {
                          _bindChecked.remove(key);
                        }
                      }),
                    );
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton(
                  onPressed: _confirmBind,
                  child: const Text('保存绑定'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SceneRule {
  final String id;
  String name;
  bool enabled;
  List<ShortcutEntry> shortcuts;
  List<ShortcutEntry> cachedShortcuts;
  DateTime? lastEnabledAt;
  DateTime? lastDisabledAt;

  _SceneRule({
    required this.id,
    required this.name,
    this.enabled = false,
    List<ShortcutEntry>? shortcuts,
    List<ShortcutEntry>? cachedShortcuts,
  })  : shortcuts = shortcuts ?? [],
        cachedShortcuts = cachedShortcuts ?? [];

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'enabled': enabled,
        'shortcuts': shortcuts
            .map((e) => {'slot': e.slot, 'btn': e.btn, 'fun': e.fun})
            .toList(),
        'cachedShortcuts': cachedShortcuts
            .map((e) => {'slot': e.slot, 'btn': e.btn, 'fun': e.fun})
            .toList(),
      };

  static _SceneRule fromJson(Map<String, dynamic> m) => _SceneRule(
        id: '${m['id'] ?? ''}',
        name: '${m['name'] ?? ''}',
        enabled: m['enabled'] == true,
        shortcuts: _entries(m['shortcuts']),
        cachedShortcuts: _entries(m['cachedShortcuts']),
      );

  static List<ShortcutEntry> _entries(dynamic raw) {
    if (raw is! List) return [];
    return raw
        .whereType<Map<String, dynamic>>()
        .map((e) => ShortcutEntry(
            int.tryParse('${e['slot']}') ?? 0,
            int.tryParse('${e['btn']}') ?? 0,
            int.tryParse('${e['fun']}') ?? 0))
        .toList();
  }
}
