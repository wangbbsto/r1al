import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/proto/d933.dart';
import '../core/theme.dart';
import '../core/ui.dart';
import 'adv_volume_panel.dart';

/// 高级功能面板（完整版）
///
/// 交互：
/// - 顶部只有【当前配置页】胶囊，点击 → 屏幕正中弹出页选择面板（1 / 2 / 3 / 新增）
/// - 每页有独立的开关清单，互不影响；页名可自定义
/// - 点开关 → 本地记录状态 → 后台发对应命令（0xC0 调试通道，无回执，发出即成功）
/// - 长按页面 1 秒（进度圆环）→ 进入编辑模式；再长按 1 秒 → 退出
/// - 编辑模式：改名 / 改图标 / 改开命令 / 改关命令 / 上移下移 / 删除 / 新增
/// - 所有提醒统一走 R1Toast（屏幕正中、半透明磨砂）
class D933Page extends StatefulWidget {
  const D933Page({super.key});

  static const prefState = 'adv_state_v1';

  /// 恢复出厂/反激活后清本地指令开关状态；不改自定义配置页。
  static Future<void> clearSavedState() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(prefState);
  }

  @override
  State<D933Page> createState() => _D933PageState();
}

/// 一行可编辑开关
class AdvRow {
  String id;
  String name;
  String desc;
  String icon; // traffic / speed / autorenew / car / auto ...
  String onCmd; // "D934,01 01 01 00 00 EC"（空 = 不发帧）
  String offCmd;

  AdvRow({
    required this.id,
    required this.name,
    required this.desc,
    required this.icon,
    required this.onCmd,
    required this.offCmd,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'desc': desc,
        'icon': icon,
        'on': onCmd,
        'off': offCmd,
      };

  static AdvRow fromJson(Map<String, dynamic> m) => AdvRow(
        id: (m['id'] as String?) ?? 'sw${DateTime.now().microsecond}',
        name: (m['name'] as String?) ?? '',
        desc: (m['desc'] as String?) ?? '',
        icon: (m['icon'] as String?) ?? 'auto',
        onCmd: (m['on'] as String?) ?? '',
        offCmd: (m['off'] as String?) ?? '',
      );
}

/// 一个配置页：独立名称 + 独立开关清单
class _CfgPage {
  String name;
  List<AdvRow> rows;
  _CfgPage(this.name, this.rows);

  Map<String, dynamic> toJson() => {
        'name': name,
        'rows': [for (final r in rows) r.toJson()]
      };

  static _CfgPage fromJson(Map<String, dynamic> m) => _CfgPage(
        (m['name'] as String?) ?? '',
        [
          for (final e in ((m['rows'] as List?) ?? const []))
            AdvRow.fromJson((e as Map).cast<String, dynamic>())
        ],
      );
}

class _D933PageState extends State<D933Page> {
  static const _prefPages = 'adv_pages_v1';
  static const _prefIdx = 'adv_page_idx_v1';
  static const _prefSta = 'adv_state_v1';
  static const _prefLegacy = 'adv_cfg_v1';

  // 先同步放一页默认，避免 _restore 未完成时首帧越界
  final List<_CfgPage> _pages = [_CfgPage('1', _defaults())];
  int _pageIdx = 0;
  final Map<String, bool> _state = {};
  bool _editing = false;
  bool _sending = false;
  int _tab = 0; // 0 指令开关 / 1 音量开关

  List<AdvRow> get _rows => _pages[_pageIdx].rows;
  String get _pageName => _pages[_pageIdx].name;

  @override
  void initState() {
    super.initState();
    _restore();
  }

  // ---------- 默认 5 行（完整版口径：R20/V14 命令集，关 = 01 00 00 00 00）----------
  static List<AdvRow> _defaults() {
    final list = <AdvRow>[];
    for (var i = 0; i < R20Preset.switches.length; i++) {
      final p = R20Preset.switches[i];
      list.add(AdvRow(
        id: 'sw$i',
        name: p.name,
        desc: p.desc,
        icon: _iconKeyOf(p.name),
        onCmd: p.canId == 0 ? '' : _frameText(p.build(true)),
        offCmd: p.canId == 0 ? '' : _frameText(p.build(false)),
      ));
    }
    return list;
  }

