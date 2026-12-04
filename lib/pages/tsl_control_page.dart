import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/ble/ble_service.dart';
import '../core/flavor.dart';
import '../core/ui.dart';

/// Tsl控制（独立 App）
///
/// - 启动 / 进入本页自动回连「最近连接过的设备」，连上即自动握手（0xA0 + 0xA8），
///   不需要用户再点一次；失败静默，留「连接设备」手动入口
/// - 连接卡展示上次设备与上次连接时间（时间来自本地缓存，不再显示底部状态行）
/// - 3 个 D9x 开关带图标与副标题，未连接时不可操作；状态仅本地记录
/// - 连接后不主动发送任何命令
class TslControlPage extends StatefulWidget {
  const TslControlPage({super.key});

  @override
  State<TslControlPage> createState() => _TslControlPageState();
}

class _TslControlPageState extends State<TslControlPage> {
  /// 3 个开关：id / 名称 / 副标题 / 图标 / 开命令 / 关命令
  static const _switches = <_Sw>[
    _Sw(
      id: 'tlssc',
      name: '红绿灯感知',
      sub: '绿灯丝滑起步 Pro',
      icon: Icons.traffic,
      onCmd: 'D934,01 01 01 00 00 EC',
      offCmd: 'D934,00 00 00 00 00 ED',
    ),
    _Sw(
      id: 'lanebar',
      name: '打灯变道',
      // 限速屏蔽与本开关共用同一条开启帧（开 D93B,01 01 01 00 00 E3 / 关 D93B,01 01 00 00 00 E2），
      // 所以不单开一个开关，把「解除限速」写进副标题
      sub: 'Ap状态下打灯自动变道 · 解除限速',
      icon: Icons.autorenew,
      onCmd: 'D93B,01 01 01 00 00 E3',
      offCmd: 'D93B,01 01 00 00 00 E2',
    ),
    _Sw(
      id: 'eap',
      name: 'Eap',
      sub: 'EAP 开关',
      icon: Icons.directions_car,
      onCmd: 'D93D,01 01 01 00 00 E5',
      offCmd: 'D93D,00 00 00 00 00 E4',
    ),
  ];

  final Map<String, bool> _state = {};
  bool _expanded = false;
  bool _busy = false;
  bool _scanning = false;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _loadState();
    ble.ble.loadCached();
    ble.ble.connected.addListener(_onConn);
    // 相对时间每分钟刷新一次，长时间停留也能保持「刚刚 / N 分钟前」准确
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && !ble.ble.isConnected) setState(() {});
    });
    // 进入本页静默回连一次（启动时 app.dart 已经触发过，这里兜住「解锁后进入」）
    Future<void>.delayed(const Duration(milliseconds: 200), () {
      if (mounted) ble.ble.autoConnect();
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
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
        _state[s.id] = p.getBool('ctl_sw_${s.id}') ?? false;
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
    // 手动操作即接管连接，自动回连不再抢
    ble.ble.markUserConnect();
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
    // 用户主动断开后不再自动抢连（否则会被立刻连回来）
    ble.ble.markUserConnect();
    try {
      await ble.ble.disconnect();
    } catch (_) {}
    if (mounted) _toast('已断开连接');
  }

  // ---------- 开关 ----------
  Future<void> _toggle(_Sw s, bool target) async {
    if (!ble.ble.isConnected) {
      _toast('请先连接模块', ok: false);
      return;
    }
    if (_busy) return;
    _busy = true;
    setState(() => _state[s.id] = target);
    await _saveState(s.id, target);
    final cmd = target ? s.onCmd : s.offCmd;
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
    _toast(ok
        ? '${s.name} ${target ? '已开启' : '已关闭'}'
        : '${s.name} 发送失败，已恢复',
        ok: ok);
    if (!ok) {
      setState(() => _state[s.id] = !target);
      await _saveState(s.id, !target);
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
  static const Color _iconBg = Color(0xFFE8F1FD);

  Widget _card({required List<Widget> children, EdgeInsets? pad}) => Container(
        width: double.infinity,
        padding: pad ?? const EdgeInsets.symmetric(vertical: 4),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(children: children),
      );

  /// 相对时间：刚刚 / N 分钟前 / N 小时前 / 昨天 / N 天前
  static String _relTime(int ms) {
    if (ms <= 0) return '';
    final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
    if (d.inSeconds < 60) return '刚刚';
    if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
    if (d.inHours < 24) return '${d.inHours} 小时前';
    if (d.inDays == 1) return '昨天';
    if (d.inDays < 7) return '${d.inDays} 天前';
    return '${d.inDays ~/ 7} 周前';
  }

  Widget _connCard() {
    final on = ble.ble.isConnected;
    final dev = ble.ble.deviceName.value;
    final list = BleService.cachedDevices.value;
    final last = list.isEmpty ? null : list.first;
    // 未连接：优先显示当前选中的设备名，其次显示上次连过的设备名
    final name = on
        ? (dev.isEmpty ? '模块已连接' : dev)
        : (last == null
            ? '未连接'
            : (last.name.isEmpty ? '模块 ${last.tail}' : last.name));
    final subText = on
        ? 'TSL 协议已连接'
        : (last == null
            ? '等待设备接入'
            : (last.lastUsedMs > 0
                ? '上次连接 · ${_relTime(last.lastUsedMs)}'
                : '上次连接过的设备'));
    return _card(
      pad: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      children: [
        Row(
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: _iconBg,
                borderRadius: BorderRadius.circular(13),
              ),
              child: const Icon(Icons.link, size: 26, color: Color(0xFF3C8DE8)),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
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
                      Flexible(
                        child: Text(
                          subText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, color: _sub),
                        ),
                      ),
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
                : (_expanded
                    ? () => setState(() => _expanded = false)
                    : _openScan),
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
              style:
                  const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600),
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

  Widget _row(_Sw s) {
    final on = ble.ble.isConnected;
    final value = _state[s.id] ?? false;
    final color = on ? _ink : _sub;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Row(
        children: [
          Icon(s.icon, size: 22, color: on ? _blue : const Color(0xFFC7C7CC)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(s.name,
                    style: TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w600,
                        color: color)),
                const SizedBox(height: 3),
                Text(s.sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 12.5,
                        color: on ? _sub : const Color(0xFFB0B0B5))),
              ],
            ),
          ),
          Switch(
            value: value,
            onChanged: on ? (v) => _toggle(s, v) : null,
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
            BleService.cachedDevices,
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
                        padding: EdgeInsets.only(left: 50),
                        child:
                            Divider(height: 1, thickness: 1, color: _line),
                      ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一行开关的静态配置
class _Sw {
  final String id;
  final String name;
  final String sub;
  final IconData icon;
  final String onCmd;
  final String offCmd;

  const _Sw({
    required this.id,
    required this.name,
    required this.sub,
    required this.icon,
    required this.onCmd,
    required this.offCmd,
  });
}
