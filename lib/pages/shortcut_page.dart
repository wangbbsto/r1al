import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/data/module_catalog.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/shortcut.dart';
import 'replica_kit.dart';

/// 快捷指令（0xAB 读取/写入 256B，0xBB 执行 fun 动作码）
///
/// 2026-12 改版：不再分「全部指令 / 已停用」两栏，只有一个列表，
/// 每行一个拨动开关——
///   开 = 这条在模块里（随 256B 配置体写入）
///   关 = 从模块配置体里删除，只留本机记录，再打开按原位置写回
///
/// 条目身份一律用「指令码 + 动作码」，不用槽号：写入时是紧凑排列，
/// 停用/删除后槽号会整体前移，按槽号记状态会把标记落到别的条目上。
class ShortcutPage extends StatefulWidget {
  const ShortcutPage({super.key});

  @override
  State<ShortcutPage> createState() => _ShortcutPageState();
}

class _ShortcutPageState extends State<ShortcutPage> {
  /// 模块当前配置体里的条目（启用中，按模块顺序）
  List<ShortcutEntry> _entries = [];

  /// 关掉、只存在本机的条目（模块里已经没有）
  List<ShortcutEntry> _inactive = [];

  /// 列表显示顺序（btn_fun 键）。模块只回启用中的条目，
  /// 关掉的条目要靠这张表才能停回原来的位置，而不是跳到末尾。
  List<String> _order = [];

  /// 关掉条目的标记（btn_fun 键）
  Set<String> _offKeys = <String>{};

  /// 旧版按槽号存的关闭标记，等模块配置读回来再迁移
  Set<int> _legacyOffSlots = <int>{};

  /// 读回比对期间：本次要写进去的条目
  List<ShortcutEntry>? _verifyExpect;
  Completer<bool>? _verifyDone;
  bool _applying = false;
  Uint8List _base = Uint8List(ShortcutCodec.configLen);
  String _msg = '尚未同步模块快捷指令';
  StreamSubscription? _rxSub;
  Timer? _loadTimer;

  static const _inactiveKey = 'sc_inactive_entries_v1';
  static const _offKey = 'shortcut_off_keys_v2';
  static const _offKeyLegacy = 'shortcut_off_slots';
  static const _orderKey = 'sc_display_order_v1';