  static String _iconKeyOf(String name) => switch (name) {
        '红绿灯感知' => 'traffic',
        '屏蔽道路限速' => 'speed',
        'Eap' => 'autorenew',
        '解锁 85 米召唤' => 'car',
        _ => 'auto',
      };

  /// 完整帧 → 官方输入框文本："D934,01 01 01 00 00 EC"
  static String _frameText(Uint8List f) {
    final id = f[0].toRadixString(16).padLeft(2, '0').toUpperCase() +
        f[1].toRadixString(16).padLeft(2, '0').toUpperCase();
    final body = f
        .sublist(2)
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(' ');
    return '$id,$body';
  }

  Future<void> _restore() async {
    final prefs = await SharedPreferences.getInstance();
    final pagesRaw = prefs.getString(_prefPages);
    final legacyRaw = prefs.getString(_prefLegacy);
    final legacyName = prefs.getString('adv_cfg_name');
    final sta = prefs.getString(_prefSta);

    final pages = <_CfgPage>[];
    if (pagesRaw != null && pagesRaw.isNotEmpty) {
      try {
        for (final e in (jsonDecode(pagesRaw) as List)) {
          pages.add(_CfgPage.fromJson((e as Map).cast<String, dynamic>()));
        }
      } catch (_) {}
    }
    if (pages.isEmpty) {
      // 迁移旧单页配置 → 第 1 页
      var rows = <AdvRow>[];
      if (legacyRaw != null && legacyRaw.isNotEmpty) {
        try {
          for (final e in (jsonDecode(legacyRaw) as List)) {
            rows.add(AdvRow.fromJson((e as Map).cast<String, dynamic>()));
          }
        } catch (_) {}
      }
      if (rows.isEmpty) rows = _defaults();
      final nm = (legacyName != null && legacyName.trim().isNotEmpty)
          ? legacyName.trim()
          : '1';
      pages.add(_CfgPage(nm == '配置' ? '1' : nm, rows));
    }

    final st = <String, bool>{};
    if (sta != null && sta.isNotEmpty) {
      try {
        (jsonDecode(sta) as Map).forEach((k, v) {
          if (v is bool) st[k as String] = v;
        });
      } catch (_) {}
    }

    var idx = prefs.getInt(_prefIdx) ?? 0;
    if (idx < 0 || idx >= pages.length) idx = 0;

    if (!mounted) return;
    setState(() {
      _pages
        ..clear()
        ..addAll(pages);
      _pageIdx = idx;
      _state
        ..clear()
        ..addAll(st);
    });
  }

