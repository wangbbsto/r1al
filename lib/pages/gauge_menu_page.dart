import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// 仪表设置（对齐官方 pages/gaugeMenu）：
/// - 本地存储 key "gauge"（官方 d="gauge"）保存外观/布局/字体/限速/手扶/快显/问候语/背景
/// - 本页只做本地配置，不读写模块 0xAB 快捷指令配置：
///   摄像头联动与安全带条件已移除，0xAB 只由「快捷指令设置」页写入，
///   避免两个页面争同一块 127 槽互相覆盖。
class GaugeMenuPage extends StatefulWidget {
  const GaugeMenuPage({super.key});

  @override
  State<GaugeMenuPage> createState() => _GaugeMenuPageState();
}

class _GaugeMenuPageState extends State<GaugeMenuPage> {
  static const String _storeKey = 'gauge';
  // 配置项（官方 b 数组顺序）
  Map<String, dynamic> _gauge = {};

  static const List<(String, String)> _hudStyleOpts = [
    ('1', '跟随车机'),
    ('0', '跟随App'),
  ];
  static const List<(String, String)> _layoutOpts = [
    ('0', '横屏布局'),
    ('1', '竖屏布局'),
  ];
  static const List<(String, String)> _fontOpts = [
    ('1', '标准'),
    ('1.22', '大'),
    ('1.3', '特大'),
  ];
  static const List<(String, String)> _speedAlertOpts = [
    ('0', '关闭'),
    ('5', '+5km'),
    ('10', '+10km'),
    ('15', '+15km'),
    ('20', '+20km'),
  ];
  static const List<(String, String)> _handsOnOpts = [
    ('0', '开启'),
    ('1', '关闭'),
  ];
  static const List<(String, String)> _leftBottomOpts = [
    ('0', '总里程'),
    ('1', '海拔高度'),
    ('2', '北京时间'),
    ('3', '行驶时间'),
    ('4', '自动循环显示'),
  ];
  static const List<(String, String)> _rightBottomOpts = [
    ('0', '剩余电量'),
    ('1', '剩余里程'),
    ('2', '电池电芯电压'),
    ('3', '动力电池温度'),
    ('4', '自动循环显示'),
  ];
  static const List<String> _delayOpts = ['0', '1', '2', '3', '5', '8', '10'];
  static const List<String> _intervalOpts = ['1', '2', '3', '5'];
  static const List<String> _repeatOpts = ['1', '2', '3', '4', '5'];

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
    setState(() {});
  }

  void _load() {
    _onConn();
    unawaited(_loadStore());
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storeKey, jsonEncode(_gauge));
  }

  /// 启动时异步加载存储（避免 initState 阻塞）
  Future<void> _loadStore() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storeKey);
    if (raw != null && raw.isNotEmpty && mounted) {
      try {
        final m = jsonDecode(raw);
        if (m is Map<String, dynamic>) setState(() => _gauge = m);
      } catch (_) {}
    }
  }

  // ---- 配置变更 ----
  void _setField(String key, Object value, {String? msg}) {
    setState(() => _gauge[key] = value);
    unawaited(_save());
    _toast(msg ?? '仪表设置已保存');
  }

  Future<void> _pick(
      String title, List<(String, String)> opts, void Function(String) onPick,
      {String? selected}) async {
    final v = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: R1Theme.card,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(title,
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w600)),
            ),
            for (final (val, name) in opts)
              ListTile(
                dense: true,
                title: Text(name,
                    style: TextStyle(
                        fontSize: 14,
                        color: val == selected ? R1Theme.pri : null)),
                trailing: val == selected
                    ? const Icon(Icons.check, size: 18, color: Colors.green)
                    : null,
                onTap: () => Navigator.pop(ctx, val),
              ),
          ],
        ),
      ),
    );
    if (v != null) onPick(v);
  }

  void _toggleAutoDoor() {
    final on =
        (int.tryParse('${_gauge['gaugeAutoDriverDoorDelay'] ?? 0}') ?? 0) != 0;
    setState(() => _gauge['gaugeAutoDriverDoorDelay'] = on ? 0 : 3);
    unawaited(_save());
    _toast(on ? '自动开门已关闭' : '自动开门已开启');
  }

  Future<void> _pickSpeedBackground() async {
    final res = await FilePicker.platform.pickFiles(
      type: FileType.image,
      withData: true,
    );
    if (res == null || res.files.isEmpty || !mounted) return;
    final f = res.files.first;
    final dir = Directory('${await _appDocDir()}/speed-ring-background');
    if (!await dir.exists()) await dir.create(recursive: true);
    final ext =
        f.name.contains('.') ? f.name.split('.').last.toLowerCase() : 'jpg';
    final dest = File(
        '${dir.path}/speed-ring-background-${DateTime.now().millisecondsSinceEpoch}.$ext');
    await dest.writeAsBytes(f.bytes!);
    setState(() {
      _gauge['gaugeSpeedBgPath'] = dest.path;
      _gauge['gaugeSpeedBgScale'] = 1.0;
      _gauge['gaugeSpeedBgX'] = 0;
      _gauge['gaugeSpeedBgY'] = 0;
    });
    unawaited(_save());
    _toast('速度环背景已保存');
  }

  void _clearSpeedBackground() {
    final p = '${_gauge['gaugeSpeedBgPath'] ?? ''}';
    if (p.isNotEmpty) {
      try {
        File(p).deleteSync();
      } catch (_) {}
    }
    _gauge.remove('gaugeSpeedBgPath');
    _gauge.remove('gaugeSpeedBgScale');
    _gauge.remove('gaugeSpeedBgX');
    _gauge.remove('gaugeSpeedBgY');
    setState(() {});
    unawaited(_save());
    _toast('速度环背景已移除');
  }

  Future<String> _appDocDir() async {
    final d = await getApplicationDocumentsDirectory();
    return d.path;
  }

  // ---- 问候语 ----
  static const List<String> _defaultGreetings = [
    '长风破浪会有时',
    '轻舟已过万重山',
    '一路清风伴月明'
  ];

  void _editGreeting() {
    final cur = (_gauge['gaugeGreetings'] as List?)?.cast<String>() ??
        List.of(_defaultGreetings);
    final ctrl = TextEditingController(text: cur.join('\n'));
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('仪表问候语'),
        content: TextField(
          controller: ctrl,
          maxLines: 4,
          decoration: const InputDecoration(
            hintText: '每行一条，最多 24 字，空则恢复默认',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
              onPressed: () {
                final lines = ctrl.text
                    .split('\n')
                    .map((e) => e.trim())
                    .where((e) => e.isNotEmpty)
                    .take(4)
                    .map((e) => e.length > 24 ? e.substring(0, 24) : e)
                    .toList();
                setState(() {
                  if (lines.isEmpty) {
                    _gauge.remove('gaugeGreetings');
                  } else {
                    _gauge['gaugeGreetings'] = lines;
                  }
                });
                unawaited(_save());
                Navigator.pop(ctx);
                _toast(lines.isEmpty ? '问候语已恢复默认' : '问候语已保存');
              },
              child: const Text('保存')),
        ],
      ),
    );
  }

  // ---- 恢复默认 ----
  Future<void> _reset() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复默认'),
        content: const Text('确定要将"仪表设置"恢复默认吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('恢复')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _gauge = {});
    unawaited(_save());
    _toast('仪表设置已恢复默认');
  }

  // ---- UI ----
  @override
  Widget build(BuildContext context) {
    final greetings = (_gauge['gaugeGreetings'] as List?)?.cast<String>();
    final speedBg = '${_gauge['gaugeSpeedBgPath'] ?? ''}';
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        title: const Text('仪表设置'),
        actions: [
          TextButton(
            onPressed: _reset,
            child:
                const Text('恢复默认', style: TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // 外观与布局
          _section('外观与布局', [
            _pickTile('HUD外观', '仪表盘深浅色外观来源', _hudStyleOpts, 'gaugeHudStyle',
                '1', 'gaugeHudStyle'),
            _pickTile('HUD布局', '信息在仪表盘上的排布', _layoutOpts, 'gaugeHudLayout', '0',
                'gaugeHudLayout'),
            _pickTile('仪表盘字体大小', '仪表盘文字大小', _fontOpts, 'gaugeHudFontSize', '1',
                'gaugeHudFontSize'),
          ]),
          const SizedBox(height: 12),
          // 显示内容
          _section('显示内容', [
            _pickTile('限速提醒', '超速时的提醒方式', _speedAlertOpts,
                'gaugeSpeedAlertOffset', '0', 'gaugeSpeedAlertOffset'),
            _pickTile('方向盘手扶提示', '车机提示接管时顶部蓝色呼吸条', _handsOnOpts, 'gaugeHandsOn',
                '0', 'gaugeHandsOn'),
            _pickTile('里程模块快显', '左下角信息模块内容', _leftBottomOpts, 'gaugeLeftBottom',
                '0', 'gaugeLeftBottom'),
            _pickTile('剩余模块快显', '右下角信息模块内容', _rightBottomOpts,
                'gaugeRightBottom', '0', 'gaugeRightBottom'),
          ]),
          const SizedBox(height: 12),
          // 自动开门
          _section('自动开门', [
            _switchTile(
              '自动开门',
              '挂 P 挡开门延时触发',
              _toggleAutoDoor,
              on: (int.tryParse('${_gauge['gaugeAutoDriverDoorDelay'] ?? 0}') ??
                      0) !=
                  0,
            ),
            _numTile('首次延时', '${_gauge['gaugeAutoDriverDoorDelay'] ?? 3}',
                _delayOpts, 'gaugeAutoDriverDoorDelay', '秒'),
            _numTile('重复间隔', '${_gauge['gaugeAutoDriverDoorInterval'] ?? 2}',
                _intervalOpts, 'gaugeAutoDriverDoorInterval', '秒'),
            _numTile('触发次数', '${_gauge['gaugeAutoDriverDoorRepeat'] ?? 1}',
                _repeatOpts, 'gaugeAutoDriverDoorRepeat', '次'),
          ]),
          const SizedBox(height: 12),
          // 个性化
          _section('个性化', [
            ListTile(
              dense: true,
              title: const Text('仪表问候语', style: TextStyle(fontSize: 14)),
              subtitle: Text(
                greetings == null
                    ? '默认 3 条'
                    : '共 ${greetings.length} 条 · ${greetings.first}',
                style: const TextStyle(fontSize: 12),
              ),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: _editGreeting,
            ),
            ListTile(
              dense: true,
              title: const Text('速度环背景图片', style: TextStyle(fontSize: 14)),
              subtitle: Text(
                speedBg.isEmpty ? '未设置，将使用默认速度环背景' : '已选择图片',
                style: const TextStyle(fontSize: 12),
              ),
              trailing: speedBg.isEmpty
                  ? const Icon(Icons.chevron_right, size: 18)
                  : TextButton(
                      onPressed: _clearSpeedBackground,
                      child: const Text('移除',
                          style:
                              TextStyle(color: Colors.redAccent, fontSize: 12)),
                    ),
              onTap: _pickSpeedBackground,
            ),
          ]),
        ],
      ),
    );
  }

  Widget _section(String title, List<Widget> children) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Text(title,
                  style: const TextStyle(
                      fontSize: 13, fontWeight: FontWeight.w700)),
            ),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget _pickTile(
    String title,
    String desc,
    List<(String, String)> opts,
    String key,
    String def,
    String labelKey,
  ) {
    final cur = '${_gauge[key] ?? def}';
    final label = opts.firstWhere((e) => e.$1 == cur, orElse: () => (cur, cur));
    return ListTile(
      dense: true,
      title: Text(title, style: const TextStyle(fontSize: 14)),
      subtitle: Text(desc, style: const TextStyle(fontSize: 12)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label.$2,
              style: TextStyle(color: R1Theme.sub, fontSize: 13)),
          const Icon(Icons.chevron_right, size: 18),
        ],
      ),
      onTap: () => _pick(title, opts, (v) => _setField(key, v), selected: cur),
    );
  }

  Widget _switchTile(String title, String desc, VoidCallback? onTap,
      {bool on = false}) {
    return ListTile(
      dense: true,
      title: Text(title, style: const TextStyle(fontSize: 14)),
      subtitle: Text(desc, style: const TextStyle(fontSize: 12)),
      trailing: Switch(
        value: on,
        onChanged: (_) => onTap?.call(),
        activeTrackColor: R1Theme.swon,
      ),
      onTap: onTap,
    );
  }

  Widget _numTile(
      String title, String cur, List<String> opts, String key, String unit) {
    return ListTile(
      dense: true,
      title: Text(title, style: const TextStyle(fontSize: 14)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('$cur $unit',
              style: TextStyle(color: R1Theme.sub, fontSize: 13)),
          const Icon(Icons.chevron_right, size: 18),
        ],
      ),
      onTap: () => _pick(title, opts.map((e) => (e, '$e $unit')).toList(),
          (v) => _setField(key, v),
          selected: cur),
    );
  }

  void _toast(String msg) {
    R1Toast.show(context, msg);
  }
}
