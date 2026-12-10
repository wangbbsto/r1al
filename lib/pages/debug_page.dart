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

/// 数据调试（对齐特控小程序 `pages/debug/debug`）
///
/// 交互：
/// - 点击【接收】：按筛选框里的 CAN ID 接收；
/// - 长按【接收】：接收全部 CAN ID，忽略筛选；
/// - 暂停只冻结日志，不退订调试通道；再次点接收/继续恢复；
/// - 发送直接发 0xC0 调试帧，不自动关闭通道；
/// - 日志记录 TX / RX / SYS 三类，不限条数，导出也不截断。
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
  StreamSubscription? _rawSub;
  bool _connected = false;
  bool _monitorOn = false;
  bool _paused = false;
  bool _busy = false;
  bool _filterInvalid = false;
  bool _receiveAllMode = true;
  List<int> _activeFilterIds = const [];
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    _connected = ble.ble.isConnected;
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _rawSub = ble.ble.rawOnlyFrames.listen(_onRawOnly);
    ble.ble.connected.addListener(_onConnChanged);
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _rawSub?.cancel();
    ble.ble.connected.removeListener(_onConnChanged);
    _flushTimer?.cancel();
    if (_monitorOn && _connected) {
      // 恢复 2.3.3：离开调试页时退订，恢复业务通道。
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
      if (!c) {
        _monitorOn = false;
        _paused = false;
      }
    });
  }

  // ------------------------------------------------------------------ 接收
  /// 2.3.3 真机已验证：必须先下发 0xC0 [1]，模块才转发 CAN 应答。
  Future<bool> _ensureMonitor() async {
    if (_monitorOn && _connected) return true;
    if (!_connected) {
      _toast('蓝牙未连接');
      return false;
    }
    setState(() => _busy = true);
    try {
      await ble.ble.custom(const [1]);
      if (mounted) setState(() => _monitorOn = true);
      return true;
    } catch (e) {
      if (mounted) _toast('开启接收失败：$e');
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _receiveById() async {
    if (_busy) return;
    final ids = _parseCanIds(_filterCtrl.text);
    if (ids == null) {
      setState(() => _filterInvalid = true);
      _toast('CAN ID 需为 3-4 位十六进制');
      return;
    }
    if (ids.isEmpty) {
      _toast('请先填写特定 CAN ID；接收全部请长按「接收」');
      return;
    }
    if (!await _ensureMonitor()) return;
    if (!mounted) return;
    setState(() {
      _receiveAllMode = false;
      _activeFilterIds = ids;
      _filterInvalid = false;
      _paused = false;
    });
    _addSys('按筛选 ID 接收：${_idsLabel(ids)}');
  }

  Future<void> _receiveAll() async {
    if (_busy) return;
    if (!await _ensureMonitor()) return;
    if (!mounted) return;
    setState(() {
      _receiveAllMode = true;
      _activeFilterIds = const [];
      _paused = false;
    });
    _addSys('长按接收：全部 ID');
  }

  void _onFilterChanged(String v) {
    final ids = _parseCanIds(v);
    setState(() {
      _filterInvalid = ids == null;
    });
  }

  /// null = 输入非法；空列表 = 未填写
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

  static String _idsLabel(List<int> ids) => ids
      .map((e) => '0x${e.toRadixString(16).padLeft(4, '0').toUpperCase()}')
      .join('，');

  void _onFrame(({int type, Uint8List data}) f) {
    if (!_monitorOn || !_connected || _paused) return;
    // 只收官方调试通道 0xC0，业务回包（0xA0 等）不刷日志
    if (f.type != Op.custom || f.data.length < 3) return;

    // 不再拆 CAN1/2/3，直接按 16 位原始 CAN ID 取前两字节。
    // 回包 CAN ID 不保证与发送 CAN ID 相同，是否接收由当前模式决定。
    final canId = (f.data[0] << 8) | f.data[1];
    if (!_receiveAllMode &&
        _activeFilterIds.isNotEmpty &&
        !_activeFilterIds.contains(canId)) {
      return;
    }

    final payload = f.data.sublist(2);
    final row = _DebugRow(
      seq: ++_seq,
      time: _clock(),
      type: _DebugRowType.rx,
      canId: canId,
      data: payload,
    );
    _pending.add(row);
    if (_pending.length >= 120) {
      _flushNow();
    } else {
      _flushTimer ??= Timer(const Duration(milliseconds: 200), _flushNow);
    }
  }

  void _onRawOnly(Uint8List bytes) {
    if (!_monitorOn || !_connected || _paused) return;
    if (bytes.length < 2) return;
    final canId = (bytes[0] << 8) | bytes[1];
    if (!_receiveAllMode &&
        _activeFilterIds.isNotEmpty &&
        !_activeFilterIds.contains(canId)) {
      return;
    }
    final row = _DebugRow(
      seq: ++_seq,
      time: _clock(),
      type: _DebugRowType.rx,
      canId: canId,
      data: bytes.sublist(2),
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
    if (_pending.isEmpty) return;
    setState(() {
      _rows.addAll(_pending);
      _pending.clear();
      // 日志不设上限；内存压力由系统管理，导出也不截断。
    });
    _scrollToEnd();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_logScroll.hasClients) return;
      _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
    });
  }

  void _togglePause() {
    if (!_monitorOn) {
      _toast('请先点击「接收」');
      return;
    }
    setState(() => _paused = !_paused);
    _toast(_paused ? '已暂停接收' : '已继续接收');
  }

  // ------------------------------------------------------------------ 发送
  Future<void> _sendDebug() async {
    if (!_connected) {
      _toast('未连接');
      return;
    }
    final input = _sendCtrl.text.trim();
    if (!input.contains(RegExp(r'[,，]'))) {
      _toast('格式：CAN ID,数据（hex），如 D93B,01 00 E3');
      return;
    }
    final bytes = parseDebugInput(input);
    if (bytes == null || bytes.length < 2) {
      _toast('格式：CAN ID,数据（hex），如 D93B,01 00 E3');
      return;
    }
    final data = bytes.sublist(2);
    if (data.length > 8) {
      _toast('数据最多 8 字节');
      return;
    }
    final canId = (bytes[0] << 8) | bytes[1];
    // 恢复 2.3.3：发送前打开 0xC0 接收通道；已打开时不重复下发。
    if (!await _ensureMonitor()) return;
    // 新开通道时给模块 60ms 切换时间，避免两条 0xC0 帧贴得太近。
    await Future<void>.delayed(const Duration(milliseconds: 60));
    try {
      // 发送后不立即关通道，保留完整的回包接收窗口。
      await ble.ble.sendDebugCan(canId, data);
      _addRow(_DebugRow(
        seq: ++_seq,
        time: _clock(),
        type: _DebugRowType.tx,
        canId: canId,
        data: data,
      ));
      _toast('已发送 0x${canId.toRadixString(16).padLeft(4, '0').toUpperCase()}'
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
      type: _DebugRowType.sys,
      canId: null,
      data: const [],
      text: text,
    ));
  }

  void _addRow(_DebugRow row) {
    if (!mounted) return;
    setState(() {
      _rows.add(row);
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

  List<_DebugRow> get _visibleRows => _rows;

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
                  subtitle: '保存为 .txt 文件 · 不限条数',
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
    final subtitle = _buildSubtitle();
    return Scaffold(
      resizeToAvoidBottomInset: true,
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
        titleSpacing: 0,
        title: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '数据调试',
              style: TextStyle(
                fontSize: 17,
                height: 1.15,
                fontWeight: FontWeight.w800,
                color: R1Theme.main,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10,
                height: 1.15,
                color: R1Theme.sub,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '导出日志',
            onPressed: _showExportChoice,
            icon: Icon(Icons.ios_share, size: 20, color: R1Theme.pri),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
          child: Column(
            children: [
              _buildToolbar(),
              const SizedBox(height: 8),
              _buildSendCard(),
              const SizedBox(height: 8),
              _buildLogHeader(),
              const SizedBox(height: 5),
              Expanded(child: _buildLogCard()),
            ],
          ),
        ),
      ),
    );
  }

  String _buildSubtitle() {
    if (!_connected) return '长按接收全部 ID · 未连接';
    if (_paused) return '长按接收全部 ID · 已暂停';
    if (_monitorOn) {
      return _receiveAllMode
          ? '长按接收全部 ID · 接收中'
          : '长按接收全部 ID · 筛选 ${_idsLabel(_activeFilterIds)}';
    }
    return '长按接收全部 ID · 已连接';
  }

  // ------------------------------------------------------------------ 顶部工具栏
  Widget _buildToolbar() {
    return Container(
      height: 54,
      decoration: _cardDecoration(),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
        child: Row(
          children: [
            Expanded(child: _buildFilterInput()),
            const SizedBox(width: 6),
            _DebugButton(
              label: '接收',
              width: 43,
              primary: !_paused,
              onTap: _receiveById,
              onLongPress: _receiveAll,
            ),
            const SizedBox(width: 6),
            _DebugButton(
              label: _paused ? '继续' : '暂停',
              width: 43,
              primary: false,
              onTap: _togglePause,
            ),
            const SizedBox(width: 6),
            _DebugButton(
              label: '清空',
              width: 43,
              primary: false,
              onTap: _clearLogs,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFilterInput() {
    return Container(
      height: 36,
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: R1Theme.cardSoft,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: _filterInvalid ? R1Theme.danger : R1Theme.line,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: TextField(
        controller: _filterCtrl,
        maxLines: 1,
        onChanged: _onFilterChanged,
        textAlignVertical: TextAlignVertical.center,
        style: TextStyle(fontSize: 16, height: 1.15, color: R1Theme.main),
        decoration: const InputDecoration(
          isCollapsed: true,
          filled: false,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          disabledBorder: InputBorder.none,
          errorBorder: InputBorder.none,
          focusedErrorBorder: InputBorder.none,
          contentPadding: EdgeInsets.symmetric(horizontal: 10),
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ 发送
  Widget _buildSendCard() {
    return Container(
      height: 56,
      decoration: _cardDecoration(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
        child: Row(
          children: [
            Expanded(
              child: Container(
                height: 36,
                alignment: Alignment.centerLeft,
                decoration: BoxDecoration(
                  color: R1Theme.cardSoft,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: R1Theme.line),
                ),
                clipBehavior: Clip.antiAlias,
                child: TextField(
                  controller: _sendCtrl,
                  maxLines: 1,
                  onSubmitted: (_) => _sendDebug(),
                  textAlignVertical: TextAlignVertical.center,
                  style: TextStyle(
                    fontSize: 16,
                    height: 1.15,
                    color: R1Theme.main,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                  decoration: const InputDecoration(
                    isCollapsed: true,
                    filled: false,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    disabledBorder: InputBorder.none,
                    errorBorder: InputBorder.none,
                    focusedErrorBorder: InputBorder.none,
                    contentPadding: EdgeInsets.symmetric(horizontal: 10),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            _DebugButton(
              label: '发送',
              width: 60,
              height: 36,
              primary: true,
              icon: Icons.send_rounded,
              onTap: _sendDebug,
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ 日志头
  Widget _buildLogHeader() {
    return SizedBox(
      height: 22,
      child: Row(
        children: [
          Text(
            '日志',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w800,
              color: R1Theme.main,
            ),
          ),
          const SizedBox(width: 7),
          Text(
            '${_visibleRows.length} 条',
            style: TextStyle(fontSize: 10, color: R1Theme.sub),
          ),
        ],
      ),
    );
  }

  Widget _buildLogCard() {
    return Container(
      decoration: BoxDecoration(
        color: _LogPalette.bg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _LogPalette.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: _visibleRows.isEmpty
          ? Center(
              child: Text(
                '暂无日志',
                style: TextStyle(
                  fontSize: 12,
                  color: _LogPalette.time,
                ),
              ),
            )
          : ListView.separated(
              controller: _logScroll,
              padding: const EdgeInsets.symmetric(vertical: 6),
              itemCount: _visibleRows.length,
              separatorBuilder: (_, __) => const Divider(
                height: 0.5,
                thickness: 0.5,
                color: _LogPalette.separator,
              ),
              itemBuilder: (_, index) => _LogRow(row: _visibleRows[index]),
            ),
    );
  }

  BoxDecoration _cardDecoration() => BoxDecoration(
        color: R1Theme.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: R1Theme.line2),
      );

  String _clock() {
    final now = DateTime.now();
    String two(int v, [int width = 2]) => v.toString().padLeft(width, '0');
    return '${two(now.hour)}:${two(now.minute)}:${two(now.second)}.'
        '${two(now.millisecond, 3)}';
  }

  void _toast(String text) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        width: 230,
        backgroundColor: R1Theme.isDark ? R1Theme.card : R1Theme.main,
        content: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 11.5,
            color: R1Theme.isDark ? R1Theme.main : Colors.white,
          ),
        ),
        duration: const Duration(milliseconds: 1300),
      ),
    );
  }
}

// ------------------------------------------------------------------ 深色日志色板
class _LogPalette {
  const _LogPalette._();

  static const bg = Color(0xFF07111F);
  static const line = Color(0xFF16243A);
  static const separator = Color(0xFF111C2D);
  static const time = Color(0xFF64748B);
  static const id = Color(0xFFE2E8F0);
  static const data = Color(0xFFCBD5E1);
  static const sys = Color(0xFF94A3B8);
  static const rx = Color(0xFF34D399);
  static const tx = Color(0xFFFBBF24);
}

// ------------------------------------------------------------------ 组件
class _DebugButton extends StatelessWidget {
  const _DebugButton({
    required this.label,
    required this.width,
    required this.primary,
    required this.onTap,
    this.height = 36,
    this.icon,
    this.onLongPress,
  });

  final String label;
  final double width;
  final double height;
  final bool primary;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final foreground = primary ? Colors.white : R1Theme.sub;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      onLongPress: onLongPress,
      child: Container(
        width: width,
        height: height,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: primary ? R1Theme.pri : R1Theme.card,
          borderRadius: BorderRadius.circular(8),
          border: primary ? null : Border.all(color: R1Theme.line),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 13, color: foreground),
              const SizedBox(width: 3),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: foreground,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LogRow extends StatelessWidget {
  const _LogRow({required this.row});

  final _DebugRow row;

  @override
  Widget build(BuildContext context) {
    final color = switch (row.type) {
      _DebugRowType.rx => _LogPalette.rx,
      _DebugRowType.tx => _LogPalette.tx,
      _DebugRowType.sys => _LogPalette.sys,
    };

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
      child: Row(
        children: [
          SizedBox(
            width: 74,
            child: Text(
              row.time,
              maxLines: 1,
              overflow: TextOverflow.visible,
              style: const TextStyle(
                fontSize: 8.4,
                height: 1.1,
                color: _LogPalette.time,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: 6),
          Container(
            width: 27,
            height: 15,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.13),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              row.type.label,
              style: TextStyle(
                fontSize: 8.5,
                fontWeight: FontWeight.w800,
                color: color,
              ),
            ),
          ),
          if (row.canId != null) ...[
            const SizedBox(width: 6),
            SizedBox(
              width: 52,
              child: Text(
                row.canLabel,
                style: const TextStyle(
                  fontSize: 9.8,
                  height: 1.1,
                  color: _LogPalette.id,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              row.type == _DebugRowType.sys ? (row.text ?? '') : row.dataLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: row.type == _DebugRowType.sys ? 10 : 9.4,
                height: 1.1,
                color: row.type == _DebugRowType.sys
                    ? _LogPalette.sys
                    : _LogPalette.data,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DebugRow {
  const _DebugRow({
    required this.seq,
    required this.time,
    required this.type,
    this.canId,
    this.data = const [],
    this.text,
  });

  final int seq;
  final String time;
  final _DebugRowType type;
  final int? canId;
  final List<int> data;
  final String? text;

  String get canLabel {
    final id = canId;
    if (id == null) return '';
    return '0x${id.toRadixString(16).padLeft(4, '0').toUpperCase()}';
  }

  String get dataLabel => data
      .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join(' ');

  String get lineText => switch (type) {
        _DebugRowType.sys => 'SYS  $text',
        _DebugRowType.tx => 'TX   $canLabel  $dataLabel',
        _DebugRowType.rx => 'RX   $canLabel  $dataLabel',
      };
}

enum _DebugRowType {
  rx('RX'),
  tx('TX'),
  sys('SYS');

  const _DebugRowType(this.label);
  final String label;
}