  Future<void> _savePages() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _prefPages, jsonEncode([for (final p in _pages) p.toJson()]));
    await prefs.setInt(_prefIdx, _pageIdx);
  }

  Future<void> _saveState() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefSta, jsonEncode(_state));
  }

  // ---------- 发送 ----------
  Future<bool> _send(String cmdText) async {
    if (cmdText.trim().isEmpty) return true; // 本地开关，无命令
    final bytes = parseDebugInput(cmdText);
    if (bytes == null || bytes.length < 3) return false;
    try {
      await ble.ble.sendDebugCan((bytes[0] << 8) | bytes[1], bytes.sublist(2));
      await ble.ble.closeDebugChannel();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _toggle(AdvRow r, bool target) async {
    if (_editing) return;
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (_sending) return;
    _sending = true;
    setState(() => _state[r.id] = target);
    await _saveState();
    final cmd = target ? r.onCmd : r.offCmd;
    final ok = await _send(cmd);
    _sending = false;
    if (!mounted) return;
    if (cmd.trim().isEmpty) {
      _toast('${r.name} ${target ? '开' : '关'}（本地状态）');
    } else if (ok) {
      _toast('${r.name} ${target ? '开' : '关'}：已发送');
    } else {
      _toast('${r.name} 命令格式无效');
      setState(() => _state[r.id] = !target);
      await _saveState();
    }
  }

  // ---------- 编辑 ----------
  void _toggleEdit() {
    if (!mounted) return;
    setState(() => _editing = !_editing);
    _toast(_editing ? '已进入编辑 · 长按 1 秒退出' : '已退出编辑');
  }

  Future<void> _editRow(AdvRow r) async {
    final nameC = TextEditingController(text: r.name);
    final descC = TextEditingController(text: r.desc);
    final onC = TextEditingController(text: r.onCmd);
    final offC = TextEditingController(text: r.offCmd);
    var icon = r.icon;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('编辑功能'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: nameC,
                  decoration: const InputDecoration(labelText: '名称'),
                ),
                TextField(
                  controller: descC,
                  decoration: const InputDecoration(labelText: '副标题'),
                ),
                const SizedBox(height: 12),
                const Text('图标', style: TextStyle(fontSize: 12)),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final k in _icons.keys)
                      GestureDetector(
                        onTap: () => setD(() => icon = k),
                        child: Container(
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            border: Border.all(
                                color: icon == k
                                    ? _blue
                                    : R1Theme.line),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Icon(_icons[k], size: 18),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: onC,
                  decoration: const InputDecoration(
                    labelText: '开命令',
                    hintText: 'D934,01 01 01 00 00 EC',
                    helperText: '原样发送，不重算校验；留空则只切本地状态',
                  ),
                ),
                TextField(
                  controller: offC,
                  decoration: const InputDecoration(
                    labelText: '关命令',
                    hintText: 'D934,00 00 00 00 00 ED',
                    helperText: '原样发送，不重算校验；留空则只切本地状态',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () {
                  for (final t in [onC.text.trim(), offC.text.trim()]) {
                    if (t.isNotEmpty && parseDebugInput(t) == null) {
                      ScaffoldMessenger.of(ctx)
                          .showSnackBar(SnackBar(content: Text('命令格式无效：$t')));
                      return;
                    }
                  }
                  Navigator.pop(ctx, true);
                },
                child: const Text('保存')),
          ],
        ),
      ),
    );
    if (saved != true || !mounted) return;
    setState(() {
      r.name = nameC.text.trim().isEmpty ? r.name : nameC.text.trim();
      r.desc = descC.text.trim();
      r.icon = icon;
      r.onCmd = onC.text.trim();
      r.offCmd = offC.text.trim();
    });
    await _savePages();
  }

  Future<void> _addRow() async {
    final n = _rows.length;
    setState(() => _rows.add(AdvRow(
          id: 'sw${DateTime.now().microsecond}',
          name: '新功能',
          desc: '',
          icon: 'auto',
          onCmd: '',
          offCmd: '',
        )));
    await _savePages();
    if (mounted) _toast('已新增 1 项（共 ${n + 1} 项）');
  }

  Future<void> _removeRow(AdvRow r) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除功能'),
        content: Text('确定删除「${r.name}」吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              style: FilledButton.styleFrom(backgroundColor: R1Theme.danger),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _rows.remove(r));
    await _savePages();
  }

  Future<void> _move(AdvRow r, int delta) async {
    final i = _rows.indexOf(r);
    final j = i + delta;
    if (i < 0 || j < 0 || j >= _rows.length) return;
    setState(() {
      final t = _rows[i];
      _rows[i] = _rows[j];
      _rows[j] = t;
    });
    await _savePages();
  }

  // ---------- 配置页 ----------
  /// 改名：只改当前页
  Future<void> _renamePage() async {
    final c = TextEditingController(text: _pageName);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('配置页名称'),
        content: TextField(
          controller: c,
          autofocus: true,
          maxLength: 12,
          decoration: const InputDecoration(hintText: '例如 1 / 日常 / 高速'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, c.text.trim()),
              child: const Text('保存')),
        ],
      ),
    );
    if (v == null || v.isEmpty || !mounted) return;
    setState(() => _pages[_pageIdx].name = v);
    await _savePages();
    _toast('已重命名为「$v」');
  }

  void _switchPage(int i) {
    if (i < 0 || i >= _pages.length || i == _pageIdx) return;
    setState(() => _pageIdx = i);
    _savePages();
    _toast('已切换到「${_pages[i].name}」');
  }

  void _addPage() {
    final n = _pages.length + 1;
    setState(() {
      _pages.add(_CfgPage('$n', <AdvRow>[]));
      _pageIdx = _pages.length - 1;
    });
    _savePages();
    _toast('已新增「$n」');
  }

  /// 屏幕正中弹出配置页选择面板
  Future<void> _pickPage() async {
    if (_pages.isEmpty) return;
    final r = await showGeneralDialog<int>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭',
      barrierColor: Colors.black.withValues(alpha: 0.28),
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (ctx, _, __) => Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 40),
          child: Material(
            color: Colors.transparent,
            child: Container(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
              decoration: BoxDecoration(
                color: R1Theme.card,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: R1Theme.line2),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('选择配置页',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: _ink)),
                  const SizedBox(height: 10),
                  for (var i = 0; i < _pages.length; i++)
                    InkWell(
                      onTap: () => Navigator.pop(ctx, i),
                      borderRadius: BorderRadius.circular(10),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 11),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                _pages[i].name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: i == _pageIdx
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: i == _pageIdx ? _blue : _ink),
                              ),
                            ),
                            Text('${_pages[i].rows.length} 项',
                                style: TextStyle(
                                    fontSize: 11.5, color: _sub)),
                            const SizedBox(width: 8),
                            if (i == _pageIdx)
                              Icon(Icons.check_circle,
                                  size: 17, color: _blue)
                            else
                              const SizedBox(width: 17),
                          ],
                        ),
                      ),
                    ),
                  const Divider(height: 14),
                  InkWell(
                    onTap: () => Navigator.pop(ctx, -1),
                    borderRadius: BorderRadius.circular(10),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.add, size: 16, color: _blue),
                          const SizedBox(width: 6),
                          Text('新增配置页',
                              style: TextStyle(fontSize: 13.5, color: _blue)),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (!mounted || r == null) return;
    if (r == -1) {
      _addPage();
    } else {
      _switchPage(r);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    R1Toast.show(context, msg);
  }

  // ---------- 视觉 ----------
  static Color get _bg => R1Theme.bg;
  static Color get _blue => R1Theme.pri;
  static Color get _sub => R1Theme.sub;
  static Color get _ink => R1Theme.main;
  static Color get _line => R1Theme.line;

  static const _icons = <String, IconData>{
    'traffic': Icons.traffic,
    'speed': Icons.speed,
    'autorenew': Icons.autorenew,
    'car': Icons.directions_car,
    'auto': Icons.auto_awesome,
    'bolt': Icons.bolt,
    'tune': Icons.tune,
  };

  Widget _card({required List<Widget> children}) => Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 4),
        decoration: BoxDecoration(
          color: R1Theme.card,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: R1Theme.line2),
        ),
        child: Column(children: children),
      );

  Widget _row(AdvRow r) {
    final on = _state[r.id] ?? false;
    return InkWell(
      onTap: _editing ? () => _editRow(r) : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
        child: Row(
          children: [
            SizedBox(
              width: 26,
              child: Icon(_icons[r.icon] ?? Icons.auto_awesome,
                  size: 22, color: _blue),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          r.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 16.5,
                              height: 1.2,
                              fontWeight: FontWeight.w600,
                              color: _ink),
                        ),
                      ),
                      if (!_editing) ...[
                        const SizedBox(width: 5),
                        GestureDetector(
                          onTap: () => _toast('${r.name} · ${r.desc}\n'
                              '开：${r.onCmd.isEmpty ? '无' : r.onCmd}\n'
                              '关：${r.offCmd.isEmpty ? '无' : r.offCmd}'),
                          child: Icon(Icons.info_outline,
                              size: 15, color: _sub.withValues(alpha: .9)),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(r.desc,
                      style: TextStyle(fontSize: 12.5, color: _sub)),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (_editing) ...[
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.arrow_upward, size: 18),
                onPressed: () => _move(r, -1),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.arrow_downward, size: 18),
                onPressed: () => _move(r, 1),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.delete_outline,
                    size: 18, color: R1Theme.danger),
                onPressed: () => _removeRow(r),
              ),
            ] else
              Transform.scale(
                scale: 0.92,
                child: CupertinoSwitch(
                  value: on,
                  activeTrackColor: _blue,
                  onChanged: (v) => _toggle(r, v),
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: _bg,
      child: Column(
        children: [
          _tabs(),
          Expanded(
            child: _tab == 0
                ? _HoldRing(
                    duration: const Duration(seconds: 1),
                    onComplete: _toggleEdit,
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                      children: [
                        const SizedBox(height: 22),
                        Padding(
                          padding: const EdgeInsets.only(left: 2, bottom: 10),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text('功能',
                                    style: TextStyle(
                                        fontSize: 25,
                                        fontWeight: FontWeight.w700,
                                        color: _ink)),
                              ),
                              if (_editing)
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(
                                      Icons.drive_file_rename_outline,
                                      size: 19,
                                      color: _blue),
                                  onPressed: _renamePage,
                                ),
                              if (_editing)
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(Icons.add_circle_outline,
                                      size: 20, color: _blue),
                                  onPressed: _addRow,
                                ),
                              // 当前配置页：点开 → 屏幕正中弹出选择面板
                              GestureDetector(
                                onTap: _pickPage,
                                child: Container(
                                  padding:
                                      const EdgeInsets.fromLTRB(11, 6, 8, 6),
                                  decoration: BoxDecoration(
                                    color: R1Theme.pri.withValues(alpha: .10),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      ConstrainedBox(
                                        constraints:
                                            const BoxConstraints(maxWidth: 84),
                                        child: Text(
                                          _pageName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontSize: 11.8,
                                              fontWeight: FontWeight.w600,
                                              color: _blue),
                                        ),
                                      ),
                                      const SizedBox(width: 2),
                                      Icon(Icons.expand_more,
                                          size: 15, color: _blue),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              GestureDetector(
                                onTap: _toggleEdit,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 11, vertical: 6),
                                  decoration: BoxDecoration(
                                    color: _editing
                                        ? _blue
                                        : R1Theme.cardSoft,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    _editing ? '长按 1 秒退出' : '编辑',
                                    style: TextStyle(
                                        fontSize: 11.8,
                                        fontWeight: FontWeight.w600,
                                        color: _editing ? Colors.white : _sub),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 6),
                        if (_rows.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 44),
                            child: Text(
                              _editing ? '空白配置页\n点右上角 + 新增功能' : '该配置页暂无功能',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  fontSize: 13, color: _sub, height: 1.7),
                            ),
                          )
                        else
                          _card(
                            children: [
                              for (var i = 0; i < _rows.length; i++) ...[
                                _row(_rows[i]),
                                if (i != _rows.length - 1)
                                  Padding(
                                    padding: const EdgeInsets.only(left: 54),
                                    child: Divider(
                                        height: 1, thickness: 1, color: _line),
                                  ),
                              ],
                            ],
                          ),
                      ],
                    ),
                  )
                : const AdvVolumePanel(),
          ),
        ],
      ),
    );
  }

  Widget _tabs() {
    Widget tab(String label, int index) {
      final on = _tab == index;
      return Expanded(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _tab = index),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: on ? _blue : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: on ? Colors.white : _sub,
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
      child: Container(
        height: 38,
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: R1Theme.cardSoft,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            tab('指令开关', 0),
            tab('音量开关', 1),
          ],
        ),
      ),
    );
  }
}

