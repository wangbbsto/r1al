import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/shortcut.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// 仪表设置（对齐官方 pages/gaugeMenu）：
/// - 本地存储 key "gauge"（官方 d="gauge"）保存外观/布局/字体/限速/手扶/快显/问候语/背景
/// - 模块写入项（0xAB 快捷指令配置 256B）：
///   低速自动摄像头（gaugeAutoCameraTrigger，官方 21E95690）
///   转向灯全屏摄像头（gaugeTurnCameraEnabled，官方 D918C0B0）
///   转向交替闪（gaugeTurnAlternationEnabled + 循环/单拍/左右节拍，官方 D918C0B0 新协议）
///   安全带未系条件（gaugeAutoDriverDoorSeatbeltRequired，官方 551C9D94）
class GaugeMenuPage extends StatefulWidget {
  const GaugeMenuPage({super.key});

  @override
  State<GaugeMenuPage> createState() => _GaugeMenuPageState();
}

class _GaugeMenuPageState extends State<GaugeMenuPage> {
  static const String _storeKey = 'gauge';
  static const List<int> _speedChain = [139, 140, 141, 142, 143, 144]; // 车速事件链
  static const List<int> _speedSelectable = [139, 140, 141, 142, 143]; // 可选触发档
  static const List<int> _turnEvents = [106, 107, 109]; // 左/右转向开 + 转向灯关
  static const List<int> _seatbeltBtns = [118, 119]; // 主驾安全带系好/解开

  // 配置项（官方 b 数组顺序）
  Map<String, dynamic> _gauge = {};
  bool _busy = false; // 模块写入中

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
  static const List<(String, String)> _cameraTriggerOpts = [
    ('0', '关闭'),
    ('139', '车速 5-10'),
    ('140', '车速 15-20'),
    ('141', '车速 25-30'),
    ('142', '车速 35-40'),
    ('143', '车速 45-50'),
  ];
  static const List<String> _delayOpts = ['0', '1', '2', '3', '5', '8', '10'];
  static const List<String> _intervalOpts = ['1', '2', '3', '5'];
  static const List<String> _repeatOpts = ['1', '2', '3', '4', '5'];
  static const List<String> _loopOpts = ['1', '2', '3', '4', '5'];
  static const List<String> _intervalMsOpts = [
    '300',
    '500',
    '800',
    '1000',
    '1200',
    '1500',
    '2000'
  ];
  static const List<String> _beatOpts = ['1', '2', '3', '4', '5'];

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

  // ---- 0xAB 快捷指令配置读写 ----
  Future<Uint8List?> _readCfg() async {
    if (!ble.ble.isConnected) {
      _toast('请先连接蓝牙');
      return null;
    }
    final c = Completer<Uint8List>();
    final sub = ble.ble.rxFrames.listen((f) {
      if (f.type == Op.shortcutCfg &&
          f.data.length == ShortcutCodec.configLen) {
        if (!c.isCompleted) c.complete(f.data);
      }
    });
    try {
      await ble.ble.send(Op.shortcutCfg, const [0x02]);
      return await c.future.timeout(const Duration(seconds: 6));
    } on TimeoutException {
      _toast('模块配置读取超时，请重试');
      return null;
    } catch (e) {
      _toast('读取模块配置失败：$e');
      return null;
    } finally {
      await sub.cancel();
    }
  }

