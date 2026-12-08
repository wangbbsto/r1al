import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import '../core/flavor.dart';
import '../core/proto/d933.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// 数据调试（对齐小程序 `pages/debug/debug`「数据调试」）
///
/// - 进入页面默认不监听，不会把业务回包刷进日志；
/// - 监听开关发 `0xC0 [1]` 开启、`0xC0 [0]` 关闭，只记录 opcode 0xC0；
/// - 发送只有一个输入：`CAN ID,数据`（ID 3-4 位，数据最多 8 字节），
///   发完不关闭调试通道，避免把模块还没取走的帧一起丢掉。
class DebugPage extends StatefulWidget {
  const DebugPage({super.key});

  @override
  State<DebugPage> createState() => _DebugPageState();
}

class _DebugPageState extends State<DebugPage> {
  final _filterCtrl = TextEditingController();
  final _sendCtrl = TextEditingController();
  final _logScroll = ScrollController();

  final List<_DebugRow> _rows = [];
  final List<_DebugRow> _pending = [];
  Timer? _flushTimer;

  StreamSubscription? _rxSub;
  bool _connected = false;
  bool _monitorOn = false;
  bool _busy = false;
  bool _filterInvalid = false;
  List<int> _filterIds = const [];
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    _connected = ble.ble.isConnected;
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    ble.ble.connected.addListener(_onConnChanged);
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    ble.ble.connected.removeListener(_onConnChanged);
    _flushTimer?.cancel();
    if (_monitorOn && _connected) {
      // 官方 canHub.release：离开调试页时退订，恢复业务通道
      unawaited(ble.ble.custom(const [0]).catchError((Object _) {}));
    }
    _filterCtrl.dispose();
    _sendCtrl.dispose();
    _logScroll.dispose();
    super.dispose();
  }

  void _onConnChanged() {
    if (!mounted) return;
    final c = ble.ble.isConnected;
    setState(() {
      _connected = c;
      if (!c) _monitorOn = false;
    });
  }

  // ------------------------------------------------------------------ 监听
  Future<void> _toggleMonitor(bool on) async {
    if (_busy) return;
    if (on && !_connected) {
      _toast('蓝牙未连接');
      setState(() => _monitorOn = false);
      return;
    }
    if (on && _filterInvalid) {
      _toast('CAN ID 需为 3-4 位十六进制');
      setState(() => _monitorOn = false);
      return;
    }

    setState(() {
      _monitorOn = on;
      _busy = true;
    });
    try {
      if (on) {
        // 全量监听；ID 过滤在 App 侧完成，避免拼错模块订阅字节
        await ble.ble.custom(const [1]);
        _addSys(_filterIds.isEmpty
            ? '已开启全量监听'
            : '已开启监听 · 按 ${_filterIds.length} 个 CAN ID 过滤');
      } else {
        await ble.ble.custom(const [0]);
        _pending.clear();
        _addSys('已关闭监听');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _monitorOn = !on);
        _toast('设置失败：$e');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _onFilterChanged(String v) {
    final ids = _parseCanIds(v);
    setState(() {
      _filterInvalid = ids == null;
      _filterIds = ids ?? const [];
    });
  }

  /// null = 输入非法；空列表 = 不过滤
  static List<int>? _parseCanIds(String raw) {
    final tokens = raw
        .trim()
        .split(RegExp(r'[\s,，]+'))
        .where((e) => e.isNotEmpty)
        .toList();
    if (tokens.isEmpty) return const [];
    final ids = <int>[];
    for (var t in tokens) {
      if (t.toLowerCase().startsWith('0x')) t = t.substring(2);
      if (!RegExp(r'^[0-9a-fA-F]{3,4}$').hasMatch(t)) return null;
      ids.add(int.parse(t, radix: 16));
    }
    return ids;
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (!_monitorOn || !_connected) return;
    // 只收官方调试通道 0xC0，业务回包（0xA0 等）不刷日志
    if (f.type != Op.custom || f.data.length < 3) return;

    final bus = f.data[0] >> 4;
    final canId = ((f.data[0] & 0x07) << 8) | f.data[1];
    if (_filterIds.isNotEmpty && !_filterIds.contains(canId)) return;

    final payload = f.data.sublist(2);
    final row = _DebugRow(
      seq: ++_seq,
      time: _clock(),
      dir: _Dir.rx,
      canId: canId,
      bus: bus,
      data: payload,
    );
    _pending.add(row);
    if (_pending.length >= 120) {
      _flushNow();
    } else {
      _flushTimer ??= Timer(const Duration(milliseconds: 200), _flushNow);
    }
  }

  void _flushNow() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (!mounted) {
      _pending.clear();
      return;
    }
    setState(() {
      _rows.addAll(_pending);
      _pending.clear();
      if (_rows.length > 200) {
        _rows.removeRange(0, _rows.length - 200);
      }
    });
    _scrollToEnd();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_logScroll.hasClients) return;
      _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
    });
  }

  // ------------------------------------------------------------------ 发送
  Future<void> _sendDebug() async {
    if (!_connected) {
      _toast('未连接');
      return;
    }
    final input = _sendCtrl.text.trim();
    if (!input.contains(RegExp(r'[,，]'))) {
      _toast('格式：CAN ID,数据（hex），如 012,1a 0b');
      return;
    }
    final bytes = parseDebugInput(input);
    if (bytes == null || bytes.length < 2) {
      _toast('格式：CAN ID,数据（hex），如 012,1a 0b');
      return;
    }
    final data = bytes.sublist(2);
    if (data.length > 8) {
      _toast('数据最多 8 字节');
      return;
    }
    final canId = (bytes[0] << 8) | bytes[1];
    try {
      // 官方调试发送：tx(192, [idHi,idLo,data...], expectResponse:false)。
      // 发送后不关调试通道；监听状态由监听开关单独控制。
      await ble.ble.sendDebugCan(canId, data);
      _addRow(_DebugRow(
        seq: ++_seq,
        time: _clock(),
        dir: _Dir.tx,
        canId: canId,
        bus: 0,
        data: data,
      ));
      _toast(
          '已发送 CAN 0x${canId.toRadixString(16).padLeft(4, '0').toUpperCase()}'
          '（${data.length}B）');
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  // ------------------------------------------------------------------ 日志
  void _addSys(String text) {
    _addRow(_DebugRow(
      seq: ++_seq,
      time: _clock(),
      dir: _Dir.sys,
      canId: null,
      bus: 0,
      data: const [],
      text: text,
    ));
  }

  void _addRow(_DebugRow row) {
    if (!mounted) return;
    setState(() {
      _rows.add(row);
      if (_rows.length > 200) _rows.removeRange(0, _rows.length - 200);
    });
    _scrollToEnd();
  }

  void _clearLogs() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _pending.clear();
    setState(() {
      _rows.clear();
    });
  }

  List<_DebugRow> get _visibleRows {
    if (_filterIds.isEmpty || _filterInvalid) return _rows;
    return _rows
        .where((r) => r.canId != null && _filterIds.contains(r.canId))
        .toList();
  }

  String _logText() =>
      _visibleRows.map((r) => '${r.seq}. ${r.lineText}').join('\n');

  Future<void> _showExportChoice() async {
    if (_visibleRows.isEmpty) {
      _toast('还没有日志');
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        Widget item({
          required IconData icon,
          required String title,
          required String subtitle,
          required VoidCallback onTap,
        }) =>
            ListTile(
              leading: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: R1Theme.pri.withValues(alpha: .10),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 19, color: R1Theme.pri),
              ),
              title: Text(title,
                  style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: R1Theme.main)),
              subtitle: Text(subtitle,
                  style: TextStyle(fontSize: 11, color: R1Theme.sub)),
              onTap: onTap,
            );
        return SafeArea(
          child: Container(
            margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
            decoration: BoxDecoration(
              color: R1Theme.card,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 38,
                  height: 4,
                  margin: const EdgeInsets.only(top: 8, bottom: 4),
                  decoration: BoxDecoration(
                    color: R1Theme.line,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                item(
                  icon: Icons.copy_rounded,
                  title: '复制到剪贴板',
                  subtitle: '复制当前 ${_visibleRows.length} 条日志',
                  onTap: () {
                    Navigator.pop(ctx);
                    _copyLogs();
                  },
                ),
                Divider(height: 1, color: R1Theme.line2),
                item(
                  icon: Icons.save_alt_rounded,
                  title: '导出文件',
                  subtitle: '保存为 .txt 文件',
                  onTap: () {
                    Navigator.pop(ctx);
                    _export();
                  },
                ),
                const SizedBox(height: 6),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _copyLogs() async {
    if (_visibleRows.isEmpty) {
      _toast('还没有日志');
      return;
    }
    await Clipboard.setData(ClipboardData(text: _logText()));
    _toast('已复制 ${_visibleRows.length} 条日志');
  }

  String _stamp() {
    final n = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${n.year}${p(n.month)}${p(n.day)}_${p(n.hour)}${p(n.minute)}${p(n.second)}';
  }

  Future<void> _export() async {
    if (_visibleRows.isEmpty) {
      _toast('还没有日志');
      return;
    }
    final text = _logText();
    final bytes = Uint8List.fromList(utf8.encode(text));
    final path = await FilePicker.platform.saveFile(
      dialogTitle: '保存调试日志',
      fileName: '${kAppName}_debug_${_stamp()}.txt',
      type: FileType.custom,
      allowedExtensions: ['txt'],
      bytes: bytes,
    );
    if (path == null || !mounted) return;
    try {
      await File(path).writeAsString(text);
      _toast('已保存 ${_visibleRows.length} 条：$path');
    } catch (e) {
      _toast('保存失败：$e');
    }
  }

  // ------------------------------------------------------------------ UI
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          tooltip: '返回',
          onPressed: () => Navigator.maybePop(context),
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 19),
        ),
        actions: [
          IconButton(
            tooltip: '导出日志',
            onPressed: _showExportChoice,
            icon: const Icon(Icons.ios_share, size: 20),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 18),
          children: [
            _header(),
            const SizedBox(height: 14),
            _sectionTitle('控制'),
            _card(
              padding: EdgeInsets.zero,
              child: Column(
                children: [
                  Material(
                    type: MaterialType.transparency,
                    child: SwitchListTile(
                      value: _monitorOn,
                      onChanged: _busy ? null : _toggleMonitor,
                      activeThumbColor: R1Theme.pri,
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 2),
                      title: const Text(
                        '监听开关',
                        style: TextStyle(
                            fontSize: 14, fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(
                        _monitorHint,
                        style: TextStyle(fontSize: 11.5, color: R1Theme.sub),
                      ),
                    ),
                  ),
                  Divider(height: 1, color: R1Theme.line2),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '监听 CAN ID',
                          style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: R1Theme.main),
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          controller: _filterCtrl,
                          onChanged: _onFilterChanged,
                          enabled: !_monitorOn,
                          style: const TextStyle(fontSize: 13),
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: '全部，或输入 ID 如 012,100',
                            hintStyle:
                                TextStyle(fontSize: 12, color: R1Theme.sub),
                            filled: true,
                            fillColor: R1Theme.cardSoft,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 11),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide(color: R1Theme.line2),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide(color: R1Theme.line2),
                            ),
                          ),
                        ),
                        if (_monitorOn)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              '（开启时不可修改，请先关闭开关）',
                              style:
                                  TextStyle(fontSize: 11, color: R1Theme.sub),
                            ),
                          )
                        else if (_filterInvalid)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              'CAN ID 需为 3-4 位十六进制',
                              style: TextStyle(
                                  fontSize: 11, color: R1Theme.danger),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            _sectionTitle('发送 CAN'),
            _card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: _sendCtrl,
                    maxLines: 1,
                    onSubmitted: (_) => _sendDebug(),
                    style: const TextStyle(fontSize: 13),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: 'CAN 命令，如 012,1a 0b（ID,数据）',
                      hintStyle: TextStyle(fontSize: 12, color: R1Theme.sub),
                      filled: true,
                      fillColor: R1Theme.cardSoft,
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 12),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide(color: R1Theme.line2),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide(color: R1Theme.line2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '单个输入框：CAN ID,数据（hex）；ID 3-4 位，数据最多 8 字节。',
                    style: TextStyle(fontSize: 11, color: R1Theme.sub),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: FilledButton.icon(
                          onPressed: _busy ? null : _sendDebug,
                          icon: const Icon(Icons.send_rounded, size: 16),
                          label: const Text('发送 CAN'),
                          style: FilledButton.styleFrom(
                            backgroundColor: R1Theme.pri,
                            minimumSize: const Size(0, 42),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        flex: 2,
                        child: OutlinedButton(
                          onPressed: _clearLogs,
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 42),
                            side: BorderSide(color: R1Theme.line),
                            foregroundColor: R1Theme.sub,
                          ),
                          child: const Text('清空日志',
                              style: TextStyle(fontSize: 12)),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        flex: 2,
                        child: OutlinedButton(
                          onPressed: _showExportChoice,
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 42),
                            side: BorderSide(color: R1Theme.line),
                            foregroundColor: R1Theme.sub,
                          ),
                          child:
                              const Text('导出', style: TextStyle(fontSize: 12)),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Flexible(
                  child: Text(
                    _filterIds.isEmpty || _filterInvalid
                        ? '日志'
                        : '日志 · 仅 ID ${_filterCtrl.text.trim()}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: R1Theme.main),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${_visibleRows.length} 条',
                  style: TextStyle(fontSize: 11, color: R1Theme.sub),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed:
                      (_monitorOn || _visibleRows.isEmpty) ? null : _export,
                  icon: const Icon(Icons.save_alt_rounded, size: 15),
                  label: const Text('保存文件', style: TextStyle(fontSize: 11.5)),
                  style: TextButton.styleFrom(
                    foregroundColor: R1Theme.sub,
                    disabledForegroundColor: R1Theme.sub.withValues(alpha: .4),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: const Size(0, 30),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              height: 252,
              decoration: BoxDecoration(
                color: R1Theme.card,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: R1Theme.line2),
              ),
              clipBehavior: Clip.antiAlias,
              child: _logView(),
            ),
          ],
        ),
      ),
    );
  }

  String get _monitorHint {
    if (!_monitorOn) return '关闭＝不监听；开启＝按类型监听（留空监听全部）';
    if (_filterIds.isEmpty) return '已开启全量监听';
    return '已开启监听 · 按 ${_filterIds.length} 个 CAN ID 过滤';
  }

  Widget _header() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: R1Theme.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: R1Theme.line2),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: R1Theme.pri.withValues(alpha: .10),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(Icons.terminal_rounded, size: 21, color: R1Theme.pri),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '数据调试',
                  style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: R1Theme.main),
                ),
                const SizedBox(height: 3),
                Text(
                  '实时监听 CAN 帧 · 手动发送 CAN 命令',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: R1Theme.sub),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: (_connected ? R1Theme.green : R1Theme.sub)
                  .withValues(alpha: .10),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _connected ? R1Theme.green : R1Theme.sub,
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  _connected ? '已连接' : '未连接',
                  style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: _connected ? R1Theme.green : R1Theme.sub),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
        child: Text(
          text,
          style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              letterSpacing: .3,
              color: R1Theme.sub),
        ),
      );

  Widget _card({required Widget child, EdgeInsets? padding}) => Container(
        padding: padding ?? const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: R1Theme.card,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: R1Theme.line2),
        ),
        child: child,
      );

  Widget _logView() {
    final rows = _visibleRows;
    if (rows.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.terminal_rounded,
                size: 30, color: R1Theme.sub.withValues(alpha: .35)),
            const SizedBox(height: 10),
            Text(
              _filterIds.isEmpty || _filterInvalid
                  ? '暂无日志，连接后收发指令将实时显示'
                  : '暂无匹配日志',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: R1Theme.sub),
            ),
          ],
        ),
      );
    }
    return ListView.separated(
      controller: _logScroll,
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: rows.length,
      separatorBuilder: (_, __) => Divider(
          height: 1, thickness: .5, color: R1Theme.line2.withValues(alpha: .7)),
      itemBuilder: (_, i) => _logRow(rows[i]),
    );
  }

  Widget _logRow(_DebugRow r) {
    final color = switch (r.dir) {
      _Dir.rx => R1Theme.green,
      _Dir.tx => R1Theme.warn,
      _Dir.sys => R1Theme.sub,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            r.time,
            style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 10.5,
                color: R1Theme.sub.withValues(alpha: .75)),
          ),
          const SizedBox(width: 7),
          Container(
            width: 31,
            padding: const EdgeInsets.symmetric(vertical: 2),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: color.withValues(alpha: .10),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              r.dir.label,
              style: TextStyle(
                  fontSize: 9.5, fontWeight: FontWeight.w700, color: color),
            ),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              r.lineText,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 11,
                height: 1.35,
                color: r.dir == _Dir.sys ? R1Theme.sub : R1Theme.main,
              ),
            ),
          ),
        ],
      ),
    );
  }

  static String _clock() {
    final n = DateTime.now();
    String p(int v, [int w = 2]) => v.toString().padLeft(w, '0');
    return '${p(n.hour)}:${p(n.minute)}:${p(n.second)}.${p(n.millisecond, 3)}';
  }

  void _toast(String msg) => R1Toast.show(context, msg);
}

enum _Dir {
  rx('RX'),
  tx('TX'),
  sys('SYS');

  const _Dir(this.label);
  final String label;
}

class _DebugRow {
  _DebugRow({
    required this.seq,
    required this.time,
    required this.dir,
    required this.canId,
    required this.bus,
    required this.data,
    this.text,
  });

  final int seq;
  final String time;
  final _Dir dir;
  final int? canId;
  final int bus;
  final List<int> data;
  final String? text;

  String get idHex => canId == null
      ? '-'
      : '0x${canId!.toRadixString(16).padLeft(4, '0').toUpperCase()}';

  String get busName {
    if (dir == _Dir.sys) return '';
    if (dir == _Dir.tx) return 'CAN';
    const names = ['CAN1', 'CAN2', 'CAN3'];
    return bus < names.length ? names[bus] : 'CAN$bus';
  }

  String get dataHex => data
      .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join(' ');

  String get lineText {
    if (dir == _Dir.sys) return text ?? '';
    final body = dataHex.isEmpty ? '(空)' : dataHex;
    return '$busName  $idHex  [$body]';
  }
}
