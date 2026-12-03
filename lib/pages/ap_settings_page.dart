import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/settings.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// AP 设置（对齐官方 apHelper 页，走 0xA0 读 / 0xA3 整帧回写）
/// 26 项：免打扰 9 / AP 12 / EAP 5，不含 FSD 组。
/// 与 D93x 调试帧（0xC0）完全无关。
class ApSettingsPage extends StatefulWidget {
  const ApSettingsPage({super.key});

  @override
  State<ApSettingsPage> createState() => _ApSettingsPageState();
}

class _ApSettingsPageState extends State<ApSettingsPage> {
  Uint8List? _buf;
  final Map<String, int> _values = {};
  /// 长按 2 秒强制解锁过的字段（本次页面会话有效）
  final Set<String> _forced = <String>{};
  String _msg = '正在读取模块参数…';
  StreamSubscription? _rx;

  static const _sections = [
    ('免打扰设置', Icons.do_not_disturb_on_outlined),
    ('AP设置', Icons.tune),
    ('EAP设置', Icons.auto_mode),
  ];

  /// 官方固件门槛（v4.3.0=17152 / 4.3.1=17153 / 4.3.2=17154 / 4.3.3=17157）
  /// 这里仅用于界面提示；无法读到 fw_ver 时不做硬锁。
  static const _fwGate = <String, String>{
    'tlssc': 'v4.3.0',
    'hsGate': 'v4.3.0',
    'noaGate': 'v4.3.0',
    'alcOffHighway': 'v4.3.1',
    'dmsCameraOff': 'v4.3.2',
    'visionSpeed': 'v4.3.2',
    'isaSuppress': 'v4.3.2',
    'greenLightGo': 'v4.3.3',
    'euSummon': 'v4.3.3',
    'laneChangeAggressiveness': 'v4.3.3',
    'summonHeartbeatEnable': 'v4.3.3',
    'summonHeartbeatValue': 'v4.3.3',
  };

  @override
  void initState() {
    super.initState();
    _rx = ble.ble.rxFrames.listen(_onFrame);
    ble.ble.connected.addListener(_onConn);
    _loadExact();
    _load();
  }

  @override
  void dispose() {
    _rx?.cancel();
    ble.ble.connected.removeListener(_onConn);
    super.dispose();
  }

