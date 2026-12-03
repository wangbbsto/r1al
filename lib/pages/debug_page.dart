import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../core/flavor.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/proto/d933.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/param_table.dart';
import '../core/theme.dart';

/// 数据调试模式（对齐官方「数据调试模式」窗口）
///
/// 数据ID + 接收/暂停/清空 + 记录 + 发送框（支持 "D933,01 01 01 01 00 EA"）。
class DebugPage extends StatefulWidget {
  const DebugPage({super.key});

  @override
  State<DebugPage> createState() => _DebugPageState();
}

class _DebugPageState extends State<DebugPage>
    with SingleTickerProviderStateMixin {
  late TabController _tab;

  // 数据调试 tab（官方风格）
  final _idCtrl = TextEditingController();
  final _sendCtrl = TextEditingController();
  // hex 直发
  final _rawCtrl = TextEditingController();
  // 日志（无上限；序号独立自增，不受裁剪影响）
  final List<String> _log = [];
  int _seq = 0;
  String _filter = '';
  bool _paused = false;

  StreamSubscription? _rxSub;
  StreamSubscription? _rawSub;
  final _startMs = DateTime.now().millisecondsSinceEpoch;

  @override
  void initState() {
    super.initState();
    _tab = TabController(length: 4, vsync: this);
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _rawSub = ble.ble.rawFrames.listen(_onRaw);
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _rawSub?.cancel();
    _tab.dispose();
    super.dispose();
  }

  String _elapsed() {
    final ms = DateTime.now().millisecondsSinceEpoch - _startMs;
    return '${ms}ms';
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (_paused) return;
    final hex = f.data
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(' ');
    _pushLog(
        '0x${f.type.toRadixString(16).toUpperCase()},$hex,${_elapsed()}');
  }

  void _onRaw(Uint8List bytes) {
    if (_paused) return;
    final hex = bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(' ');
    _pushLog('$hex,${_elapsed()}');
  }

  /// 追加一条：行格式 `序号. 内容`（无上限，不裁剪）
  void _pushLog(String body) {
    if (!mounted) return;
    setState(() {
      _seq++;
      _log.add('$_seq. $body');
    });
  }

  String _stamp() {
    final n = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${n.year}${p(n.month)}${p(n.day)}_${p(n.hour)}${p(n.minute)}${p(n.second)}';
  }

  /// 导出全部记录为纯文本 .txt（屏幕原样，一行一条）
  Future<void> _export() async {
    if (_log.isEmpty) {
      _toast('还没有数据');
      return;
    }
    final text = _log.join('\n');
    final bytes = Uint8List.fromList(utf8.encode(text));
    final path = await FilePicker.platform.saveFile(
      dialogTitle: '导出数据日志',
      fileName: '${kAppName}_debug_${_stamp()}.txt',
      type: FileType.custom,
      allowedExtensions: ['txt'],
      bytes: bytes,
    );
    if (path == null || !mounted) return;
    try {
      await File(path).writeAsString(text);
      _toast('已导出 ${_log.length} 条：$path');
    } catch (e) {
      _toast('导出失败：$e');
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    R1Toast.show(context, msg);
  }

  Future<void> _sendDebug() async {
    if (!ble.ble.isConnected) {
      _toast('未连接');
      return;
    }
    final input = '${_idCtrl.text.trim()},${_sendCtrl.text.trim()}';
    final bytes = parseDebugInput(input);
    if (bytes == null || bytes.isEmpty) {
      _toast('格式：数据ID,数据（hex） 如 D933,01 01 01 01 00 EA');
      return;
    }
    try {
      // 官方「数据调试」= tx(192, [idHi, idLo, data…])，发完关闭调试通道
      await ble.ble.custom(bytes);
      await ble.ble.closeDebugChannel();
      _pushLog('TX $input');
    } catch (e) {
      _toast('发送失败: $e');
    }
  }

  Future<void> _sendRaw() async {
    if (!ble.ble.isConnected) {
      _toast('未连接');
      return;
    }
    final s = _rawCtrl.text.trim();
    if (s.isEmpty) {
      _toast('请输入 hex（空格分隔，如 D9 33 01 01 02 01 00 E9）');
      return;
    }
    final bytes = <int>[];
    for (final t in s.split(RegExp(r'[\s,，]'))) {
      final v = int.tryParse(t, radix: 16);
      if (v == null || v > 0xFF) {
        _toast('非法字节: $t');
        return;
      }
      bytes.add(v);
    }
    try {
      await ble.ble.sendRaw(Uint8List.fromList(bytes));
      _pushLog('RAW TX [$s]');
    } catch (e) {
      _toast('发送失败: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('数据调试模式',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            tooltip: '导出文本',
            onPressed: _export,
            icon: const Icon(Icons.ios_share, size: 20),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
          TabBar(
            controller: _tab,
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: const [
              Tab(text: '数据调试'),
              Tab(text: 'hex直发'),
              Tab(text: '日志流'),
              Tab(text: '参数实时'),
            ],
          ),
          Expanded(
            child: TabBarView(
              controller: _tab,
              children: [
                _debugView(),
                _rawTab(),
                _logTab(),
                const _LiveParams(),
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }

  /// 官方风格数据调试视图：数据ID + 接收/暂停/清空 + 记录 + 发送框
  Widget _debugView() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _idCtrl,
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: '数据ID',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              TextButton(
                onPressed: () => setState(() => _paused = false),
                child: const Text('接收'),
              ),
              TextButton(
                onPressed: () => setState(() => _paused = !_paused),
                child: Text(_paused ? '继续' : '暂停'),
              ),
              TextButton(
                onPressed: () => setState(() => _log.clear()),
                child: const Text('清空'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: _log.length,
            itemBuilder: (_, i) {
              final line = _log[i];
              if (_filter.isNotEmpty &&
                  !line.toLowerCase().contains(_filter.toLowerCase())) {
                return const SizedBox.shrink();
              }
              final isRx = !line.contains('TX ');
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 1),
                child: Text(
                  line,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: isRx ? const Color(0xFF5CBE8E) : Colors.amber,
                  ),
                ),
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _sendCtrl,
                  maxLines: 1,
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: '数据（hex）',
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => _sendDebug(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _sendDebug,
                icon: const Icon(Icons.send, size: 16),
                label: const Text('发送'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _rawTab() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _rawCtrl,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: '裸帧 hex',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _sendRaw,
          icon: const Icon(Icons.send),
          label: const Text('发送裸帧'),
        ),
      ],
    );
  }

  Widget _logTab() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: '过滤（如 D9）',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (v) => setState(() => _filter = v),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: '暂停/继续',
                onPressed: () => setState(() => _paused = !_paused),
                icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
              ),
              IconButton(
                tooltip: '清空',
                onPressed: () => setState(() {
                  _log.clear();
                }),
                icon: const Icon(Icons.clear_all),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: _log.length,
            itemBuilder: (_, i) {
              final line = _log[i];
              if (_filter.isNotEmpty &&
                  !line.toLowerCase().contains(_filter.toLowerCase())) {
                return const SizedBox.shrink();
              }
              final isRx = !line.contains('TX ');
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 1),
                child: Text(
                  line,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: isRx ? const Color(0xFF5CBE8E) : Colors.amber,
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// 参数实时表：监听 0xA0 178B 响应逐字段显示
class _LiveParams extends StatefulWidget {
  const _LiveParams();

  @override
  State<_LiveParams> createState() => _LiveParamsState();
}

class _LiveParamsState extends State<_LiveParams> {
  List<int>? _table;

  @override
  void initState() {
    super.initState();
    ble.ble.rxFrames.listen(_onFrame);
    Future.delayed(const Duration(seconds: 1), _refresh);
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    if (ble.ble.isConnected) await ble.ble.queryInfo();
    Future.delayed(const Duration(seconds: 2), _refresh);
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length >= 178) {
      if (mounted) setState(() => _table = ParamTable.parse(f.data));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = _table;
    if (t == null) {
      return const Center(
        child: Text('等待参数表数据…（连接后自动刷新）',
            style: TextStyle(color: Colors.grey)),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        for (final f in ParamTable.qdqFields)
          _row(f.name, _fmt(f, t)),
        const Divider(height: 24),
        const Text('TSL6 滚轮/自动操作区',
            style: TextStyle(color: Colors.blueGrey, fontWeight: FontWeight.w700)),
        for (final f in ParamTable.tsl6WheelFields)
          _row(f.name, _fmt(f, t)),
      ],
    );
  }

  String _fmt(ParamField f, List<int> t) {
    if (f.length == 2) {
      final v = f.read(t);
      return '${(v / 10).toStringAsFixed(1)} ${f.name.contains('电流') ? 'A' : 'V'}'
          ' (0x${v.toRadixString(16).toUpperCase()})';
    }
    return '${f.read(t)}';
  }

  Widget _row(String name, String val) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(name, style: const TextStyle(color: Colors.grey, fontSize: 13)),
            Text(val,
                style: const TextStyle(
                    fontFamily: 'monospace', fontWeight: FontWeight.w600)),
          ],
        ),
      );
}
