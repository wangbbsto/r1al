import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/ble/ble_service.dart';
import '../core/flavor.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// Tsl控制（独立 App）
///
/// - 连接设备 → 展开扫描列表 → 选中连上 → 收起
/// - 连上后由全局密码弹窗拦 4 位模块握手密码（验证成功记住，不再输入）
/// - 只保留 3 个 D9x 开关，命令写死不可编辑；状态本地持久化
/// - 连接后不主动发送任何命令
class TslControlPage extends StatefulWidget {
  const TslControlPage({super.key});

  @override
  State<TslControlPage> createState() => _TslControlPageState();
}

class _TslControlPageState extends State<TslControlPage> {
  /// 3 个开关：id / 名称 / 开命令 / 关命令
  static const _switches = <(String, String, String, String)>[
    ('tlssc', 'Tlssc', 'D934,01 01 01 00 00 EC', 'D934,00 00 00 00 00 ED'),
    ('lanebar', '打灯变道', 'D93B,01 01 01 00 00 E3', 'D93B,00 00 00 00 00 E2'),
    ('eap', 'Eap', 'D93D,01 01 01 00 00 E5', 'D93D,00 00 00 00 00 E4'),
  ];

  final Map<String, bool> _state = {};
  bool _expanded = false;
  bool _busy = false;
  bool _scanning = false;

  @override
  void initState() {
    super.initState();
    _loadState();
    ble.ble.connected.addListener(_onConn);
  }

  @override
  void dispose() {
    ble.ble.connected.removeListener(_onConn);
    super.dispose();
  }

  void _onConn() {
    if (!mounted) return;
    setState(() {
      if (!ble.ble.isConnected) _expanded = false;
    });
  }