  void _onConn() {
    if (!mounted) return;
    setState(() {});
    if (ble.ble.isConnected) _load();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length > 60) _apply(f.data);
  }

  Future<void> _load() async {
    final cached = ble.ble.configBytes;
    if (cached != null && cached.length > 60) _apply(cached);
    if (!ble.ble.isConnected) return;
    try {
      await ble.ble.queryInfo();
    } catch (_) {}
  }

  void _apply(Uint8List buf) {
    final vals = <String, int>{};
    for (final f in _fields()) {
      vals[f.id] = A3Settings.decodeField(buf, f);
    }
    if (!mounted) return;
    setState(() {
      _buf = buf;
      _values
        ..clear()
        ..addAll(vals);
      _msg = '';
    });
  }

  List<SettingsField> _fields() =>
      A3Settings.fields.where((f) => f.group == 'AP设置').toList();

  /// 精确固件版本（来自 OTA 刷机记录 tsl_fwvers[uid]，形如 V4.3.3）
  String _fwExact = '';

  Future<void> _loadExact() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('tsl_fwvers');
      if (raw == null || raw.isEmpty) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final u = ble.ble.uid;
      if (u == null) return;
      final uid = u.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final v = map[uid];
      if (v is String && v.startsWith('V') && mounted) {
        setState(() => _fwExact = v);
      }
    } catch (_) {}
  }

  /// 当前固件版本数值（如 0x4303）；null = 未知，不做硬锁
  /// 优先用精确记录（能区分 4.3.1/4.3.2/4.3.3），其次用 0xA0 帧 byte[2] 的 主.次 版本
  int? _fwCode() {
    if (_fwExact.isNotEmpty) {
      final p = _fwExact.replaceAll('V', '').split('.');
      final a = int.tryParse(p.isNotEmpty ? p[0] : '');
      final b = int.tryParse(p.length > 1 ? p[1] : '');
      final c = int.tryParse(p.length > 2 ? p[2] : '');
      if (a != null && b != null && c != null) {
        return (a << 12) | (b << 8) | c;
      }
    }
    final cfg = ble.ble.configBytes;
    if (cfg == null || cfg.length < 3) return null;
    final b = cfg[2];
    // 0x10 = 官方「版本未知」标志，不硬锁
    if (b == 0 || b == 0x10) return null;
    return (b << 8) & 0xFFFF;
  }

  /// 'v4.3.0' → 0x4300
  static int _verCode(String v) {
    final p = v.replaceAll('v', '').split('.');
    final a = int.tryParse(p.isNotEmpty ? p[0] : '') ?? 0;
    final b = int.tryParse(p.length > 1 ? p[1] : '') ?? 0;
    final c = int.tryParse(p.length > 2 ? p[2] : '') ?? 0;
    return (a << 12) | (b << 8) | c;
  }

  /// 是否被固件门槛锁定（已长按强制解锁的不算）
  bool _gated(String id) {
    final need = _fwGate[id];
    if (need == null) return false;
    final cur = _fwCode();
    if (cur == null) return false;
    if (cur >= _verCode(need)) return false;
    return !_forced.contains(id);
  }

  void _toast(String s) {
    if (!mounted) return;
    R1Toast.show(context, s);
  }

  Future<void> _write(Map<String, int> patches, String label) async {
    if (!ble.ble.isConnected) {
      _toast('请先连接蓝牙');
      return;
    }
    final base = _buf ?? ble.ble.configBytes;
    if (base == null || base.length <= 60) {
      _toast('配置尚未同步，请稍候');
      unawaited(ble.ble.queryInfo());
      return;
    }
    final out = A3Settings.merge(base, patches);
    try {
      await ble.ble.writeParams(out);
      if (!mounted) return;
      setState(() {
        _buf = out;
        for (final e in patches.entries) {
          _values[e.key] = e.value;
        }
      });
      _toast(label);
    } catch (e) {
      _toast('写入失败：$e');
    }
  }

  Future<void> _toggle(SettingsField f, bool on) async {
    if (_gated(f.id)) {
      _toast('需固件 ${_fwGate[f.id]} 以上，长按该行 2 秒可强制开启');
      return;
    }
    final v = on ? f.swOn : f.swOff;
    if ((_values[f.id] ?? f.defaultValue) == v) return;

    // 青春版 EAP：虚拟开关，联动三项（官方 onYouthEapChange）
    if (f.id == 'youthEap') {
      await _write(
        on
            ? {'oneClickOpenAP': 1, 'apAutoOpenType': 3, 'apAutoOpenTime': 0}
            : {'oneClickOpenAP': 0},
        on ? '「青春版EAP」已开启' : '「青春版EAP」已关闭',
      );
      if (mounted) setState(() => _values[f.id] = v);
      return;
    }

    // AP 自动恢复 与 EAP 增强互斥（官方 updateState）
    final patches = <String, int>{f.id: v};
    if (f.id == 'apAutoOpenType' && v > 0) patches['fsd'] = 0;
    if (f.id == 'fsd' && v > 0) patches['apAutoOpenType'] = 0;

    await _write(patches, '「${f.name}」已${on ? '开启' : '关闭'}');
  }

  Future<void> _select(SettingsField f, int val) async {
    if (_gated(f.id)) {
      _toast('需固件 ${_fwGate[f.id]} 以上，长按该行 2 秒可强制开启');
      return;
    }
    if ((_values[f.id] ?? f.defaultValue) == val) return;
    final patches = <String, int>{f.id: val};
    // 方向盘抑制方式选「无感」→ 定时定点免打扰（官方 selectOption）
    if (f.id == 'ModeMDR' && val == 1) patches['time'] = 15;
    await _write(patches, '「${f.name}」已设置');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        title: const Text('AP 设置'),
        backgroundColor: R1Theme.bg,
        elevation: 0,
      ),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: ble.ble.connected,
          builder: (context, _) => ListView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
            children: [
              Text('辅助驾驶参数 · 免打扰 / AP / EAP',
                  style: TextStyle(fontSize: 12.5, color: R1Theme.sub)),
              if (_msg.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(_msg,
                      style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                ),
              for (final s in _sections) ...[
                const SizedBox(height: 14),
                _card(s.$1, s.$2),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 官方 sections[].items 顺序（页面按此渲染，与小程序一致）
  static const _order = <String, List<String>>{
    '免打扰设置': [
      'dmsCameraOff',
      'isaSuppress',
      'visionSpeed',
      'automdr',
      'ModeMDR',
      'time',
      'jg',
      'jj',
      'lr',
    ],
    'AP设置': [
      'tlssc',
      'hsGate',
      'noaGate',
      'greenLightGo',
      'alcOffHighway',
      'youthEap',
      'oneClickOpenAP',
      'apAutoOpenType',
      'apAutoOpenTime',
      'apHighBeam',
      'apOverspeedExit',
      'OffAPAutoWiper',
    ],
    'EAP设置': [
      'fsd',
      'euSummon',
      'laneChangeAggressiveness',
      'summonHeartbeatEnable',
      'summonHeartbeatValue',
    ],
  };

  Widget _card(String section, IconData icon) {
    final order = _order[section] ?? const <String>[];
    // rand 是「滚轮操作时间」的二级开关，不单独成行、不计入项数
    final items = _fields()
        .where((f) => f.section == section && f.id != 'rand')
        .toList()
      ..sort((a, b) {
        final ia = order.indexOf(a.id), ib = order.indexOf(b.id);
        return (ia < 0 ? 999 : ia).compareTo(ib < 0 ? 999 : ib);
      });
    return Container(
      decoration: BoxDecoration(
        color: R1Theme.card,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
            child: Row(
              children: [
                Icon(icon, size: 18, color: R1Theme.pri),
                const SizedBox(width: 7),
                Text(section,
                    style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: R1Theme.main)),
                const Spacer(),
                Text('${items.length} 项',
                    style: TextStyle(fontSize: 11.5, color: R1Theme.sub)),
              ],
            ),
          ),
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0)
              Divider(
                  height: 1, indent: 14, endIndent: 14, color: R1Theme.line),
            _row(items[i]),
            if (items[i].id == 'time') _randLine(),
          ],
        ],
      ),
    );
  }

  /// 「滚轮操作时间」下的二级开关：时间随机
  Widget _randLine() {
    final rs = _fields().where((x) => x.id == 'rand').toList();
    if (rs.isEmpty) return const SizedBox.shrink();
    final f = rs.first;
    final on = ble.ble.isConnected;
    final v = _values[f.id] ?? f.defaultValue;
    return Padding(
      padding: const EdgeInsets.fromLTRB(30, 0, 12, 6),
      child: Row(
        children: [
          Icon(Icons.subdirectory_arrow_right,
              size: 13, color: R1Theme.sub.withValues(alpha: .7)),
          const SizedBox(width: 3),
          Expanded(
            child: Text('时间随机',
                style: TextStyle(
                    fontSize: 12.2,
                    color: on ? R1Theme.main : R1Theme.sub)),
          ),
          Transform.scale(
            scale: .82,
            child: Switch(
              value: v == f.swOn,
              onChanged: on ? (b) => _toggle(f, b) : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _row(SettingsField f) {
    final on = ble.ble.isConnected;
    final v = _values[f.id] ?? f.defaultValue;
    final gated = _gated(f.id);
    final need = _fwGate[f.id];
    final body = Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(f.name,
                        style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: on ? R1Theme.main : R1Theme.sub)),
                    if (_descText(f).isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(_descText(f),
                            style: TextStyle(
                                fontSize: 11.8, color: R1Theme.sub)),
                      ),
                    if (_fwGate[f.id] != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Text(_gateText(f),
                            style: TextStyle(
                                fontSize: 11.8, color: R1Theme.sub)),
                      ),
                  ],
                ),
              ),
              if (f.isSwitch) ...[
                const SizedBox(width: 8),
                Switch(
                  value: v == f.swOn,
                  onChanged: on ? (b) => _toggle(f, b) : null,
                ),
              ],
            ],
          ),
          if (!f.isSwitch)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final (val, name) in f.options)
                    GestureDetector(
                      onTap: on ? () => _select(f, val) : null,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 6),
                        decoration: BoxDecoration(
                          color: v == val
                              ? R1Theme.pri.withValues(alpha: .14)
                              : Colors.transparent,
                          border: Border.all(
                            color: v == val
                                ? R1Theme.pri
                                : R1Theme.line,
                          ),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(
                          name,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: v == val
                                ? FontWeight.w700
                                : FontWeight.w400,
                            color: on
                                ? (v == val ? R1Theme.pri : R1Theme.main)
                                : R1Theme.sub,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
    if (need == null || !gated) return body;
    // 版本不足：界面同样常亮，只在灰字里标明要求；长按 2 秒静默解锁
    return _HoldRing(
      onComplete: () {
        setState(() => _forced.add(f.id));
        _toast('已强制解锁「${f.name}」（固件 ${_fwCodeText()}）');
      },
      child: body,
    );
  }

  /// 描述行：去掉原文里的「（需固件…）」，版本要求单独成行
  String _descText(SettingsField f) =>
      f.desc.replaceAll(RegExp(r'[（(]需固件[^）)]*[）)]'), '').trim();

  /// 固件要求行（灰字，单独一行）
  String _gateText(SettingsField f) =>
      '需固件 ${_fwGate[f.id]!.replaceAll('v', '')} 以上';

  String _fwCodeText() {
    final v = _fwCode();
    if (v == null) return '未知';
    return 'V${(v >> 12) & 15}.${(v >> 8) & 15}.${v & 0xFF}';
  }
}

/// 长按 2 秒进度圆环：按住累计满 2s 触发 onComplete，中途松开复位
class _HoldRing extends StatefulWidget {
  final Widget child;
  final VoidCallback onComplete;
  const _HoldRing({required this.child, required this.onComplete});

  @override
  State<_HoldRing> createState() => _HoldRingState();
}

class _HoldRingState extends State<_HoldRing>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(seconds: 2))
    ..addStatusListener((st) {
      if (st == AnimationStatus.completed) widget.onComplete();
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
        alignment: Alignment.centerRight,
        children: [
          widget.child,
          Positioned(
            right: 6,
            child: AnimatedBuilder(
              animation: _c,
              builder: (_, __) => _c.value == 0
                  ? const SizedBox.shrink()
                  : SizedBox(
                      width: 26,
                      height: 26,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          CircularProgressIndicator(
                            value: _c.value,
                            strokeWidth: 2,
                            color: R1Theme.pri,
                          ),
                          Text('${(_c.value * 2).toStringAsFixed(1)}s',
                              style: const TextStyle(fontSize: 8)),
                        ],
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
