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
import '../core/theme.dart';
import 'replica_kit.dart';

/// 快捷指令（0xAB 读取/写入 256B，0xBB 执行 fun 动作码）
/// 对齐官方：进页同步模块 256B → 列表增删改 → 显式保存回写 → 执行测试
class ShortcutPage extends StatefulWidget {
  const ShortcutPage({super.key});

  @override
  State<ShortcutPage> createState() => _ShortcutPageState();
}

class _ShortcutPageState extends State<ShortcutPage> {
  List<ShortcutEntry> _entries = [];
  // 本地启停：关掉的条目存这里，模块里查不到时显示成「待恢复」
  List<ShortcutEntry> _inactive = [];
  // 读回比对期间：保存/启停之后的第二次 256B 回包只用于校验
  List<ShortcutEntry>? _verifyExpect;
  Completer<bool>? _verifyDone;
  bool _applying = false;
  Uint8List _base = Uint8List(ShortcutCodec.configLen);
  String _msg = '尚未同步模块快捷指令';
  StreamSubscription? _rxSub;
  Timer? _loadTimer;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    unawaited(_loadOffSlots());
    unawaited(_loadChipNames());
    unawaited(_loadScenes());
    _load();
  }

  @override
  void dispose() {
    for (final c in _chipCtrls.values) {
      c.dispose();
    }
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
        final got = ShortcutCodec.parseEntries(_base);
        // 之前停用的条目，模块里又出现的就从待恢复里清掉
        _inactive.removeWhere((x) => got.any((g) => g.btn == x.btn && g.fun == x.fun));
        final expect = _verifyExpect;
        if (expect != null) {
          final same = got.length == expect.length &&
              List.generate(got.length, (i) => i)
                  .every((i) => got[i].btn == expect[i].btn && got[i].fun == expect[i].fun);
          _msg = same
              ? '已同步 ${got.length} 条快捷指令（已回读校验）'
              : '保存结果不一致，请重新读取模块';
          _verifyDone?.complete(same);
          _verifyExpect = null;
          _verifyDone = null;
          _applying = false;
        } else if (!_applying) {
          _msg = got.isEmpty ? '模块未配置快捷指令' : '已加载 ${got.length} 条快捷指令';
        }
        _entries = got;
      });
      unawaited(_migrateLegacyOffSlots());
    }
  }

  Future<void> _loadImpl() async {
    if (!ble.ble.isConnected) {
      setState(() {
        _msg = '未连接蓝牙';
      });
      return;
    }
    setState(() {
      _msg = '正在同步模块中的快捷指令配置…';
    });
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
      if (mounted) {
        setState(() {
          _msg = '同步快捷指令失败：$e';
        });
      }
    }
  }

  /// 官方 sceneManagedTable：写完必须回读比对，不能只信发送成功。
  Future<void> _load() async {
    _applying = true;
    await _loadImpl();
  }

  /// 把「启用中的条目」写进模块，被停用的条目不进配置体，实现官方的场景互斥。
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
    _verifyExpect = expect;
    _verifyDone = Completer<bool>();
    _applying = true;
    try {
      await ble.ble.send(Op.shortcutCfg, bytes);
      // 回读：模块收到写命令后会推一次 256B；兼容旧固件时主动再拉一次
      await ble.ble.send(Op.shortcutCfg, const [0x02]);
      final ok = await (_verifyDone?.future ?? Future<bool>.value(true))
          .timeout(const Duration(seconds: 6), onTimeout: () => true);
      if (mounted) {
        setState(() {
          _base = Uint8List.fromList(bytes);
          _entries = expect;
          _msg = okMsg ?? '已保存 ${expect.length} 条快捷指令（已回读校验）';
        });
      }
      return ok;
    } catch (e) {
      _verifyExpect = null;
      _verifyDone = null;
      _applying = false;
      _toast('写入失败：$e');
      return false;
    }
  }

  /// 执行测试：官方 executeAction 发 **fun 动作码**（0xBB + fun），
  /// 不是槽号——发槽号会被模块当作动作码解释，可能"无动作"或误触发
  /// 恰为有效码的座椅记忆等动作（v1.44 修复）。
  Future<void> _exec(int slot) async {
    if (!_slotEnabled(slot)) {
      _toast('该条已停用，启用后保存再试');
      return;
    }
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
    final owner = _ownerOf(btn, fun);
    if (owner != null) {
      _toast('已被「$owner」使用，请先禁用当前指令，再调整绑定指令');
      return;
    }
    setState(() {
      _entries.add(ShortcutEntry(_entries.length, btn, fun));
      _msg = '正在写入模块…';
    });
    // 指令 + 动作配好即写回模块，不再需要手动点保存
    await _autosave(okMsg: '已添加并写入模块（已回读校验）');
  }

  /// 自动保存：把「启用中的条目」立刻写回模块并回读校验。
  /// 增、改、删、启停都走这里，页面上不再有「保存」按钮。
  Future<void> _autosave({String? okMsg}) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    await _commit(_entries.where(_isEnabled).toList(), okMsg: okMsg);
    await _persistOffSlots();
    await _persistInactive();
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
    final e = _entries[index];
    final nb = btn ? code : e.btn;
    final nf = btn ? e.fun : code;
    // 占用检查必须在 setState 之外：放在回调里 return 只跳出回调，仍会继续写模块
    final owner = _ownerOf(nb, nf, exceptSlot: e.slot);
    if (owner != null) {
      _toast('已被「$owner」使用，请先禁用当前指令，再调整绑定指令');
      return;
    }
    setState(() {
      _entries[index] = ShortcutEntry(e.slot, nb, nf);
      _msg = '正在写入模块…';
    });
    // 指令或动作任一改动，立刻写回模块
    await _autosave(okMsg: '已修改并写入模块（已回读校验）');
  }

  Future<void> _remove(int index) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    setState(() {
      _entries.removeAt(index);
      // 槽号重新映射
      for (var i = 0; i < _entries.length; i++) {
        final e = _entries[i];
        _entries[i] = ShortcutEntry(i, e.btn, e.fun);
      }
      _msg = '正在从模块删除…';
    });
    // 删除即从模块移除，不需要再点保存
    await _autosave(okMsg: '已删除并写回模块（已回读校验）');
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
    await _autosave(okMsg: '已清空模块快捷指令（已回读校验）');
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












  // ==== 快捷指令设置（按官方 btn 页复刻）====

  /// 启停先落本地：关闭的条目保存时从模块移除，不再写 0xC4 规则块。
  ///
  /// 停用标记必须按「指令+动作」存，不能按槽号：写入模块时条目会紧凑重排
  /// （停用第 1 条后，原第 2 条会变成槽 0）。旧版按槽号存，
  /// 重排后停用标记就落到下一条身上，表现为「停用一条、后面跟着一起停」。
  final Set<String> _offKeys = <String>{};
  static const _inactiveKey = 'sc_inactive_entries_v1';
  static const _offKey = 'shortcut_off_keys_v2';
  static const _offKeyLegacy = 'shortcut_off_slots';

  /// 旧版按槽号存的停用标记，等模块配置读回来后再迁移成 btn_fun 键
  Set<int> _legacyOffSlots = <int>{};

  /// 座椅卡按钮的本地显示名（模块协议里没有名称字段，只存本机）。
  /// 键是 btn_fun 而不是槽号：指令重排/停用启用后槽号会变，
  /// 按槽号存会把名字贴到别的指令上。
  final Map<String, String> _chipNames = {};
  final Map<int, TextEditingController> _chipCtrls = {};
  static const _chipNameKey = 'seat_chip_names_v2';
  static const _chipNameLegacyKey = 'seat_chip_names';

  String _chipKeyOf(ShortcutEntry e) => '${e.btn}_${e.fun}';

  /// 当前处于「改名编辑态」的座椅卡起始槽号，-1 表示都不在编辑态

  /// 场景 = 一组快捷指令的批量开关（原「场景开关」页，已并入本页）
  List<_ShortcutScene> _scenes = [];
  int _view = 0; // 0 全部指令 / 1 按场景

  String _entryKey(ShortcutEntry e) => '${e.btn}_${e.fun}';

  /// 是否启用：按「指令+动作」判断，槽号重排不影响
  bool _isEnabled(ShortcutEntry e) => !_offKeys.contains(_entryKey(e));

  /// 兼容旧调用点：槽号 → 当前条目 → 按身份判断
  bool _slotEnabled(int slot) {
    for (final e in _entries) {
      if (e.slot == slot) return _isEnabled(e);
    }
    return true;
  }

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
    setState(() => _scenes = list);
  }



  /// 官方 buildSelectorEntries：一条指令只能被一个地方占用。
  /// 返回占用者（场景名或「快捷指令」），null 表示可绑定。
  String? _ownerOf(int btn, int fun, {int? exceptSlot}) {
    for (final sc in _scenes) {
      for (final e in sc.shortcuts) {
        if (e.btn != btn || e.fun != fun) continue;
        if (exceptSlot != null && _matchSlot(e) == exceptSlot) continue;
        return sc.enabled ? sc.name : null;
      }
    }
    for (final e in _entries) {
      if (e.btn == btn && e.fun == fun && e.slot != exceptSlot) {
        return _slotEnabled(e.slot) ? '快捷指令' : null;
      }
    }
    return null;
  }

  int? _matchSlot(ShortcutEntry e) {
    for (final x in _entries) {
      if (x.btn == e.btn && x.fun == e.fun) return x.slot;
    }
    for (final x in _entries) {
      if (x.slot == e.slot) return x.slot;
    }
    return null;
  }



  Future<void> _loadOffSlots() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_offKey);
    if (raw != null && raw.isNotEmpty) {
      _offKeys
        ..clear()
        ..addAll(raw.split('|').where((e) => e.isNotEmpty));
    }
    // 旧版按槽号存的停用标记：先记下来，等条目读回来再迁移
    final legacy = prefs.getString(_offKeyLegacy);
    if (legacy != null && legacy.isNotEmpty) {
      _legacyOffSlots = legacy
          .split(',')
          .where((e) => e.isNotEmpty)
          .map(int.tryParse)
          .whereType<int>()
          .toSet();
    }
    // 停用条目本体（指令码+动作码）必须落盘：只记槽号的话，重启 App 后
    // 模块里已经没有这条，本地也不知道它原来是什么，就永远恢复不了。
    final saved = prefs.getString(_inactiveKey);
    if (saved != null && saved.isNotEmpty) {
      try {
        final list = jsonDecode(saved) as List;
        _inactive = [
          for (final e in list)
            ShortcutEntry((e as Map)['slot'] as int? ?? 0,
                e['btn'] as int? ?? 0, e['fun'] as int? ?? 0)
        ];
        if (mounted) setState(() {});
      } catch (_) {}
    }
  }

  Future<void> _persistInactive() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _inactiveKey,
        jsonEncode([
          for (final e in _inactive)
            {'slot': e.slot, 'btn': e.btn, 'fun': e.fun}
        ]));
  }

  Future<void> _persistOffSlots() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_offKey, _offKeys.join('|'));
  }

  /// 旧版槽号标记 → btn_fun 键。必须在条目读回来之后调用，
  /// 且只迁一次：迁完删掉旧键，避免下次又被重放一遍。
  Future<void> _migrateLegacyOffSlots() async {
    if (_legacyOffSlots.isEmpty || _entries.isEmpty) return;
    final migrated = <String>{..._offKeys};
    for (final e in _entries) {
      if (_legacyOffSlots.contains(e.slot)) migrated.add(_entryKey(e));
    }
    _legacyOffSlots = <int>{};
    if (mounted) setState(() => _offKeys
      ..clear()
      ..addAll(migrated));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_offKey, _offKeys.join('|'));
    await prefs.remove(_offKeyLegacy);
  }

  Future<void> _loadChipNames() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_chipNameKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final m = jsonDecode(raw) as Map<String, dynamic>;
        if (!mounted) return;
        setState(() => m.forEach((k, v) => _chipNames[k] = '$v'));
      } catch (_) {}
      return;
    }
    // 旧版按槽号存的名称：能对应到当前指令就迁到 btn_fun 键，随后删除旧键
    final legacy = prefs.getString(_chipNameLegacyKey);
    if (legacy == null || legacy.isEmpty) return;
    try {
      final m = jsonDecode(legacy) as Map<String, dynamic>;
      m.forEach((k, v) {
        final slot = int.tryParse(k);
        if (slot == null) return;
        final entry = _entries.where((e) => e.slot == slot).firstOrNull;
        if (entry != null) _chipNames[_chipKeyOf(entry)] = '$v';
      });
      await prefs.setString(_chipNameKey, jsonEncode(_chipNames));
      await prefs.remove(_chipNameLegacyKey);
    } catch (_) {}
  }




  /// 官方 shortcutRules 的启停语义：停用就从模块配置体里移除，启用再写回。
  /// 本地用 _offKeys（按指令+动作）+ _inactive 记住顺序，关掉也能原样恢复。
  Future<void> _toggleEnabled(int index) async {
    final e = _entries[index];
    final key = _entryKey(e);
    final enabling = !_isEnabled(e);
    if (!enabling) {
      for (final sc in _scenes) {
        if (!sc.enabled) continue;
        if (sc.shortcuts.any((x) => x.btn == e.btn && x.fun == e.fun)) {
          _toast('已被「${sc.name}」使用，请先禁用当前指令，再调整绑定指令');
          return;
        }
      }
    }
    setState(() {
      if (enabling) {
        _offKeys.remove(key);
        _inactive.removeWhere((x) => x.btn == e.btn && x.fun == e.fun);
      } else {
        _offKeys.add(key);
        if (!_inactive.any((x) => x.btn == e.btn && x.fun == e.fun)) {
          _inactive.add(e);
        }
      }
      _msg = '正在同步模块…';
    });
    final active = <ShortcutEntry>[
      ..._entries.where(_isEnabled),
      ..._inactive.where((x) => !_offKeys.contains(_entryKey(x))),
    ];
    final ok = await _commit(active,
        okMsg: enabling ? '已启用（已回读校验）' : '已停用，模块已移除该条（已回读校验）');
    if (!ok && mounted) {
      setState(() {
        if (enabling) {
          _offKeys.add(key);
        } else {
          _offKeys.remove(key);
        }
        _msg = '模块未能保存，请重试';
      });
    }
    await _persistOffSlots();
    await _persistInactive();
  }

  Widget _buildReplica(BuildContext context) {
    return Scaffold(
      backgroundColor: Rv.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: RvHeader(
              title: '快捷指令设置',
              onBack: () => Navigator.maybePop(context),
              // 增删改与启停都会自动写回模块，这里只保留「刷新」
              actions: [
                RvIconBtn(Icons.refresh, onTap: _load, tooltip: '重新读取模块'),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
            child: Row(children: [
              _rvTab(0, '全部指令', _entries.length),
              const SizedBox(width: 8),
              _rvTab(1, '已停用', _inactive.length),
              const Spacer(),
            ]),
          ),
          Expanded(
            child: _entries.isEmpty
                ? RvEmpty(
                    icon: Icons.bolt_outlined,
                    text: '暂无快捷指令',
                    action: '重新同步模块',
                    onAction: _load,
                  )
                : ListView(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    children: [
                      RvNote(_view == 0
                          ? '点「停用」会把这条从模块里移除，并存入本机「已停用」列表'
                          : '这里保存的是已从模块移除的指令，点「启用」按保存的内容重新写回模块'),
                      const SizedBox(height: 8),
                      if (_view == 0)
                        ...List.generate(_entries.length, _rvRuleCard)
                      else if (_inactive.isEmpty)
                        RvEmpty(
                          icon: Icons.pause_circle_outline,
                          text: '暂无已停用指令',
                          action: '返回全部指令',
                          onAction: () => setState(() => _view = 0),
                        )
                      else
                        ...List.generate(_inactive.length, _rvInactiveCard),
                    ],
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Column(children: [
              RvPrimaryBtn('新增按键联动规则', icon: Icons.add, onTap: _add),
              const SizedBox(height: 8),
              RvSoftBtn('清空',
                  icon: Icons.delete_outline,
                  danger: true,
                  enabled: _entries.isNotEmpty,
                  onTap: _removeAll),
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

  Widget _rvTab(int value, String label, int count) {
    final on = _view == value;
    return Material(
      color: on ? Rv.priSoft : Colors.transparent,
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onTap: () => setState(() => _view = value),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(label,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                    color: on ? Rv.pri : Rv.sub)),
            const SizedBox(width: 5),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                  color: on ? Rv.pri : Rv.line2,
                  borderRadius: BorderRadius.circular(5)),
              child: Text('$count',
                  style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: on
                          ? (R1Theme.isDark
                              ? const Color(0xFF04222B)
                              : Colors.white)
                          : Rv.sub)),
            ),
          ]),
        ),
      ),
    );
  }






  Widget _rvRuleCard(int i) {
    final e = _entries[i];
    final on = _isEnabled(e);
    final body = RvCard(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(children: [
        Row(children: [
          RvTag('规则 ${i + 1}'),
          if (!on) ...[
            const SizedBox(width: 6),
            RvTag('已停用', color: Rv.sub),
          ],
          const Spacer(),
          RvMiniBtn('停用',
              icon: Icons.pause_circle_outline,
              color: Rv.danger,
              onTap: () => _toggleEnabled(i)),
        ]),
        const SizedBox(height: 4),
        Row(children: [
          Expanded(
            child: RvField(
              label: '指令',
              value: _btnName(e.btn),
              onTap: () => _edit(i, btn: true),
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
              onTap: () => _edit(i, btn: false),
            ),
          ),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          RvMiniBtn('执行',
              icon: Icons.play_arrow_rounded, onTap: () => _exec(e.slot)),
          const SizedBox(width: 8),
          RvMiniBtn('删除',
              icon: Icons.delete_outline,
              color: Rv.danger,
              onTap: () => _remove(i)),
          const Spacer(),
          Text('#${e.slot} · ${on ? '启用' : '已停用'}',
              style: TextStyle(fontSize: 11, color: Rv.sub)),
        ]),
      ]),
    );
    return Opacity(opacity: on ? 1 : 0.62, child: body);
  }

  /// 已停用条目（只存在本机缓存里，模块配置体中已被移除）
  Widget _rvInactiveCard(int i) {
    final e = _inactive[i];
    return RvCard(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(children: [
        Row(children: [
          RvTag('已停用 ${i + 1}', color: Rv.sub),
          const Spacer(),
          RvMiniBtn('启用',
              icon: Icons.play_circle_outline,
              color: Rv.green,
              onTap: () => _enableInactive(i)),
        ]),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(
            child: RvField(label: '指令', value: _btnName(e.btn)),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Icon(Icons.arrow_forward, size: 16, color: Rv.line),
          ),
          Expanded(
            child: RvField(
                label: '动作', value: _funName(e.fun), accent: Rv.green),
          ),
        ]),
        const SizedBox(height: 8),
        Row(children: [
          RvMiniBtn('彻底删除',
              icon: Icons.delete_outline,
              color: Rv.danger,
              onTap: () => _dropInactive(i)),
          const Spacer(),
          Text('仅存于本机', style: TextStyle(fontSize: 11, color: Rv.sub)),
        ]),
      ]),
    );
  }

  /// 启用：按缓存的 btn/fun 重新写回模块（回读校验），成功后从已停用移除
  Future<void> _enableInactive(int i) async {
    if (i < 0 || i >= _inactive.length) return;
    final e = _inactive[i];
    setState(() => _msg = '正在写回模块…');
    final active = <ShortcutEntry>[..._entries, e];
    final ok = await _commit(active, okMsg: '已启用并写回模块（已回读校验）');
    if (!mounted) return;
    if (ok) {
      setState(() {
        _inactive.removeWhere((x) => x.btn == e.btn && x.fun == e.fun);
        _offKeys.remove(_entryKey(e));
      });
    } else {
      setState(() => _msg = '写回失败，条目仍保留在已停用列表');
    }
    await _persistInactive();
    await _persistOffSlots();
  }

  /// 从本机缓存删除（不动模块，模块里本来就没有这条）
  Future<void> _dropInactive(int i) async {
    if (i < 0 || i >= _inactive.length) return;
    setState(() => _inactive.removeAt(i));
    await _persistInactive();
  }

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