  Future<void> _loadState() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      for (final s in _switches) {
        _state[s.$1] = p.getBool('ctl_sw_${s.$1}') ?? false;
      }
    });
  }

  Future<void> _saveState(String id, bool v) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('ctl_sw_$id', v);
  }

  void _toast(String msg, {bool ok = true}) {
    if (!mounted) return;
    R1Toast.show(context, msg, ok: ok);
  }

  // ---------- 连接 ----------
  Future<void> _openScan() async {
    setState(() => _expanded = true);
    if (_scanning) return;
    setState(() => _scanning = true);
    try {
      await ble.ble.ensureReady();
      await ble.ble.startScan();
    } catch (e) {
      _toast('扫描失败：$e', ok: false);
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _connect(BleDeviceInfo d) async {
    if (_busy) return;
    _busy = true;
    try {
      await ble.ble.stopScan();
      await ble.ble.connect(d);
      // 连上后收起扫描列表
      if (mounted) setState(() => _expanded = false);
    } catch (e) {
      _toast('连接失败：$e', ok: false);
    } finally {
      _busy = false;
    }
  }

  Future<void> _disconnect() async {
    try {
      await ble.ble.disconnect();
    } catch (_) {}
    if (mounted) _toast('已断开连接');
  }

  // ---------- 开关 ----------
  Future<void> _toggle(String id, String name, String onCmd, String offCmd,
      bool target) async {
    if (!ble.ble.isConnected) {
      _toast('请先连接模块', ok: false);
      return;
    }
    if (_busy) return;
    _busy = true;
    setState(() => _state[id] = target);
    await _saveState(id, target);
    final cmd = target ? onCmd : offCmd;
    final bytes = _parse(cmd);
    var ok = false;
    if (bytes != null) {
      try {
        await ble.ble.sendDebugCan((bytes[0] << 8) | bytes[1], bytes.sublist(2));
        await ble.ble.closeDebugChannel();
        ok = true;
      } catch (_) {}
    }
    _busy = false;
    if (!mounted) return;
    _toast(ok ? '$name ${target ? '已开启' : '已关闭'}'
              : '$name 发送失败，已恢复',
        ok: ok);
    if (!ok) {
      setState(() => _state[id] = !target);
      await _saveState(id, !target);
    }
  }

  /// "D934,01 01 01 00 00 EC" → 8 字节
  List<int>? _parse(String s) {
    final parts = s.split(',');
    if (parts.length != 2) return null;
    final id = parts[0].trim();
    if (id.length.isOdd) return null;
    final out = <int>[];
    for (var i = 0; i < id.length; i += 2) {
      final v = int.tryParse(id.substring(i, i + 2), radix: 16);
      if (v == null) return null;
      out.add(v);
    }
    for (final u in parts[1].trim().split(RegExp(r'\s+'))) {
      if (u.isEmpty) continue;
      final v = int.tryParse(u, radix: 16);
      if (v == null || v > 0xFF) return null;
      out.add(v);
    }
    return out.length >= 3 ? out : null;
  }

  // ---------- 视觉 ----------
  static const Color _bg = Color(0xFFF2F2F7);
  static const Color _blue = Color(0xFF1B7BE0);
  static const Color _sub = Color(0xFF8E8E93);
  static const Color _ink = Color(0xFF111114);
  static const Color _line = Color(0xFFE5E5EA);

  Widget _card({required List<Widget> children, EdgeInsets? pad}) => Container(
        width: double.infinity,
        padding: pad ?? const EdgeInsets.symmetric(vertical: 4),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(children: children),
      );

  Widget _connCard() {
    final on = ble.ble.isConnected;
    final dev = ble.ble.deviceName.value;
    return _card(
      pad: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      children: [
        Row(
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: const Color(0xFFE8F1FD),
                borderRadius: BorderRadius.circular(13),
              ),
              child: Icon(on ? Icons.link : Icons.wifi_tethering,
                  size: 26, color: const Color(0xFF3C8DE8)),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    on ? (dev.isEmpty ? '模块已连接' : dev) : '未连接',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 17.5,
                        fontWeight: FontWeight.w600,
                        color: _ink),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: on ? const Color(0xFF34C759) : _sub,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(on ? 'TSL 协议已连接' : '等待设备接入',
                          style: const TextStyle(fontSize: 13, color: _sub)),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          height: 44,
          child: TextButton(
            onPressed: on
                ? _disconnect
                : (_expanded ? () => setState(() => _expanded = false) : _openScan),
            style: TextButton.styleFrom(
              backgroundColor: const Color(0xFFDCEBFB),
              foregroundColor: _blue,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
            ),
            child: Text(
              on
                  ? '断开连接'
                  : (_expanded ? '收起' : '连接设备'),
              style: const TextStyle(
                  fontSize: 15.5, fontWeight: FontWeight.w600),
            ),
          ),
        ),
        if (!on && _expanded) ...[
          const SizedBox(height: 10),
          if (_scanning)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          ValueListenableBuilder(
            valueListenable: ble.ble.scanResults,
            builder: (_, list, __) {
              if (list.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 10),
                  child: Text('未发现设备，稍候或重试',
                      style: TextStyle(fontSize: 12.5, color: _sub)),
                );
              }
              return Column(
                children: [
                  for (final d in list)
                    InkWell(
                      onTap: () => _connect(d),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 2, vertical: 9),
                        child: Row(
                          children: [
                            const Icon(Icons.bluetooth, size: 16),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                d.name.isEmpty ? d.address : d.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 14),
                              ),
                            ),
                            if (_busy)
                              const SizedBox(
                                width: 14,
                                height: 14,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            else
                              const Icon(Icons.chevron_right, size: 18),
                          ],
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ],
    );
  }

  Widget _row((String, String, String, String) s) {
    final (id, name, _, _) = s;
    final on = ble.ble.isConnected;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: on ? _ink : _sub)),
                const SizedBox(height: 3),
                const Text('固定命令，不可编辑',
                    style: TextStyle(fontSize: 12, color: _sub)),
              ],
            ),
          ),
          Switch(
            value: _state[id] ?? false,
            onChanged: on ? (v) => _toggle(id, name, s.$3, s.$4, v) : null,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([
            ble.ble.connected,
            ble.ble.deviceName,
          ]),
          builder: (context, _) => ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 2, bottom: 12),
                child: Text(kAppName,
                    style: const TextStyle(
                        fontSize: 25,
                        fontWeight: FontWeight.w700,
                        color: _ink)),
              ),
              _connCard(),
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.only(left: 2, bottom: 8),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text('功能开关',
                          style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              color: _ink)),
                    ),
                    Text('${_switches.length} 项',
                        style: const TextStyle(fontSize: 12, color: _sub)),
                  ],
                ),
              ),
              _card(
                children: [
                  for (var i = 0; i < _switches.length; i++) ...[
                    _row(_switches[i]),
                    if (i != _switches.length - 1)
                      const Padding(
                        padding: EdgeInsets.only(left: 16),
                        child: Divider(
                            height: 1, thickness: 1, color: _line),
                      ),
                  ],
                ],
              ),
              const SizedBox(height: 14),
              Text(
                ble.ble.isConnected
                    ? '已连接 · 开关状态仅本地记录'
                    : '未连接 · 请先连接设备',
                style: TextStyle(fontSize: 11.5, color: R1Theme.sub),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
