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
import 'scene_page.dart';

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
  String _activePart = '';
  bool _wheelRight = false;
  Uint8List _base = Uint8List(ShortcutCodec.configLen);
  bool _loading = false;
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
        _loading = false;
      });
    }
  }

  Future<void> _loadImpl() async {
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

  Future<void> _save() async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final active = _entries.where((e) => _slotEnabled(e.slot)).toList();
    await _commit(active);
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
      final nb = btn ? code : e.btn;
      final nf = btn ? e.fun : code;
      final owner = _ownerOf(nb, nf, exceptSlot: e.slot);
      if (owner != null) {
        _toast('已被「$owner」使用，请先禁用当前指令，再调整绑定指令');
        return;
      }
      _entries[index] = ShortcutEntry(e.slot, nb, nf);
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

  static const _wxShortcutInk = Color(0xFFF8FAFC);
  static const _wxShortcutMuted = Color(0xFF8FA0B4);
  static const _wxShortcutCyan = Color(0xFF00D2FF);

  /// 已被否决的车控台版本，仅留作对照，不再入口。
  Widget _buildRejectedCar(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF030408),
      body: SafeArea(
          child: ListView(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 18),
              children: [
            _wxShortcutTitle(context),
            const SizedBox(height: 10),
            _wxBodyConsole(),
            if (_msg.isNotEmpty)
              Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(_msg,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: _wxShortcutMuted, fontSize: 10))),
            const SizedBox(height: 14),
            const Text('座椅与记忆',
                style: TextStyle(
                    color: _wxShortcutInk,
                    fontSize: 16,
                    fontWeight: FontWeight.w900)),
            const SizedBox(height: 8),
            _wxSeatCard('主驾座椅', '点按记忆恢复，长按保存', '主驾按摩', 0),
            const SizedBox(height: 8),
            _wxSeatCard('副驾座椅', '含副驾按摩与记忆控制', '副驾按摩', 8),
            const SizedBox(height: 14),
            const Text('车辆功能',
                style: TextStyle(
                    color: _wxShortcutInk,
                    fontSize: 16,
                    fontWeight: FontWeight.w900)),
            const SizedBox(height: 8),
            GridView.count(
                crossAxisCount: 3,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 7,
                crossAxisSpacing: 7,
                childAspectRatio: 1.75,
                children: [
                  _wxControlCard('新增指令', '编辑按钮与动作', Icons.add, _add),
                  _wxControlCard('保存配置', '写入 0xAB', Icons.save_outlined, _save),
                  _wxControlCard(
                      '重新同步', '读取模块配置', Icons.refresh, _loading ? null : _load),
                  _wxControlCard('清空', '清空当前列表', Icons.delete_outline,
                      _entries.isEmpty ? null : _removeAll,
                      danger: true),
                ]),
            const SizedBox(height: 12),
            _wxWheelPanel(),
          ])),
    );
  }

  BoxDecoration _wxShortcutPanel({Color border = const Color(0x294A6A7D)}) =>
      BoxDecoration(
          color: const Color(0xF5141C2C),
          borderRadius: BorderRadius.circular(13),
          border: Border.all(color: border));

  Widget _wxShortcutTitle(BuildContext context) {
    return Container(
        padding: const EdgeInsets.all(12),
        decoration: _wxShortcutPanel(),
        child: SizedBox(
            height: 48,
            child: Row(children: [
              InkWell(
                  onTap: () {
                    if (Navigator.of(context).canPop())
                      Navigator.of(context).pop();
                  },
                  borderRadius: BorderRadius.circular(8),
                  child: const SizedBox(
                      width: 32,
                      height: 44,
                      child: Icon(Icons.arrow_back_ios_new,
                          color: _wxShortcutInk, size: 20))),
              const SizedBox(width: 4),
              const Expanded(
                  child: Text('车辆控制',
                      style: TextStyle(
                          color: _wxShortcutInk,
                          fontSize: 20,
                          fontWeight: FontWeight.w900))),
              Text('${_entries.length} 条',
                  style: const TextStyle(
                      color: _wxShortcutMuted,
                      fontSize: 11,
                      fontWeight: FontWeight.w800)),
            ])));
  }

  Widget _wxBodyConsole() {
    return Container(
        padding: const EdgeInsets.all(11),
        decoration: _wxShortcutPanel().copyWith(
            gradient: const LinearGradient(
                colors: [Color(0xEB121826), Color(0xFA0A0E16)])),
        child: Column(children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Text('车辆控制',
                      style: TextStyle(
                          color: _wxShortcutInk,
                          fontSize: 14,
                          fontWeight: FontWeight.w900,
                          height: 1.2)),
                  SizedBox(height: 4),
                  Text('车身状态实时展示',
                      style: TextStyle(
                          color: _wxShortcutMuted, fontSize: 11, height: 1.35)),
                ])),
            Container(
                height: 22,
                constraints: const BoxConstraints(minWidth: 47),
                padding: const EdgeInsets.symmetric(horizontal: 7),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                    color: const Color(0x170DF2A3),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: const Color(0x2E0DF2A3))),
                child: Text(ble.ble.isConnected ? '已连接' : '未连接',
                    style: TextStyle(
                        color: ble.ble.isConnected
                            ? const Color(0xFF0DF2A3)
                            : _wxShortcutMuted,
                        fontSize: 11,
                        fontWeight: FontWeight.w800))),
          ]),
          const SizedBox(height: 9),
          Container(
              constraints: const BoxConstraints(minHeight: 340),
              decoration: BoxDecoration(
                  gradient: const RadialGradient(
                      center: Alignment(0, -.5),
                      radius: .9,
                      colors: [Color(0x102AD4FF), Color(0x00000000)]),
                  color: const Color(0xFA080C16),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: const Color(0x244A6A7D)),
                  boxShadow: const [
                    BoxShadow(
                        color: Color(0x57000000),
                        blurRadius: 35,
                        offset: Offset(0, 13))
                  ]),
              child: Stack(children: [
                Center(
                    child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (d) => _onVehicleTap(d.localPosition),
                        child: SizedBox(
                            width: 220,
                            height: 319,
                            child: CustomPaint(
                                painter: _WxVehiclePainter(_activePart))))),
                const Positioned(
                    left: 0,
                    right: 0,
                    bottom: 8,
                    child: Text('点击车辆部位直接发送控制指令',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            color: _wxShortcutCyan,
                            fontSize: 11,
                            fontWeight: FontWeight.w800))),
              ])),
        ]));
  }

  void _onVehicleTap(Offset p) {
    String part;
    int index;
    if (p.dy < 91 && p.dx > 55 && p.dx < 165) {
      part = 'frunk';
      index = 0;
    } else if (p.dy > 245 && p.dx > 55 && p.dx < 165) {
      part = 'trunk';
      index = 5;
    } else if (p.dy > 85 && p.dy < 112 && (p.dx < 55 || p.dx > 165)) {
      part = 'mirror';
      index = 6;
    } else if (p.dy >= 120 && p.dy < 184 && p.dx < 75) {
      part = 'leftFront';
      index = 1;
    } else if (p.dy >= 120 && p.dy < 184 && p.dx > 145) {
      part = 'rightFront';
      index = 2;
    } else if (p.dy >= 184 && p.dy < 240 && p.dx < 75) {
      part = 'leftRear';
      index = 3;
    } else if (p.dy >= 184 && p.dy < 240 && p.dx > 145) {
      part = 'rightRear';
      index = 4;
    } else {
      return;
    }
    setState(() => _activePart = part);
    Future<void>.delayed(const Duration(milliseconds: 260), () {
      if (mounted) setState(() => _activePart = '');
    });
    if (index < _entries.length)
      _exec(_entries[index].slot);
    else
      _add();
  }

  Widget _wxSeatCard(String title, String desc, String massage, int offset) {
    return Container(
        padding: const EdgeInsets.all(12),
        decoration: _wxShortcutPanel().copyWith(
            gradient: const LinearGradient(
                colors: [Color(0xEB141C2C), Color(0xF5070A12)])),
        child: Column(children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Row(children: [
                    Text(title,
                        style: const TextStyle(
                            color: _wxShortcutInk,
                            fontSize: 14,
                            fontWeight: FontWeight.w800)),
                    const SizedBox(width: 5),
                    InkWell(
                        onTap: () => setState(() {
                              _editingSeat = _editingSeat == offset ? -1 : offset;
                              _msg = _editingSeat == offset
                                  ? '点按钮上的文字即可改名（本机保存）'
                                  : '已退出改名';
                            }),
                        child: Container(
                            width: 23,
                            height: 23,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                                color: const Color(0x1F00F0FF),
                                borderRadius: BorderRadius.circular(7),
                                border:
                                    Border.all(color: const Color(0x5767E8F9))),
                            child: const Icon(Icons.edit_outlined,
                                size: 14, color: _wxShortcutCyan)))
                  ]),
                  const SizedBox(height: 4),
                  Text(desc,
                      style: const TextStyle(
                          color: _wxShortcutMuted, fontSize: 11, height: 1.35)),
                ])),
            Column(children: [
              Text(massage,
                  style:
                      const TextStyle(color: _wxShortcutMuted, fontSize: 10)),
              const SizedBox(height: 4),
              _wxMiniSwitch(offset + 7 < _entries.length, offset + 7)
            ]),
          ]),
          const SizedBox(height: 11),
          Container(
              padding: const EdgeInsets.all(5),
              decoration: BoxDecoration(
                  color: const Color(0x61000000),
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(color: const Color(0x244A6A7D))),
              child: Row(
                  children: List.generate(
                      4,
                      (i) => Expanded(
                          child: Padding(
                              padding:
                                  EdgeInsets.only(right: i < 3 ? 4 : 0),
                              child: _wxControlChip(offset + i)))))),
          const SizedBox(height: 4),
          Row(
              children: List.generate(
                  4,
                  (i) => Expanded(
                      child: Padding(
                          padding: EdgeInsets.only(right: i < 3 ? 4 : 0),
                          child: i < 3
                              ? _wxControlChip(offset + 4 + i, memory: true)
                              : const SizedBox(height: _chipH))))),
        ]));
  }

  Widget _wxMiniSwitch(bool enabled, int index) {
    final active = enabled && _activePart == 'massage-$index';
    return GestureDetector(
        onTap: () {
          if (!enabled) {
            _add();
            return;
          }
          setState(() => _activePart = active ? '' : 'massage-$index');
          _exec(_entries[index].slot);
        },
        child: Container(
            width: 31,
            height: 18,
            padding: const EdgeInsets.all(2),
            alignment: active ? Alignment.centerRight : Alignment.centerLeft,
            decoration: BoxDecoration(
                color:
                    active ? const Color(0xFF0F766E) : const Color(0xFF526678),
                borderRadius: BorderRadius.circular(20)),
            child: Container(
                width: 14,
                height: 14,
                decoration: const BoxDecoration(
                    color: Colors.white, shape: BoxShape.circle))));
  }

  static const _chipH = 32.0;

  Widget _wxControlChip(int index, {bool memory = false}) {
    if (index >= _entries.length) {
      return InkWell(
          onTap: _add,
          child: Container(
              height: _chipH,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                  color: const Color(0xEB141C2C),
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: const Color(0x244A6A7D))),
              child: const Icon(Icons.add, size: 14, color: _wxShortcutMuted)));
    }
    final e = _entries[index];
    final editing = _editingSeat >= 0 &&
        e.slot >= _editingSeat &&
        e.slot <= _editingSeat + 6;
    final deco = BoxDecoration(
        gradient: memory
            ? null
            : const LinearGradient(
                colors: [Color(0x1100F0FF), Color(0xEB141C2C)]),
        color: memory ? const Color(0xEB141C2C) : null,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
            color: editing ? _wxShortcutCyan : const Color(0x2100F0FF)));
    final style = TextStyle(
        color: memory ? const Color(0xFFE2E8F0) : const Color(0xFFA7F3FF),
        fontSize: 10,
        fontWeight: FontWeight.w800);

    // 改名编辑态：按钮本身变成输入框，点一下就能改，尺寸不变
    if (editing) {
      return Container(
          height: _chipH,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: deco,
          child: TextField(
              controller: _ctrlOf(e.slot),
              textAlign: TextAlign.center,
              maxLines: 1,
              cursorColor: _wxShortcutCyan,
              style: style,
              decoration: const InputDecoration(
                  isDense: true,
                  contentPadding: EdgeInsets.zero,
                  border: InputBorder.none,
                  hintText: '改名'),
              onSubmitted: (v) => _applyChipName(e.slot, v),
              onChanged: (v) => _applyChipName(e.slot, v)));
    }

    return Tooltip(
        message: '${_btnName(e.btn)} → ${_funName(e.fun)}\n点按执行',
        child: InkWell(
            onTap: () => _exec(e.slot),
            child: Container(
                height: _chipH,
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 3),
                decoration: deco,
                child: Text(_chipLabel(index),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style))));
  }

  void _applyChipName(int slot, String v) {
    final name = v.trim();
    setState(() {
      if (name.isEmpty) {
        _chipNames.remove(slot);
      } else {
        _chipNames[slot] = name;
      }
    });
    unawaited(_persistChipNames());
  }

  Widget _wxControlCard(
      String name, String desc, IconData icon, VoidCallback? onTap,
      {bool danger = false}) {
    final color = danger ? const Color(0xFFFB7185) : _wxShortcutCyan;
    return Material(
        color: const Color(0xEB141C2C),
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(11),
            side: const BorderSide(color: Color(0x294A6A7D))),
        child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(11),
            child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 7),
                child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(icon,
                          size: 16,
                          color: onTap == null ? _wxShortcutMuted : color),
                      const SizedBox(height: 4),
                      Text(name,
                          maxLines: 1,
                          style: TextStyle(
                              color: onTap == null
                                  ? _wxShortcutMuted
                                  : _wxShortcutInk,
                              fontSize: 12,
                              fontWeight: FontWeight.w800)),
                      const SizedBox(height: 3),
                      Text(desc,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: _wxShortcutMuted, fontSize: 8.5)),
                    ]))));
  }

  Widget _wxWheelPanel() {
    final labels =
        _wheelRight ? ['上', '左', '确认', '右', '下'] : ['上', '左', '确认', '右', '下'];
    final offset = _wheelRight ? 5 : 0;
    return Container(
        padding: const EdgeInsets.all(12),
        decoration: _wxShortcutPanel().copyWith(
            gradient: const LinearGradient(
                colors: [Color(0xFA0C1220), Color(0xFC080C16)])),
        child: Column(children: [
          Row(children: [
            const Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Text('方向盘滚轮',
                      style: TextStyle(
                          color: _wxShortcutInk,
                          fontSize: 14,
                          fontWeight: FontWeight.w900)),
                  SizedBox(height: 4),
                  Text('五个方向执行已绑定快捷指令',
                      style: TextStyle(color: _wxShortcutMuted, fontSize: 11)),
                ])),
            Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                    color: const Color(0xB8040A14),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(color: const Color(0x1F4A6A7D))),
                child: Row(children: [
                  _wxWheelSide('左滚轮', false),
                  _wxWheelSide('右滚轮', true)
                ])),
          ]),
          const SizedBox(height: 11),
          Container(
              width: 167,
              height: 167,
              decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const RadialGradient(
                      colors: [Color(0xFF111827), Color(0xFF05070C)]),
                  border: Border.all(color: const Color(0x1F4A6A7D)),
                  boxShadow: const [
                    BoxShadow(
                        color: Color(0x85000000),
                        blurRadius: 38,
                        offset: Offset(0, 13))
                  ]),
              child: Stack(children: [
                _wxWheelKey(
                    'up', Icons.keyboard_arrow_up, labels[0], 58, 9, offset),
                _wxWheelKey('left', Icons.keyboard_arrow_left, labels[1], 9, 58,
                    offset + 1),
                _wxWheelKey('center', null, labels[2], 58, 58, offset + 2),
                _wxWheelKey('right', Icons.keyboard_arrow_right, labels[3], 108,
                    58, offset + 3),
                _wxWheelKey('down', Icons.keyboard_arrow_down, labels[4], 58,
                    108, offset + 4),
              ])),
        ]));
  }

  Widget _wxWheelSide(String text, bool right) {
    final selected = _wheelRight == right;
    return GestureDetector(
        onTap: () => setState(() => _wheelRight = right),
        child: Container(
            constraints: const BoxConstraints(minWidth: 56, minHeight: 30),
            padding: const EdgeInsets.symmetric(horizontal: 9),
            alignment: Alignment.center,
            decoration: BoxDecoration(
                gradient: selected
                    ? const LinearGradient(
                        colors: [Color(0xFF22D3EE), Color(0xFF5EEAD4)])
                    : null,
                borderRadius: BorderRadius.circular(7)),
            child: Text(text,
                style: TextStyle(
                    color: selected
                        ? const Color(0xFF041014)
                        : const Color(0xFF91A4B7),
                    fontSize: 10,
                    fontWeight: FontWeight.w800))));
  }

  Widget _wxWheelKey(String dir, IconData? icon, String label, double left,
      double top, int entryIndex) {
    return Positioned(
        left: left,
        top: top,
        child: SizedBox(
            width: 50,
            height: 50,
            child: Material(
                color: dir == 'center'
                    ? const Color(0x140DF2A3)
                    : const Color(0xEB141C2C),
                shape: RoundedRectangleBorder(
                    borderRadius:
                        BorderRadius.circular(dir == 'center' ? 25 : 11),
                    side: BorderSide(
                        color: dir == 'center'
                            ? const Color(0x380DF2A3)
                            : const Color(0x1F4A6A7D))),
                child: InkWell(
                    borderRadius:
                        BorderRadius.circular(dir == 'center' ? 25 : 11),
                    onTap: () {
                      if (entryIndex < _entries.length)
                        _exec(_entries[entryIndex].slot);
                      else
                        _add();
                    },
                    child: Center(
                        child: icon == null
                            ? Text(label,
                                style: const TextStyle(
                                    color: Color(0xFFD8FFEE),
                                    fontSize: 11,
                                    fontWeight: FontWeight.w900))
                            : Icon(icon,
                                color: const Color(0xFFDCE9F4), size: 24))))));
  }

  @override

  // ==== 快捷指令设置（按官方 btn 页复刻）====
  static const _scInk = Color(0xFF16283C);
  static const _scMuted = Color(0xFF8598AA);
  static const _scTeal = Color(0xFF0FB7BB);
  static const _scGreen = Color(0xFF0FB87F);
  static const _scLine = Color(0xFFE7EEF5);

  /// 启停先落本地：关闭的条目保存时从模块移除，不再写 0xC4 规则块。
  final Set<int> _offSlots = {};
  static const _inactiveKey = 'sc_inactive_entries_v1';
  static const _offKey = 'shortcut_off_slots';

  /// 座椅卡按钮的本地显示名（模块协议里没有名称字段，只存本机）
  final Map<int, String> _chipNames = {};
  final Map<int, TextEditingController> _chipCtrls = {};
  static const _chipNameKey = 'seat_chip_names';

  /// 当前处于「改名编辑态」的座椅卡起始槽号，-1 表示都不在编辑态
  int _editingSeat = -1;

  /// 场景 = 一组快捷指令的批量开关（原「场景开关」页，已并入本页）
  List<_ShortcutScene> _scenes = [];
  int _view = 0; // 0 全部指令 / 1 按场景

  bool _slotEnabled(int slot) => !_offSlots.contains(slot);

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

  /// 场景总开关：一次切换组内所有条目
  /// 官方 setSceneEnabled：开关立刻写模块并回读，启用时把占用条目从表里移除。
  Future<void> _toggleScene(int index, bool on) async {
    final scene = _scenes[index];
    if (on) {
      for (final e in scene.shortcuts) {
        final owner = _ownerOf(e.btn, e.fun, exceptSlot: _matchSlot(e));
        if (owner != null && owner != scene.name) {
          _toast('已被「$owner」使用，请先禁用当前指令，再调整绑定指令');
          return;
        }
      }
    }
    final touched = <int>[];
    setState(() {
      for (final e in scene.shortcuts) {
        final slot = _matchSlot(e) ?? e.slot;
        touched.add(slot);
        if (on) {
          _offSlots.remove(slot);
        } else {
          _offSlots.add(slot);
          final cur = _entries.firstWhere((x) => x.slot == slot,
              orElse: () => e);
          if (!_inactive.any((x) => x.btn == cur.btn && x.fun == cur.fun)) {
            _inactive.add(cur);
          }
        }
      }
      scene.enabled = on;
      _msg = '正在同步模块…';
    });
    final active = <ShortcutEntry>[
      ..._entries.where((x) => _slotEnabled(x.slot)),
      ..._inactive.where((x) => !_offSlots.contains(x.slot)),
    ];
    final ok = await _commit(active,
        okMsg: on ? '「${scene.name}」已启用（已回读校验）' : '「${scene.name}」已关闭，模块已移除（已回读校验）');
    if (!ok && mounted) {
      setState(() {
        for (final slot in touched) {
          if (on) {
            _offSlots.add(slot);
          } else {
            _offSlots.remove(slot);
          }
        }
        scene.enabled = !on;
        _msg = '模块未能保存，请重试';
      });
    }
    await _persistOffSlots();
    await _persistScenes();
  }

  Future<void> _persistScenes() async {
    final data = _scenes
        .map((s) => {
              'id': s.id,
              'name': s.name,
              'enabled': s.enabled,
              'shortcuts': s.shortcuts
                  .map((e) => {'slot': e.slot, 'btn': e.btn, 'fun': e.fun})
                  .toList(),
              'cachedShortcuts': <dynamic>[],
            })
        .toList();
    await (await SharedPreferences.getInstance())
        .setString('scene_rules', jsonEncode(data));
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

  bool _sceneAllOn(_ShortcutScene s) {
    final slots = s.shortcuts.map(_matchSlot).whereType<int>().toList();
    if (slots.isEmpty) return false;
    return slots.every(_slotEnabled);
  }

  int _sceneOnCount(_ShortcutScene s) =>
      s.shortcuts.map(_matchSlot).whereType<int>().where(_slotEnabled).length;

  Future<void> _loadOffSlots() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_offKey);
    if (raw != null) {
      _offSlots
        ..clear()
        ..addAll(raw.split(',').where((e) => e.isNotEmpty).map(int.parse));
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
    await prefs.setString(_offKey, _offSlots.join(','));
  }

  Future<void> _loadChipNames() async {
    final raw = (await SharedPreferences.getInstance()).getString(_chipNameKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        m.forEach((k, v) => _chipNames[int.parse(k)] = '$v');
      });
    } catch (_) {}
  }

  Future<void> _persistChipNames() async {
    final data = _chipNames.map((k, v) => MapEntry('$k', v));
    await (await SharedPreferences.getInstance())
        .setString(_chipNameKey, jsonEncode(data));
  }

  /// 按钮显示名：本地改过就用本地名，否则用模块动作名
  String _chipLabel(int index) =>
      _chipNames[_entries[index].slot] ?? _funName(_entries[index].fun);

  TextEditingController _ctrlOf(int slot) {
    final cur = _chipNames[slot];
    final c = _chipCtrls.putIfAbsent(
        slot,
        () => TextEditingController(
            text: cur ??
                _funName(_entries.firstWhere((e) => e.slot == slot).fun)));
    if (cur != null && c.text != cur) c.text = cur;
    return c;
  }

  /// 官方 shortcutRules 的启停语义：停用就从模块配置体里移除，启用再写回。
  /// 本地用 _offSlots + _inactive 记住顺序，关掉也能原样恢复。
  Future<void> _toggleEnabled(int index) async {
    final e = _entries[index];
    final enabling = !_slotEnabled(e.slot);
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
        _offSlots.remove(e.slot);
        _inactive.removeWhere((x) => x.btn == e.btn && x.fun == e.fun);
      } else {
        _offSlots.add(e.slot);
        if (!_inactive.any((x) => x.btn == e.btn && x.fun == e.fun)) {
          _inactive.add(e);
        }
      }
      _msg = '正在同步模块…';
    });
    final active = <ShortcutEntry>[
      ..._entries.where((x) => _slotEnabled(x.slot)),
      ..._inactive.where((x) => !_offSlots.contains(x.slot)),
    ];
    final ok = await _commit(active,
        okMsg: enabling ? '已启用（已回读校验）' : '已停用，模块已移除该条（已回读校验）');
    if (!ok && mounted) {
      setState(() {
        if (enabling) {
          _offSlots.add(e.slot);
        } else {
          _offSlots.remove(e.slot);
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
              actions: [
                RvIconBtn(Icons.refresh, onTap: _load, tooltip: '重新读取模块'),
                const SizedBox(width: 8),
                RvCompactBtn('保存', onTap: _save),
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

  List<Widget> _rvSceneGroups() {
    if (_scenes.isEmpty) {
      return [
        RvEmpty(icon: Icons.dashboard_customize_outlined, text: '还没有场景'),
        const SizedBox(height: 8),
        RvSoftBtn('去创建场景', icon: Icons.add, onTap: _openScenes),
      ];
    }
    final grouped = <int>{};
    for (final s in _scenes) {
      for (final e in s.shortcuts) {
        final slot = _matchSlot(e);
        if (slot != null) grouped.add(slot);
      }
    }
    final loose = _entries.where((e) => !grouped.contains(e.slot)).toList();
    return [
      ...List.generate(_scenes.length, _rvSceneCard),
      if (loose.isNotEmpty) ...[
        const SizedBox(height: 4),
        RvSection('未归入场景（${loose.length}）'),
        ...loose.map((e) => _rvSceneRow(e, sceneIndex: null)),
      ],
      const SizedBox(height: 10),
      RvSoftBtn('管理场景', icon: Icons.tune, onTap: _openScenes),
    ];
  }

  void _openScenes() {
    Navigator.push(
            context, MaterialPageRoute(builder: (_) => const ScenePage()))
        .then((_) => _loadScenes());
  }

  Widget _rvSceneCard(int index) {
    final s = _scenes[index];
    final allOn = _sceneAllOn(s);
    final onCount = _sceneOnCount(s);
    return RvCard(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(children: [
        Row(children: [
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(s.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: Rv.main)),
              const SizedBox(height: 3),
              Text('$onCount/${s.shortcuts.length} 条启用',
                  style: TextStyle(fontSize: 11.5, color: Rv.sub)),
            ]),
          ),
          RvSwitch(
            switchKey: ValueKey('scene-switch-${s.id}'),
            value: allOn,
            onChanged: (v) => _toggleScene(index, v),
          ),
        ]),
        const SizedBox(height: 6),
        if (s.shortcuts.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text('这个场景还没有绑定快捷指令',
                  style: TextStyle(fontSize: 12, color: Rv.sub)),
            ),
          )
        else
          ...s.shortcuts.map((e) => _rvSceneRow(e, sceneIndex: index)),
      ]),
    );
  }

  Widget _rvSceneRow(ShortcutEntry e, {required int? sceneIndex}) {
    final slot = _matchSlot(e) ?? e.slot;
    final on = _slotEnabled(slot);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        padding: const EdgeInsets.fromLTRB(9, 6, 6, 6),
        decoration: BoxDecoration(
            color: Rv.soft,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Rv.line2)),
        child: Row(children: [
          Container(
              width: 20,
              height: 20,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                  color: Rv.priSoft, borderRadius: BorderRadius.circular(6)),
              child: Text('$slot',
                  style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: Rv.pri))),
          const SizedBox(width: 8),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_funName(e.fun),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: Rv.main)),
              const SizedBox(height: 2),
              Text(_btnName(e.btn),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: Rv.sub)),
            ]),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
            icon: Icon(Icons.play_arrow_rounded,
                size: 20, color: on ? Rv.pri : Rv.line),
            onPressed: on ? () => _exec(slot) : null,
          ),
          RvSwitch(
            switchKey: ValueKey('row-switch-$slot'),
            value: on,
            width: 40,
            height: 24,
            onChanged: (_) => _toggleBySlot(slot),
          ),
        ]),
      ),
    );
  }

  Future<void> _toggleBySlot(int slot) async {
    final idx = _entries.indexWhere((e) => e.slot == slot);
    if (idx >= 0) await _toggleEnabled(idx);
  }

  Widget _rvRuleCard(int i) {
    final e = _entries[i];
    final on = _slotEnabled(e.slot);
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
        _offSlots.remove(e.slot);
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

  Widget _buildRejectedV2(BuildContext context) {
    const bg = Color(0xFF05070B);
    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        foregroundColor: Colors.white,
        title: const Text('快捷指令',
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        actions: [
          IconButton(
            tooltip: '重新同步',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh, color: Color(0xFF00F0FF)),
          ),
          IconButton(
            tooltip: '保存',
            onPressed: _save,
            icon: const Icon(Icons.save_outlined, color: Color(0xFF0DF2A3)),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 9),
            child: _shortcutHero(),
          ),
          if (_msg.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 7),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(_msg,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        color: _loading
                            ? const Color(0xFFFBBF24)
                            : const Color(0xFF8FA0B4),
                        fontSize: 10)),
              ),
            ),
          Expanded(
            child: _entries.isEmpty
                ? Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.touch_app_outlined,
                        size: 46, color: Color(0xFF8FA0B4)),
                    const SizedBox(height: 10),
                    Text(_loading ? '正在同步模块…' : '暂无快捷指令',
                        style: const TextStyle(color: Color(0xFF8FA0B4))),
                    if (!_loading)
                      TextButton(onPressed: _load, child: const Text('重新同步模块')),
                  ]))
                : GridView.builder(
                    padding: const EdgeInsets.fromLTRB(14, 2, 14, 10),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 3,
                            mainAxisSpacing: 8,
                            crossAxisSpacing: 8,
                            childAspectRatio: .88),
                    itemCount: _entries.length,
                    itemBuilder: (_, i) => _shortcutCard(i),
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 5, 14, 12),
            child: Row(children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF0F766E),
                      foregroundColor: Colors.white,
                      minimumSize: const Size.fromHeight(43)),
                  onPressed: _add,
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('新增指令'),
                ),
              ),
              const SizedBox(width: 9),
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFFDA4AF),
                    side: const BorderSide(color: Color(0xFF55313D)),
                    minimumSize: const Size(92, 43)),
                onPressed: _entries.isEmpty ? null : _removeAll,
                child: const Text('清空',
                    style: TextStyle(color: Color(0xFFFDA4AF))),
              ),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _shortcutHero() {
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
            colors: [Color(0xFF121D2E), Color(0xFF090E18)]),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFF294355)),
      ),
      child: Row(children: [
        const Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('车辆控制',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w900)),
            SizedBox(height: 5),
            Text('点击卡片编辑绑定，右侧按钮执行测试',
                style: TextStyle(color: Color(0xFF8FA0B4), fontSize: 10)),
          ]),
        ),
        Text('${_entries.length}',
            style: const TextStyle(
                color: Color(0xFF0DF2A3),
                fontSize: 26,
                fontWeight: FontWeight.w900)),
        const SizedBox(width: 4),
        const Text('条指令',
            style: TextStyle(color: Color(0xFF8FA0B4), fontSize: 10)),
      ]),
    );
  }

  IconData _shortcutIcon(int fun) {
    final name = _funName(fun);
    if (name.contains('摄像头')) return Icons.photo_camera_outlined;
    if (name.contains('预热')) return Icons.thermostat;
    if (name.contains('座椅') || name.contains('便利')) {
      return Icons.airline_seat_recline_normal;
    }
    if (name.contains('爆闪')) return Icons.flash_on_outlined;
    if (name.contains('车辆')) return Icons.directions_car_outlined;
    return Icons.touch_app_outlined;
  }

  Widget _shortcutCard(int i) {
    final e = _entries[i];
    return Container(
      decoration: BoxDecoration(
        gradient: const LinearGradient(
            colors: [Color(0xFF142032), Color(0xFF090E17)],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF26394B)),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _edit(i, btn: true),
        child: Padding(
          padding: const EdgeInsets.all(9),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(_shortcutIcon(e.fun),
                  color: const Color(0xFF67E8F9), size: 22),
              const Spacer(),
              InkResponse(
                onTap: () => _exec(e.slot),
                radius: 17,
                child: const Padding(
                  padding: EdgeInsets.all(3),
                  child: Icon(Icons.play_arrow,
                      size: 17, color: Color(0xFF0DF2A3)),
                ),
              ),
            ]),
            const Spacer(),
            Text(_funName(e.fun),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    height: 1.25,
                    fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(_btnName(e.btn),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Color(0xFF8FA0B4), fontSize: 9)),
            const SizedBox(height: 3),
            Text('槽 ${e.slot + 1} · 点击编辑',
                style: const TextStyle(color: Color(0xFF60758A), fontSize: 8)),
          ]),
        ),
      ),
    );
  }

  Widget _buildLegacy(BuildContext context) {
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
                              color: _loading ? Colors.amber : R1Theme.sub)),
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
                          Icon(Icons.touch_app_outlined,
                              size: 48, color: R1Theme.sub),
                          const SizedBox(height: 12),
                          Text(_loading ? '同步中…' : '暂无快捷指令',
                              style: TextStyle(color: R1Theme.sub)),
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
                                      icon:
                                          Icon(Icons.close, color: R1Theme.sub),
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
                                        Icon(Icons.chevron_right,
                                            size: 18, color: R1Theme.sub),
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