  final List<_ShortcutScene> _scenes = [];

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    // 本页要读写 256B 大帧（14 个连续 notify），必须关闸门让调度器静默。
    // 注意用 beginExclusive（会等写链排空 + 静默 400ms）而不是裸 holdPage：
    // 只置标志的话，已经发出去的 0xD0[2] 回包还在路上，会和 256B 读撞。
    unawaited(ble.ble.beginExclusive('shortcut'));
    unawaited(_loadLocal());
    unawaited(_loadScenes());
    _load();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _loadTimer?.cancel();
    ble.ble.endExclusive();
    super.dispose();
  }

  // ---------------------------------------------------------------- 基础

  String _entryKey(ShortcutEntry e) => '${e.btn}_${e.fun}';

  bool _isEnabled(ShortcutEntry e) => !_offKeys.contains(_entryKey(e));

  bool _isEnabledByKey(String key) => !_offKeys.contains(key);

  String _btnName(int code) =>
      ModuleCatalog.buttonName(code) ??
      'TSL 按钮 0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}';
  String _funName(int code) =>
      ModuleCatalog.actionName(code) ??
      '模块动作 0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}';

  /// 显示列表：启用中的 + 关掉的，按 [_order] 排；
  /// 不在顺序表里的（新条目）追加到末尾。
  List<ShortcutEntry> get _rows {
    final map = <String, ShortcutEntry>{};
    for (final e in _entries) {
      map[_entryKey(e)] = e;
    }
    for (final e in _inactive) {
      map.putIfAbsent(_entryKey(e), () => e);
    }
    final out = <ShortcutEntry>[];
    final used = <String>{};
    for (final k in _order) {
      final e = map[k];
      if (e != null && used.add(k)) out.add(e);
    }
    for (final e in _entries) {
      final k = _entryKey(e);
      if (used.add(k)) out.add(e);
    }
    for (final e in _inactive) {
      final k = _entryKey(e);
      if (used.add(k)) out.add(e);
    }
    return out;
  }

  // ---------------------------------------------------------------- 收包

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type != Op.shortcutCfg || f.data.length != ShortcutCodec.configLen) {
      return;
    }
    _loadTimer?.cancel();
    if (!mounted) return;
    final got = ShortcutCodec.parseEntries(Uint8List.fromList(f.data));
    final expect = _verifyExpect;
    setState(() {
      _base = Uint8List.fromList(f.data);
      if (expect != null) {
        // 写模块后的回读：逐条比对 btn/fun
        final same = got.length == expect.length &&
            List.generate(got.length, (i) => i).every((i) =>
                got[i].btn == expect[i].btn && got[i].fun == expect[i].fun);
        _msg = same
            ? '已同步 ${got.length} 条快捷指令（已回读校验）'
            : '保存结果不一致，请点刷新核对';
        if (!(_verifyDone?.isCompleted ?? true)) {
          _verifyDone!.complete(same);
        }
        _verifyExpect = null;
        _verifyDone = null;
        _applying = false;
        if (same) _entries = got;
      } else if (!_applying) {
        // 空闲同步：以模块为准
        _entries = got;
        // 模块里又出现的条目，说明在别处被重新启用了：本机关闭记录作废
        _inactive.removeWhere(
            (x) => got.any((g) => g.btn == x.btn && g.fun == x.fun));
        _offKeys.removeWhere((k) => got.any((g) => '${g.btn}_${g.fun}' == k));
        _msg = got.isEmpty ? '模块未配置快捷指令' : '已加载 ${got.length} 条快捷指令';
      }
      // 顺序表补新出现的条目
      for (final e in got) {
        final k = _entryKey(e);
        if (!_order.contains(k)) _order.add(k);
      }
    });
    unawaited(_persistLocal());
    unawaited(_migrateLegacyOffSlots());
  }

  // ---------------------------------------------------------------- 读写

  Future<void> _loadImpl() async {
    if (!ble.ble.isConnected) {
      setState(() => _msg = '未连接蓝牙');
      return;
    }
    setState(() => _msg = '正在同步模块中的快捷指令配置…');
    _loadTimer?.cancel();
    _loadTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) {
        setState(() {
          _msg = '未收到 256 字节配置回包，请确认蓝牙密码已通过且模块在线';
        });
      }
    });
    try {
      await ble.ble.send(Op.shortcutCfg, const [0x02]);
    } catch (e) {
      _loadTimer?.cancel();
      if (mounted) setState(() => _msg = '同步快捷指令失败：$e');
    }
  }

  /// 从模块读取 256B 配置。
  ///
  /// ⚠️ 这里绝不能置 `_applying = true`：`_onFrame` 里「用回包更新列表」
  /// 走的是 `else if (!_applying)` 分支，置了 true 就等于把回包丢掉；
  /// 而且读路径没有任何地方能把它复位，于是「一进页面就永远读不到模块
  /// 已配置的快捷指令」，6 秒后还报「未收到 256 字节配置回包」——包其实
  /// 收到了，是被这个状态位挡掉的。
  Future<void> _load() async {
    // 等闸门真正关上（写链排空 + 静默）再发 256B 读命令
    await Future<void>.delayed(const Duration(milliseconds: 450));
    if (!mounted) return;
    await _loadImpl();
  }

  /// 写 256B 并回读校验。
  ///
  /// 事务式：只有回读一致才提交 [_entries] / [_base]；失败保持原样，
  /// 避免「本地显示改了、模块里没写进去」这种假成功（旧版失败也提交，
  /// 关掉最后一条时会连本机记录一起清空）。
  Future<bool> _commit(List<ShortcutEntry> active, {String? okMsg}) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return false;
    }
    final expect = <ShortcutEntry>[];
    for (final e in active) {
      expect.add(ShortcutEntry(expect.length, e.btn, e.fun));
    }
    final bytes = ShortcutCodec.buildBytes(expect, _base);
    final prevEntries = List<ShortcutEntry>.from(_entries);
    final prevBase = Uint8List.fromList(_base);
    _verifyExpect = expect;
    _verifyDone = Completer<bool>();
    _applying = true;
    try {
      await ble.ble.send(Op.shortcutCfg, bytes);
      // 回读：模块收到写命令后会推一次 256B；兼容旧固件时主动再拉一次
      await ble.ble.send(Op.shortcutCfg, const [0x02]);
      final ok = await (_verifyDone?.future ?? Future<bool>.value(false))
          .timeout(const Duration(seconds: 6), onTimeout: () => false);
      if (mounted) {
        setState(() {
          if (ok) {
            _base = Uint8List.fromList(bytes);
            _entries = expect;
            _msg = okMsg ?? '已保存 ${expect.length} 条快捷指令（已回读校验）';
          } else {
            _base = prevBase;
            _entries = prevEntries;
            _msg = '模块未确认写入，请点刷新核对';
          }
        });
      }
      return ok;
    } catch (e) {
      _verifyExpect = null;
      _verifyDone = null;
      _applying = false;
      if (mounted) setState(() => _entries = prevEntries);
      _toast('写入失败：$e');
      return false;
    }
  }

  // ---------------------------------------------------------------- 增

  Future<void> _add() async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (_rows.length >= ShortcutCodec.maxSlots) {
      _toast('快捷指令超过 ${ShortcutCodec.maxSlots} 条上限');
      return;
    }
    var btn = 0;
    var fun = 0;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx2, setLocal) {
          final ready = btn != 0 && fun != 0;
          return AlertDialog(
            title: const Text('新增快捷指令'),
            content: Column(mainAxisSize: MainAxisSize.min, children: [
              RvField(
                label: '指令',
                value: btn == 0 ? '请选择按钮/事件' : _btnName(btn),
                hint: '请选择按钮/事件',
                onTap: () async {
                  final c = await _pickCode(
                      ModuleCatalog.buttonGroups, '选择按钮/事件');
                  if (c != null && ctx2.mounted) setLocal(() => btn = c);
                },
              ),
              const SizedBox(height: 10),
              RvField(
                label: '动作',
                value: fun == 0 ? '请选择动作' : _funName(fun),
                hint: '请选择动作',
                accent: Rv.green,
                onTap: () async {
                  final c =
                      await _pickCode(ModuleCatalog.actionGroups, '选择动作');
                  if (c != null && ctx2.mounted) setLocal(() => fun = c);
                },
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  ready ? '指令与动作已齐，点「添加」写入模块' : '指令和动作都选好才能写入模块',
                  style: TextStyle(fontSize: 11, color: Rv.sub),
                ),
              ),
            ]),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('取消')),
              FilledButton(
                onPressed: ready
                    ? () {
                        final owner = _ownerOf(btn, fun);
                        if (owner != null) {
                          _toast('已被「$owner」占用，请先关闭那条再新增');
                          return;
                        }
                        Navigator.pop(ctx, true);
                      }
                    : null,
                child: const Text('添加'),
              ),
            ],
          );
        },
      ),
    );
    if (ok != true || !mounted) return;

    final created = ShortcutEntry(0, btn, fun);
    final written = await _commit([..._entries, created],
        okMsg: '已新增并写入模块（已回读校验）');
    if (!written || !mounted) return;
    setState(() {
      final k = _entryKey(created);
      if (!_order.contains(k)) _order.add(k);
    });
    await _persistLocal();
  }

  // ---------------------------------------------------------------- 改

  Future<void> _edit(ShortcutEntry e, {required bool btn}) async {
    final code = await _pickCode(
        btn ? ModuleCatalog.buttonGroups : ModuleCatalog.actionGroups,
        btn ? '选择按钮/事件' : '选择动作');
    if (code == null || !mounted) return;
    final nb = btn ? code : e.btn;
    final nf = btn ? e.fun : code;
    if (nb == e.btn && nf == e.fun) return;
    final owner = _ownerOf(nb, nf, except: e);
    if (owner != null) {
      _toast('已被「$owner」占用，请先关闭那条再调整');
      return;
    }
    final oldKey = _entryKey(e);
    final newKey = '${nb}_$nf';

    // 启用中的条目：改完立刻重写整块配置
    if (_isEnabled(e)) {
      if (!ble.ble.isConnected) {
        _toast('先连接蓝牙');
        return;
      }
      final rows = <ShortcutEntry>[];
      for (final r in _rows) {
        if (_entryKey(r) == oldKey) {
          rows.add(ShortcutEntry(r.slot, nb, nf));
        } else if (_isEnabled(r)) {
          rows.add(r);
        }
      }
      final written = await _commit(rows, okMsg: '已修改并写入模块（已回读校验）');
      if (!written || !mounted) return;
    }

    setState(() {
      if (_offKeys.remove(oldKey)) _offKeys.add(newKey);
      for (var i = 0; i < _inactive.length; i++) {
        if (_entryKey(_inactive[i]) == oldKey) {
          _inactive[i] = ShortcutEntry(_inactive[i].slot, nb, nf);
        }
      }
      final idx = _order.indexOf(oldKey);
      if (idx >= 0) {
        _order[idx] = newKey;
      } else if (!_order.contains(newKey)) {
        _order.add(newKey);
      }
      _msg = _isEnabledByKey(newKey) ? '已修改' : '已修改（仅存本机，未写入模块）';
    });
    await _persistLocal();
  }

  // ---------------------------------------------------------------- 删

  Future<void> _remove(ShortcutEntry e) async {
    final key = _entryKey(e);
    if (_isEnabled(e)) {
      if (!ble.ble.isConnected) {
        _toast('先连接蓝牙');
        return;
      }
      final rest = <ShortcutEntry>[
        for (final r in _rows)
          if (_entryKey(r) != key && _isEnabled(r)) r
      ];
      final written = await _commit(rest, okMsg: '已删除并写回模块（已回读校验）');
      if (!written || !mounted) return;
    }
    setState(() {
      _inactive.removeWhere((x) => _entryKey(x) == key);
      _offKeys.remove(key);
      _order.remove(key);
      _msg = '已删除';
    });
    await _persistLocal();
  }

  Future<void> _clearAll() async {
    final rows = _rows;
    if (rows.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空全部指令？'),
        content: Text('将清空 ${rows.length} 条快捷指令：'
            '${_entries.length} 条在模块里的会从模块移除，'
            '${_inactive.length} 条只存本机的会一起删掉。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child:
                  const Text('清空', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final written = await _commit(const [], okMsg: '已清空模块快捷指令（已回读校验）');
    if (!written || !mounted) return;
    setState(() {
      _entries = [];
      _inactive = [];
      _offKeys.clear();
      _order.clear();
      _msg = '已清空全部快捷指令';
    });
    await _persistLocal();
  }

  // ---------------------------------------------------------------- 开关

  /// 拨动开关：开 = 写入模块，关 = 从模块移除并留本机。
  /// 先算好目标配置体再提交，成功后只改「这一条」的状态，
  /// 失败整体不动，不会牵连别的条目。
  Future<void> _setEnabled(ShortcutEntry e, bool on) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final key = _entryKey(e);
    if (_isEnabled(e) == on) return;

    final target = <ShortcutEntry>[];
    for (final r in _rows) {
      final k = _entryKey(r);
      if (k == key) {
        if (on) target.add(r);
      } else if (_isEnabled(r)) {
        target.add(r);
      }
    }

    setState(() => _msg = on ? '正在启用并写入模块…' : '正在从模块删除…');
    final written = await _commit(target,
        okMsg: on ? '已启用并写入模块（已回读校验）' : '已关闭并从模块删除（已回读校验）');
    if (!mounted) return;
    if (!written) {
      setState(() => _msg = '模块未确认，请点刷新核对');
      return;
    }

    setState(() {
      if (on) {
        _offKeys.remove(key);
        _inactive.removeWhere((x) => _entryKey(x) == key);
        if (!_order.contains(key)) _order.add(key);
      } else {
        _offKeys.add(key);
        if (!_inactive.any((x) => _entryKey(x) == key)) {
          _inactive.add(ShortcutEntry(target.length, e.btn, e.fun));
        }
        _msg = '已关闭：模块里已移除，本机仍保留这条';
      }
    });
    await _persistLocal();
  }

  // ---------------------------------------------------------------- 执行

  /// 执行测试：官方 executeAction 发 **fun 动作码**（0xBB + fun），
  /// 不是槽号——发槽号会被模块当作动作码解释，可能"无动作"或误触发
  /// 恰为有效码的座椅记忆等动作（v1.44 修复）。
  Future<void> _exec(ShortcutEntry e) async {
    if (!_isEnabled(e)) {
      _toast('这条已关闭，打开开关写回模块后再执行');
      return;
    }
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (e.fun == 0) {
      _toast('这条没有动作码（fun=0）');
      return;
    }
    try {
      await ble.ble.send(Op.shortcutTest, [e.fun & 0xFF]);
      _toast('已发送快捷指令动作 ${_funName(e.fun)}（码 ${e.fun}）');
    } catch (e2) {
      _toast('发送失败：$e2');
    }
  }

  // ---------------------------------------------------------------- 本地存储

  Future<void> _loadLocal() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_offKey);
    if (raw != null && raw.isNotEmpty) {
      _offKeys
        ..clear()
        ..addAll(raw.split('|').where((e) => e.isNotEmpty));
    }
    final order = prefs.getString(_orderKey);
    if (order != null && order.isNotEmpty) {
      _order = order.split('|').where((e) => e.isNotEmpty).toList();
    }
    final legacy = prefs.getString(_offKeyLegacy);
    if (legacy != null && legacy.isNotEmpty) {
      _legacyOffSlots = legacy
          .split(',')
          .where((e) => e.isNotEmpty)
          .map(int.tryParse)
          .whereType<int>()
          .toSet();
    }
    // 关掉的条目本体（指令码+动作码）必须落盘：只记槽号的话，
    // 重启 App 后模块里已经没有这条，本地就永远恢复不了。
    final saved = prefs.getString(_inactiveKey);
    if (saved != null && saved.isNotEmpty) {
      try {
        final list = jsonDecode(saved) as List;
        _inactive = [
          for (final e in list)
            ShortcutEntry((e as Map)['slot'] as int? ?? 0,
                e['btn'] as int? ?? 0, e['fun'] as int? ?? 0)
        ];
      } catch (_) {}
    }
    if (mounted) setState(() {});
  }

  Future<void> _persistLocal() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _inactiveKey,
        jsonEncode([
          for (final e in _inactive)
            {'slot': e.slot, 'btn': e.btn, 'fun': e.fun}
        ]));
    await prefs.setString(_offKey, _offKeys.join('|'));
    await prefs.setString(_orderKey, _order.join('|'));
  }

  /// 旧版槽号标记 → btn_fun 键。必须在条目读回来之后调用，且只迁一次。
  Future<void> _migrateLegacyOffSlots() async {
    if (_legacyOffSlots.isEmpty || _entries.isEmpty) return;
    final migrated = <String>{..._offKeys};
    for (final e in _entries) {
      if (_legacyOffSlots.contains(e.slot)) migrated.add(_entryKey(e));
    }
    _legacyOffSlots = <int>{};
    if (mounted) {
      setState(() => _offKeys
        ..clear()
        ..addAll(migrated));
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_offKey, _offKeys.join('|'));
    await prefs.remove(_offKeyLegacy);
  }

  // ---------------------------------------------------------------- 场景占用

  Future<void> _loadScenes() async {
    final raw =
        (await SharedPreferences.getInstance()).getString('scene_rules');
    if (raw == null || raw.isEmpty) return;
    final list = <_ShortcutScene>[];
    try {
      for (final item in jsonDecode(raw) as List) {
        final m = item as Map<String, dynamic>;
        final rows = <ShortcutEntry>[];
        for (final r in (m['shortcuts'] as List? ?? const [])) {
          final rm = r as Map<String, dynamic>;
          rows.add(ShortcutEntry(
            (rm['slot'] as num?)?.toInt() ?? 0,
            (rm['btn'] as num?)?.toInt() ?? 0,
            (rm['fun'] as num?)?.toInt() ?? 0,
          ));
        }
        list.add(_ShortcutScene(
          id: '${m['id']}',
          name: '${m['name']}',
          enabled: m['enabled'] == true,
          shortcuts: rows,
        ));
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() => _scenes
      ..clear()
      ..addAll(list));
  }

  /// 官方 buildSelectorEntries：一条指令只能被一个地方占用。
  /// 返回占用者（场景名或「快捷指令」），null 表示可绑定。
  /// 比较一律按「指令+动作」，不比槽号：写入会紧凑重排，槽号会认错行。
  String? _ownerOf(int btn, int fun, {ShortcutEntry? except}) {
    bool isSelf(ShortcutEntry x) =>
        except != null && x.btn == except.btn && x.fun == except.fun;

    for (final sc in _scenes) {
      for (final e in sc.shortcuts) {
        if (e.btn != btn || e.fun != fun) continue;
        if (isSelf(e)) continue;
        return sc.enabled ? sc.name : null;
      }
    }
    for (final e in _entries) {
      if (e.btn == btn && e.fun == fun && !isSelf(e)) return '快捷指令';
    }
    // 关掉的条目同样占着这条指令，不检查就会造出两条一样的规则
    for (final e in _inactive) {
      if (e.btn == btn && e.fun == fun && !isSelf(e)) return '已关闭的快捷指令';
    }
    return null;
  }

  // ---------------------------------------------------------------- 选择器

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

  void _toast(String msg) {
    R1Toast.show(context, msg);
  }

  // ---------------------------------------------------------------- UI

  Widget _buildReplica(BuildContext context) {
    final rows = _rows;
    return Scaffold(
      backgroundColor: Rv.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: RvHeader(
              title: '快捷指令设置',
              onBack: () => Navigator.maybePop(context),
              // 增删改与开关都会自动写回模块，这里只保留「刷新」
              actions: [
                RvIconBtn(Icons.refresh, onTap: _load, tooltip: '重新读取模块'),
              ],
            ),
          ),
          Expanded(
            child: rows.isEmpty
                ? RvEmpty(
                    icon: Icons.bolt_outlined,
                    text: '暂无快捷指令',
                    action: '从模块重新同步',
                    onAction: _load,
                  )
                : ListView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    children: [
                      RvNote('开关打开 = 已写入模块；关闭 = 从模块移除、这条只留本机，'
                          '再打开会按原位置写回去'),
                      const SizedBox(height: 8),
                      ...List.generate(
                          rows.length, (i) => _rvRuleCard(rows[i], i)),
                    ],
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Column(children: [
              RvPrimaryBtn('新增快捷指令', icon: Icons.add, onTap: _add),
              const SizedBox(height: 8),
              RvSoftBtn('清空全部指令',
                  icon: Icons.delete_outline,
                  danger: true,
                  enabled: rows.isNotEmpty,
                  onTap: _clearAll),
              if (_msg.isNotEmpty) ...[
                const SizedBox(height: 6),
                RvNote(_msg),
              ],
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _rvRuleCard(ShortcutEntry e, int i) {
    final on = _isEnabled(e);
    final body = RvCard(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      child: Column(children: [
        Row(children: [
          RvTag('规则 ${i + 1}'),
          if (!on) ...[
            const SizedBox(width: 6),
            RvTag('仅存本机', color: Rv.sub),
          ],
          const Spacer(),
          RvSwitch(value: on, onChanged: (v) => _setEnabled(e, v)),
        ]),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(
            child: RvField(
              label: '指令',
              value: _btnName(e.btn),
              onTap: () => _edit(e, btn: true),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Icon(Icons.arrow_forward, size: 16, color: Rv.line),
          ),
          Expanded(
            child: RvField(
              label: '动作',
              value: _funName(e.fun),
              accent: Rv.green,
              onTap: () => _edit(e, btn: false),
            ),
          ),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          RvMiniBtn('执行',
              icon: Icons.play_arrow_rounded, onTap: () => _exec(e)),
          const SizedBox(width: 8),
          RvMiniBtn('删除',
              icon: Icons.delete_outline,
              color: Rv.danger,
              onTap: () => _remove(e)),
          const Spacer(),
          Text(on ? '在模块中' : '未写入模块',
              style: TextStyle(fontSize: 11, color: Rv.sub)),
        ]),
      ]),
    );
    return Opacity(opacity: on ? 1 : 0.62, child: body);
  }

  @override
  Widget build(BuildContext context) => _buildReplica(context);
}

/// 场景：一组快捷指令的批量开关（数据仍读原 scene_rules，场景页保留管理能力）
class _ShortcutScene {
  final String id;
  final String name;
  bool enabled;
  final List<ShortcutEntry> shortcuts;

  _ShortcutScene({
    required this.id,
    required this.name,
    required this.enabled,
    required this.shortcuts,
  });
}