  /// 官方流程：读 256B → transform(base) → 写回 → 提示
  Future<void> _writeModule(
    Uint8List Function(Uint8List base) transform,
    String successMsg, {
    String? busyMsg,
  }) async {
    if (_busy) {
      _toast(busyMsg ?? '正在同步模块配置，请稍候');
      return;
    }
    final base = await _readCfg();
    if (base == null) return;
    setState(() => _busy = true);
    try {
      final bytes = transform(base);
      await ble.ble.send(Op.shortcutCfg, bytes);
      _toast(successMsg);
    } catch (e) {
      _toast('配置写入失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 低速摄像头（官方 21E95690：CAMERA_OPEN=119 / CLOSE=118 / POSITIVE=149 / 链 139-144）
  Uint8List _cameraEnabled(Uint8List base, int trigger) {
    if (!_speedSelectable.contains(trigger)) {
      throw ArgumentError('相机快捷键：触发档位参数无效，未写入模块');
    }
    final entries = ShortcutCodec.parseEntries(base)
        .where((e) => e.btn != 149 && !_speedChain.contains(e.btn))
        .toList();
    final idx = _speedChain.indexOf(trigger);
    return ShortcutCodec.buildBytes([
      ...entries,
      const ShortcutEntry(0, 149, 119), // 车速>0 → 摄像头开
      for (var i = 0; i < _speedChain.length; i++)
        ShortcutEntry(0, _speedChain[i], i <= idx ? 119 : 118),
    ], base);
  }

  Uint8List _cameraDisabled(Uint8List base) {
    final entries = ShortcutCodec.parseEntries(base)
        .where((e) => e.btn != 149 && !_speedChain.contains(e.btn))
        .toList();
    return ShortcutCodec.buildBytes(entries, base);
  }

  // 转向灯全屏摄像头（官方 D918C0B0：106/107→119 开、109→118 关）
  Uint8List _turnEnabled(Uint8List base) {
    final entries = ShortcutCodec.parseEntries(base)
        .where((e) => !_turnEvents.contains(e.btn))
        .toList();
    return ShortcutCodec.buildBytes([
      ...entries,
      const ShortcutEntry(0, 106, 119),
      const ShortcutEntry(0, 107, 119),
      const ShortcutEntry(0, 109, 118),
    ], base);
  }

  Uint8List _turnDisabled(Uint8List base) {
    final entries = ShortcutCodec.parseEntries(base)
        .where((e) => !_turnEvents.contains(e.btn))
        .toList();
    return ShortcutCodec.buildBytes(entries, base);
  }

  // 安全带未系条件（官方 551C9D94：118→181 系好通知 / 119→182 解开通知）
  Uint8List _seatbeltEnabled(Uint8List base) {
    final entries = ShortcutCodec.parseEntries(base)
        .where((e) => !_seatbeltBtns.contains(e.btn))
        .toList();
    return ShortcutCodec.buildBytes([
      ...entries,
      const ShortcutEntry(0, 118, 181),
      const ShortcutEntry(0, 119, 182),
    ], base);
  }

  Uint8List _seatbeltDisabled(Uint8List base) {
    final entries = ShortcutCodec.parseEntries(base)
        .where((e) => !_seatbeltBtns.contains(e.btn))
        .toList();
    return ShortcutCodec.buildBytes(entries, base);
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

  void _toggleCamera() {
    final cur = int.tryParse('${_gauge['gaugeAutoCameraTrigger'] ?? 0}') ?? 0;
    if (cur == 0) {
      _pick('低速自动摄像头触发档位', _cameraTriggerOpts, (v) {
        final t = int.parse(v);
        setState(() => _gauge['gaugeAutoCameraTrigger'] = t);
        unawaited(_save());
        unawaited(_writeModule((b) => _cameraEnabled(b, t),
            t == 0 ? '低速摄像头快捷指令已移除' : '低速摄像头快捷指令已写入模块'));
      }, selected: '$cur');
    } else {
      setState(() => _gauge['gaugeAutoCameraTrigger'] = 0);
      unawaited(_save());
      unawaited(_writeModule(_cameraDisabled, '低速摄像头快捷指令已移除'));
    }
  }

  void _toggleTurnCamera() {
    final on =
        (int.tryParse('${_gauge['gaugeTurnCameraEnabled'] ?? 0}') ?? 0) != 0;
    if (on) {
      // 开启时若交替闪开 → 关交替闪（官方互斥）
      final altOn =
          (int.tryParse('${_gauge['gaugeTurnAlternationEnabled'] ?? 0}') ??
                  0) !=
              0;
      setState(() {
        _gauge['gaugeTurnCameraEnabled'] = 0;
        if (altOn) _gauge['gaugeTurnAlternationEnabled'] = 0;
      });
      unawaited(_save());
      unawaited(_writeModule(
          altOn ? (b) => _turnDisabled(_turnDisabled(b)) : _turnDisabled,
          '转向灯全屏摄像头规则已移除'));
    } else {
      setState(() => _gauge['gaugeTurnCameraEnabled'] = 1);
      unawaited(_save());
      unawaited(_writeModule(_turnEnabled, '转向灯全屏摄像头已写入模块'));
    }
  }

  void _toggleAlternation() {
    final on =
        (int.tryParse('${_gauge['gaugeTurnAlternationEnabled'] ?? 0}') ?? 0) !=
            0;
    if (on) {
      final camOn =
          (int.tryParse('${_gauge['gaugeTurnCameraEnabled'] ?? 0}') ?? 0) != 0;
      setState(() {
        _gauge['gaugeTurnAlternationEnabled'] = 0;
        if (camOn) _gauge['gaugeTurnCameraEnabled'] = 0;
      });
      unawaited(_save());
      unawaited(_writeModule(
          camOn ? (b) => _turnDisabled(_turnDisabled(b)) : _turnDisabled,
          '转向交替闪已关闭'));
    } else {
      setState(() => _gauge['gaugeTurnAlternationEnabled'] = 1);
      unawaited(_save());
      unawaited(_writeModule(_turnEnabled, '转向交替闪已开启'));
    }
  }

  void _toggleSeatbelt() {
    final on = (int.tryParse(
                '${_gauge['gaugeAutoDriverDoorSeatbeltRequired'] ?? 0}') ??
            0) !=
        0;
    if (on) {
      setState(() => _gauge['gaugeAutoDriverDoorSeatbeltRequired'] = 0);
      unawaited(_save());
      unawaited(_writeModule(_seatbeltDisabled, '安全带未系条件已关闭'));
    } else {
      setState(() => _gauge['gaugeAutoDriverDoorSeatbeltRequired'] = 1);
      unawaited(_save());
      unawaited(_writeModule(_seatbeltEnabled, '安全带未系条件已开启'));
    }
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
    final camOn =
        (int.tryParse('${_gauge['gaugeAutoCameraTrigger'] ?? 0}') ?? 0) != 0;
    final turnOn =
        (int.tryParse('${_gauge['gaugeTurnCameraEnabled'] ?? 0}') ?? 0) != 0;
    if (camOn || turnOn) {
      // 官方：恢复默认同时清掉模块摄像头配置
      setState(() {
        _gauge = {};
        _gauge['gaugeAutoCameraTrigger'] = 0;
        _gauge['gaugeTurnCameraEnabled'] = 0;
      });
      unawaited(_save());
      unawaited(
          _writeModule((b) => _turnDisabled(_cameraDisabled(b)), '仪表设置已恢复默认'));
    } else {
      setState(() => _gauge = {});
      unawaited(_save());
      _toast('仪表设置已恢复默认');
    }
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
            onPressed: _busy ? null : _reset,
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
          // 摄像头联动（写模块）
          _section('摄像头联动（写入模块）', [
            _switchTile(
              '低速自动摄像头',
              _cameraTriggerLabel(),
              (_busy ? null : _toggleCamera),
            ),
            _switchTile(
                '转向灯全屏摄像头', '开启时转向交替闪将关闭', _busy ? null : _toggleTurnCamera,
                on: (int.tryParse('${_gauge['gaugeTurnCameraEnabled'] ?? 0}') ??
                        0) !=
                    0),
            _switchTile(
                '转向交替闪', '开启时转向灯全屏摄像头将关闭', _busy ? null : _toggleAlternation,
                on: (int.tryParse(
                            '${_gauge['gaugeTurnAlternationEnabled'] ?? 0}') ??
                        0) !=
                    0),
            if ((int.tryParse(
                        '${_gauge['gaugeTurnAlternationEnabled'] ?? 0}') ??
                    0) !=
                0) ...[
              _numTile(
                  '循环次数',
                  '${_gauge['gaugeTurnAlternationLoopCount'] ?? 1}',
                  _loopOpts,
                  'gaugeTurnAlternationLoopCount',
                  '次'),
              _numTile(
                  '单拍时间',
                  '${_gauge['gaugeTurnAlternationIntervalMs'] ?? 800}',
                  _intervalMsOpts,
                  'gaugeTurnAlternationIntervalMs',
                  'ms'),
              _numTile(
                  '左侧节拍',
                  '${_gauge['gaugeTurnAlternationLeftBeatCount'] ?? 1}',
                  _beatOpts,
                  'gaugeTurnAlternationLeftBeatCount',
                  '拍'),
              _numTile(
                  '右侧节拍',
                  '${_gauge['gaugeTurnAlternationRightBeatCount'] ?? 1}',
                  _beatOpts,
                  'gaugeTurnAlternationRightBeatCount',
                  '拍'),
            ],
          ]),
          const SizedBox(height: 12),
          // 自动开门
          _section('自动开门', [
            _switchTile(
              '自动开门',
              '挂 P 挡开门延时触发',
              _busy ? null : _toggleAutoDoor,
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
            _switchTile(
                '安全带未系条件', '安全带未系时跳过自动开门（写模块）', _busy ? null : _toggleSeatbelt,
                on: (int.tryParse(
                            '${_gauge['gaugeAutoDriverDoorSeatbeltRequired'] ?? 0}') ??
                        0) !=
                    0),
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
          const SizedBox(height: 16),
          if (_busy)
            const Center(
                child: Text('正在同步模块配置…',
                    style: TextStyle(color: Colors.grey, fontSize: 12))),
        ],
      ),
    );
  }

  String _cameraTriggerLabel() {
    final t = int.tryParse('${_gauge['gaugeAutoCameraTrigger'] ?? 0}') ?? 0;
    if (t == 0) return '关闭';
    final o = _cameraTriggerOpts.firstWhere((e) => int.parse(e.$1) == t,
        orElse: () => ('0', '关闭'));
    return '车速 ${o.$2.replaceAll('车速 ', '')} 触发';
    // (lint: 保持可读)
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
              style: const TextStyle(color: Colors.grey, fontSize: 13)),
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
              style: const TextStyle(color: Colors.grey, fontSize: 13)),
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
