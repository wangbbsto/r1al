import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/proto/blehost.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';
import 'widgets/ble_page_chrome.dart';

/// 蓝牙配对（0xF0，对齐小程序 pages/bleHost）：
/// 进入即自动搜索 + 每秒查询已配对；搜索结果 200ms 合批、按 MAC 去重、
/// 过滤已配对设备；连接/删除命令严格按 [UID][cmd][addrType][mac6][name24]。
class BleHostPage extends StatefulWidget {
  const BleHostPage({super.key});

  @override
  State<BleHostPage> createState() => _BleHostPageState();
}

class _BleHostPageState extends State<BleHostPage> {
  Uint8List? _uid;
  List<BleHostDevice> _devices = [];
  List<BleHostDevice> _found = [];
  String _msg = '等待蓝牙业务连接';
  String? _status;
  bool _searching = false;
  bool _loading = false;
  bool _sessionStarted = false;

  StreamSubscription? _rxSub;
  Timer? _pollTimer;
  Timer? _uidTimer;
  Timer? _connectTimer;
  Timer? _stopTimer;
  Timer? _findFlushTimer;

  bool _connectLock = false;
  bool _connectPending = false;
  Map<String, BleHostDevice> _findCache = {};
  bool _pendingLoading = false;
  String? _pendingFindName;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    ble.ble.connected.addListener(_onConnState);
    _uid = ble.ble.uid;
    _onConnState();
  }

  @override
  void dispose() {
    ble.ble.connected.removeListener(_onConnState);
    _offPage();
    _rxSub?.cancel();
    _uidTimer?.cancel();
    super.dispose();
  }

  Map<String, BleHostDevice> get _bondMap => {
        for (final d in _devices) d.mac: d,
      };

  void _onConnState() {
    if (!mounted) return;
    if (!ble.ble.isConnected) {
      _offPage();
      setState(() {
        _msg = '请先到蓝牙页连接模块';
        _loading = false;
        _searching = false;
      });
      return;
    }
    if (!_sessionStarted) _startSession();
  }

  void _startSession() {
    if (_sessionStarted || !ble.ble.isConnected) return;
    _uid ??= ble.ble.uid;
    if (_uid == null) {
      _requestUid();
      return;
    }
    _sessionStarted = true;
    setState(() {
      _msg = '模块主机已连接，正在同步搜索和已配对列表';
    });
    _startPolling();
    _startFind(auto: true);
  }

  void _requestUid() {
    _uidTimer?.cancel();
    _uidTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && _uid == null) setState(() => _msg = '读取 UID 超时');
    });
    ble.ble.send(Op.queryInfo, const []).catchError((e) {
      if (mounted) setState(() => _msg = '读取 UID 失败：$e');
    });
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length >= 18 && _uid == null) {
      _uidTimer?.cancel();
      _uid = BleHostCodec.uidOf(f.data);
      if (mounted) setState(() {});
      _startSession();
      return;
    }
    if (f.type != Op.bleHost) return;
    final r = BleHostCodec.parse(f.data);
    if (r == null) return;
    if (r.type == 3) {
      _applySearch(r);
    } else if (r.type == 4) {
      _applyBond(r);
    } else if (r.type == 6) {
      _applyStatus(r);
    }
  }

  // ---------------- 搜索结果：200ms 合批 + MAC 去重 + 过滤已配对 ----------------
  void _applySearch(
      ({
        int type,
        List<BleHostDevice> devices,
        String? status,
        int? code,
        bool loading
      }) r) {
    _pendingLoading = r.loading;
    if (r.devices.isEmpty) {
      _scheduleFindFlush();
      return;
    }
    final d = r.devices.first;
    if (d.mac == '00:00:00:00:00:00' || _bondMap.containsKey(d.mac)) {
      _scheduleFindFlush();
      return;
    }
    final old = _findCache[d.mac];
    _findCache[d.mac] = BleHostDevice(
      d.mac,
      (old != null && old.name.isNotEmpty && old.name != '未命名蓝牙设备')
          ? old.name
          : d.name,
      d.rssi,
      d.addrType,
      d.battery,
      nameBytes: d.nameBytes ?? old?.nameBytes,
    );
    _pendingFindName = d.name;
    _scheduleFindFlush();
  }

  void _scheduleFindFlush() {
    if (_findFlushTimer != null) return;
    _findFlushTimer = Timer(const Duration(milliseconds: 200), () {
      _findFlushTimer = null;
      if (!mounted) return;
      final list = _findCache.values.toList()
        ..sort((a, b) => b.rssi.compareTo(a.rssi));
      final pending = _pendingLoading;
      final foundName = _pendingFindName;
      _findCache = {};
      _pendingLoading = false;
      _pendingFindName = null;
      setState(() {
        _found = list;
        _loading = pending;
        _msg = foundName != null
            ? '发现 $foundName'
            : (pending ? '正在搜索外部蓝牙按钮' : '搜索已结束');
      });
    });
  }

  void _cancelFindFlush() {
    _findFlushTimer?.cancel();
    _findFlushTimer = null;
    _pendingLoading = false;
    _pendingFindName = null;
    _findCache = {};
  }

  void _applyBond(
      ({
        int type,
        List<BleHostDevice> devices,
        String? status,
        int? code,
        bool loading
      }) r) {
    _cancelFindFlush();
    final bonded = {for (final d in r.devices) d.mac};
    setState(() {
      _devices = r.devices;
      _found = _found.where((d) => !bonded.contains(d.mac)).toList();
      _loading = r.loading;
      _msg = r.devices.isEmpty ? '暂无已配对设备' : '已配对 ${r.devices.length} 个设备';
    });
  }

  void _applyStatus(
      ({
        int type,
        List<BleHostDevice> devices,
        String? status,
        int? code,
        bool loading
      }) r) {
    if (_connectPending) _endConnect();
    final code = r.code ?? -1;
    setState(() {
      _status = r.status;
      _loading = r.loading;
      _msg = '模块返回状态码 $code';
    });
    _toast(r.status ?? '操作完成');
    // 1=连接成功 / 4=删除成功 → 立即刷新配对列表
    if (code == 1 || code == 4) _queryBondList();
  }

  // ---------------- 搜索 / 轮询 ----------------
  void _startFind({bool auto = false}) {
    if (!_ensureReady()) return;
    _cancelFindFlush();
    setState(() {
      _searching = true;
      _loading = true;
      _found = [];
      _msg = auto ? '已自动开启搜索' : '正在搜索外部蓝牙按钮';
    });
    _send(BleHostCodec.actions['find']!);
  }

  void _stopFind() {
    if (!_ensureReady()) return;
    _send(BleHostCodec.actions['stop']!);
    setState(() {
      _searching = false;
      _loading = false;
      _msg = '搜索已停止';
    });
  }

  void _startPolling() {
    _pollTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      _queryBondList();
    });
    _queryBondList();
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _queryBondList() {
    if (!ble.ble.isConnected || _uid == null) return;
    _send(BleHostCodec.actions['query']!);
  }

  Future<void> _send(int action, {Uint8List? payload}) async {
    final uid = _uid;
    if (uid == null) return;
    try {
      await ble.ble
          .send(Op.bleHost, payload ?? BleHostCodec.createCommand(uid, action));
    } catch (e) {
      if (mounted) setState(() => _msg = '指令发送失败：$e');
    }
  }

  bool _ensureReady() {
    if (ble.ble.isConnected && _uid != null) return true;
    _toast('请先连接蓝牙模块');
    if (mounted) {
      setState(() {
        _msg = '等待蓝牙业务连接';
      });
    }
    return false;
  }

  // ---------------- 连接 / 删除 ----------------
  Future<void> _connect(BleHostDevice d) async {
    if (!_ensureReady()) return;
    if (_connectLock) {
      _toast('正在连接设备，请稍候…');
      return;
    }
    final hit = _found.where((e) => e.mac == d.mac).toList();
    if (hit.isEmpty) {
      _toast('未找到待连接设备');
      return;
    }
    final target = hit.first;
    final wasSearching = _searching;
    _connectLock = true;
    _connectPending = true;
    _cancelFindFlush();
    _clearConnectTimers();
    setState(() {
      _loading = false;
      _searching = false;
      _msg = '正在连接外部蓝牙按钮';
      _status = '正在连接外部蓝牙按钮';
    });
    if (wasSearching) {
      await _send(BleHostCodec.actions['stop']!);
      _stopTimer = Timer(const Duration(milliseconds: 500), () {
        _doConnect(target);
      });
    } else {
      _doConnect(target);
    }
  }

  void _doConnect(BleHostDevice d) {
    final uid = _uid;
    if (uid == null) return;
    _clearConnectTimers();
    _connectPending = true;
    setState(() {
      _msg = '正在连接外部蓝牙按钮';
      _status = '${d.name} / ${d.mac}';
    });
    _connectTimer = Timer(const Duration(seconds: 30), () {
      if (!_connectPending) return;
      _endConnect();
      if (mounted) {
        setState(() {
          _msg = '连接失败：模块 30s 无响应';
          _status = '连接失败：模块 30s 无响应';
        });
      }
      _toast('连接失败：模块 30s 无响应');
    });
    _send(BleHostCodec.actions['connect']!,
        payload:
            BleHostCodec.buildConnectCommand(uid, d, nameBytes: d.nameBytes));
  }

  void _endConnect() {
    _connectLock = false;
    _connectPending = false;
    _clearConnectTimers();
  }

  void _clearConnectTimers() {
    _stopTimer?.cancel();
    _stopTimer = null;
    _connectTimer?.cancel();
    _connectTimer = null;
  }

  Future<void> _delete(BleHostDevice d) async {
    if (!_ensureReady()) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除配对'),
        content: Text('确定要删除 ${d.name} 吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _devices = _devices.where((e) => e.mac != d.mac).toList();
      _msg = '正在删除已配对设备';
      _status = d.mac;
    });
    await _send(BleHostCodec.actions['delete']!,
        payload: BleHostCodec.buildDeleteCommand(_uid!, d));
    _queryBondList();
  }

  void _offPage() {
    _sessionStarted = false;
    _stopPolling();
    _cancelFindFlush();
    _clearConnectTimers();
    _connectLock = false;
    _connectPending = false;
    if (ble.ble.isConnected && _uid != null) {
      _send(BleHostCodec.actions['stop']!);
    }
  }

  void _toast(String m) {
    if (mounted) R1Toast.show(context, m);
  }

  String get _headerSub {
    if (!ble.ble.isConnected) return '请先到蓝牙页连接模块';
    if (_uid == null) return '正在读取模块 UID';
    if (_searching) return '已自动开启搜索';
    if (_loading) return '正在同步已配对设备';
    return '模块主机已连接';
  }

  Widget _sectionTitle(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 22, 16, 0),
        child: Text(text,
            style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: R1Theme.main)),
      );

  Widget _emptyText(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 26, 16, 34),
        child: Center(
          child: Text(text,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, color: R1Theme.sub)),
        ),
      );

  Widget _searchCard() {
    final chip = _searching ? '搜索中' : (_loading ? '同步中' : '待搜索');
    final title =
        _searching ? '正在搜索外部蓝牙按钮' : (_loading ? '正在同步已配对设备' : '搜索外部蓝牙按钮');
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      decoration: BoxDecoration(
        color: R1Theme.isDark
            ? R1Theme.card.withValues(alpha: 0.96)
            : Colors.white.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: R1Theme.line.withValues(alpha: 0.5)),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0F172A)
                .withValues(alpha: R1Theme.isDark ? 0.26 : 0.04),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 14, 14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: TextStyle(
                              fontSize: 17.5,
                              height: 1.25,
                              fontWeight: FontWeight.w800,
                              color: R1Theme.main)),
                      const SizedBox(height: 5),
                      Text('搜索 ${_found.length} 个 / 已配对 ${_devices.length} 个',
                          style: TextStyle(fontSize: 12.5, color: R1Theme.sub)),
                    ],
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: const Color(0xFF22C3E6)
                        .withValues(alpha: R1Theme.isDark ? 0.18 : 0.10),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(chip,
                      style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF0891B2))),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: R1Theme.line2),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            child: Row(
              children: [
                Expanded(
                  child: BleSoftButton(
                    text: _searching ? '停止搜索' : '开始搜索',
                    onTap: _searching ? _stopFind : () => _startFind(),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: BleSoftButton(
                    text: '刷新配对',
                    onTap: _queryBondList,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _deviceCard(BleHostDevice d, {required bool bonded}) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: R1Theme.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: R1Theme.line.withValues(alpha: 0.55)),
      ),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: const Color(0xFF22C3E6).withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(11),
            ),
            child: const Icon(Icons.bluetooth_rounded,
                size: 21, color: Color(0xFF13B7DE)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(d.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: R1Theme.main)),
                const SizedBox(height: 3),
                Text(
                    '${d.mac} · ${d.rssiText}${bonded ? ' · 电量 ${d.battText}' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: R1Theme.sub)),
              ],
            ),
          ),
          if (bonded) ...[
            IconButton(
              tooltip: '连接',
              iconSize: 20,
              onPressed: () => _connect(d),
              icon: const Icon(Icons.link_rounded, color: Color(0xFF22B573)),
            ),
            IconButton(
              tooltip: '删除',
              iconSize: 20,
              onPressed: () => _delete(d),
              icon: Icon(Icons.delete_outline_rounded, color: R1Theme.danger),
            ),
          ] else
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(62, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  textStyle: const TextStyle(
                      fontSize: 13, fontWeight: FontWeight.w700),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(9)),
                ),
                onPressed: () => _connect(d),
                child: const Text('配对'),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return BlePageChrome(
      child: ListView(
        padding: const EdgeInsets.only(bottom: 30),
        children: [
          BlePageHeader(
            title: '模块主机配对',
            subtitle: _headerSub,
            icon: Icons.bluetooth_connected_rounded,
          ),
          BleStatusPill(
            connected: ble.ble.isConnected,
            text: ble.ble.isConnected ? '已连接 · 蓝牙配对' : '未连接 · 请先连接模块',
          ),
          _searchCard(),
          _sectionTitle('已配对设备（${_devices.length}）'),
          if (_devices.isEmpty)
            _emptyText('暂无已配对外部蓝牙按钮')
          else
            for (final d in _devices) _deviceCard(d, bonded: true),
          _sectionTitle('搜索结果（${_found.length}）'),
          if (_found.isEmpty)
            _emptyText('暂未发现可配对设备，点击搜索或等待模块回包')
          else
            for (final d in _found) _deviceCard(d, bonded: false),
        ],
      ),
    );
  }
}