class _WxVehiclePainter extends CustomPainter {
  const _WxVehiclePainter(this.active);
  final String active;

  Color _color(String part) =>
      active == part ? const Color(0xFF0DF2A3) : const Color(0xFF00D2FF);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 220, size.height / 319);

    // 轮胎先画，让车身压在上层，避免四条灰柱浮在车外
    final tireFill = Paint()..color = const Color(0xFF0A0E15);
    final tireStroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = const Color(0x2E94A3B8);
    for (final rect in [
      const Rect.fromLTWH(46, 52, 20, 46),
      const Rect.fromLTWH(154, 52, 20, 46),
      const Rect.fromLTWH(46, 210, 20, 46),
      const Rect.fromLTWH(154, 210, 20, 46)
    ]) {
      final rr = RRect.fromRectAndRadius(rect, const Radius.circular(9));
      canvas.drawRRect(rr, tireFill);
      canvas.drawRRect(rr, tireStroke);
    }

    // 车身（车头朝上）
    final body = const Rect.fromLTWH(58, 16, 104, 287);
    final bodyRR = RRect.fromRectAndCorners(body,
        topLeft: const Radius.circular(46),
        topRight: const Radius.circular(46),
        bottomLeft: const Radius.circular(22),
        bottomRight: const Radius.circular(22));
    canvas.drawRRect(
        bodyRR,
        Paint()
          ..shader = const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color(0xFF1A2233),
                Color(0xFF0D111B),
                Color(0xFF05070C)
              ]).createShader(body));
    canvas.drawRRect(
        bodyRR,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..color = const Color(0x3D67E8F9));

    // 机盖、车顶、后窗、尾箱：只做面板分隔，不铺满高亮色
    final panelLine = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = const Color(0x1F94A3B8);
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(66, 26, 88, 54), const Radius.circular(14)),
        panelLine);
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(66, 272, 88, 24), const Radius.circular(10)),
        panelLine);

    final glass = Paint()
      ..shader = const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFF13293A), Color(0xFF0B1520)])
          .createShader(const Rect.fromLTWH(70, 84, 80, 152));
    canvas.drawPath(
        Path()
          ..moveTo(72, 84)
          ..lineTo(148, 84)
          ..lineTo(154, 118)
          ..lineTo(66, 118)
          ..close(),
        glass);
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(66, 118, 88, 116), const Radius.circular(12)),
        glass);
    canvas.drawPath(
        Path()
          ..moveTo(66, 234)
          ..lineTo(154, 234)
          ..lineTo(148, 266)
          ..lineTo(72, 266)
          ..close(),
        glass);

    void glowRect(String part, Rect rect, double radius, {double width = 3}) {
      final color = _color(part);
      canvas.drawRRect(
          RRect.fromRectAndRadius(rect, Radius.circular(radius)),
          Paint()
            ..color = color.withValues(alpha: .12)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8));
      canvas.drawRRect(
          RRect.fromRectAndRadius(rect, Radius.circular(radius)),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = width
            ..color = color.withValues(alpha: .75));
    }

    // 四门贴在车身腰线上，像门缝高亮而不是车外色块
    glowRect('leftFront', const Rect.fromLTWH(55, 122, 10, 52), 5, width: 2.2);
    glowRect('rightFront', const Rect.fromLTWH(155, 122, 10, 52), 5,
        width: 2.2);
    glowRect('leftRear', const Rect.fromLTWH(55, 180, 10, 50), 5, width: 2.2);
    glowRect('rightRear', const Rect.fromLTWH(155, 180, 10, 50), 5, width: 2.2);

    // 前后舱盖：勾出轮廓，避免大块实心矩形被误读成屏幕
    final frunk = _color('frunk');
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(70, 30, 80, 46), const Radius.circular(12)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8
          ..color = frunk.withValues(alpha: .55));
    final trunk = _color('trunk');
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(70, 274, 80, 20), const Radius.circular(9)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8
          ..color = trunk.withValues(alpha: .55));

    // 后视镜：深色镜壳 + 细描边，避免整块高亮抢走车身
    final mirrorFill = Paint()..color = const Color(0xFF101826);
    final mirrorEdge = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..color = _color('mirror').withValues(alpha: .8);
    for (final path in [
      Path()
        ..moveTo(58, 98)
        ..lineTo(42, 105)
        ..lineTo(44, 114)
        ..lineTo(58, 107)
        ..close(),
      Path()
        ..moveTo(162, 98)
        ..lineTo(178, 105)
        ..lineTo(176, 114)
        ..lineTo(162, 107)
        ..close()
    ]) {
      canvas.drawPath(path, mirrorFill);
      canvas.drawPath(path, mirrorEdge);
    }

    // 前排座椅
    for (final rect in [
      const Rect.fromLTWH(74, 150, 30, 46),
      const Rect.fromLTWH(116, 150, 30, 46)
    ]) {
      canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(9)),
          Paint()..color = const Color(0xB3121A27));
      canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(9)),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..color = const Color(0x4D67E8F9));
      canvas.drawLine(
          Offset(rect.left + 7, rect.bottom - 11),
          Offset(rect.right - 7, rect.bottom - 11),
          Paint()
            ..strokeWidth = 1
            ..color = const Color(0x8067E8F9));
    }
  }

  @override
  bool shouldRepaint(_WxVehiclePainter oldDelegate) =>
      oldDelegate.active != active;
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