/// 长按进度圆环：按住累计到时长触发 onComplete，中途松开复位
class _HoldRing extends StatefulWidget {
  final Widget child;
  final Duration duration;
  final VoidCallback onComplete;
  const _HoldRing({
    required this.child,
    required this.duration,
    required this.onComplete,
  });

  @override
  State<_HoldRing> createState() => _HoldRingState();
}

class _HoldRingState extends State<_HoldRing>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: widget.duration,
  )..addStatusListener((s) {
      if (s == AnimationStatus.completed) {
        widget.onComplete();
        _c.reset();
      }
    });

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onLongPressStart: (_) => _c.forward(from: 0),
      onLongPressEnd: (_) {
        if (!_c.isCompleted) _c.reset();
      },
      onLongPressCancel: () => _c.reset(),
      child: Stack(
        children: [
          widget.child,
          Positioned(
            left: 0,
            right: 0,
            bottom: 40,
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: _c,
                builder: (_, __) => _c.value == 0
                    ? const SizedBox.shrink()
                    : Center(
                        child: Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: .06),
                            shape: BoxShape.circle,
                          ),
                          child: SizedBox(
                            width: 56,
                            height: 56,
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                CircularProgressIndicator(
                                  value: _c.value,
                                  strokeWidth: 3,
                                  color: R1Theme.pri,
                                  backgroundColor: R1Theme.card,
                                ),
                                Text(
                                  '${(widget.duration.inMilliseconds * _c.value / 1000).toStringAsFixed(1)}s',
                                  style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: R1Theme.main),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
