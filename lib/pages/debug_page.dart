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
    _tab = TabController(length: 2, vsync: this);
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

  void _toast(String msg) { R1Toast.show(context, msg); }

  Future<void> _sendDebug() async {
    if (!ble.ble.isConnected) {
      _toast('未连接');
      return;
    }
    if (!ble.ble.authenticated.value) {
      _toast('模块未认证，业务指令不响应');
      return;
    }
    final input = '${_idCtrl.text.trim()},${_sendCtrl.text.trim()}';
    final bytes = parseDebugInput(input);
    if (bytes == null || bytes.isEmpty) {
      _toast('格式：数据ID,数据（hex） 如 D933,01 01 01 01 00 EA');
      return;
    }
    // 官方 sendFrame 限制：CAN ID 之后最多 8 字节
    if (bytes.length > 10) {
      _toast('数据最多 8 字节');
      return;
    }
    try {
      // 官方「数据调试」= tx(192, [idHi, idLo, data…])。
      // ⚠️ 不能发完立刻关通道：0xC0 [0] 紧跟数据帧会把还没被模块取走的
      // CAN 帧一起丢掉（表现为"点了发送，模块没反应"）。官方 release 在
      // 无人持有后还要延迟 400ms 才发 [0]，这里留 150ms。
      await ble.ble.custom(bytes);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await ble.ble.closeDebugChannel();
      _pushLog('${_txLine(bytes)}\n   (CAN 帧 $input)');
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
      _toast('请输入 hex（如 55 7F A0 00 00 A0）');
      return;
    }
    final pr = parseHexTolerant(s);
    if (pr.err != null) {
      _toast(pr.err!);
      return;
    }
    if (pr.bytes.isEmpty) {
      _toast('没有解析出任何字节');
      return;
    }
    try {
      await ble.ble.sendRaw(Uint8List.fromList(pr.bytes));
      _pushLog(_txLine(pr.bytes));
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
              Tab(text: 'CAN 数据'),
              Tab(text: '裸帧 hex'),
            ],
          ),
          Expanded(
            child: TabBarView(
              controller: _tab,
              children: [
                _debugView(),
                _rawTab(),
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
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.blue.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(8),
          ),
          child: const Text(
              '裸帧模式：输入什么就原样写进通道，不加任何包头、不限 8 字节。\n'
              '支持 `55 7F A0 00 00 A0`、`0x55,0x7F`、`550FA00000A0`、多行粘贴。',
              style: TextStyle(fontSize: 11, height: 1.6)),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _rawCtrl,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: '裸帧 hex',
            hintText: '55 7F A0 00 00 A0',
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

  /// 宽容 hex 解析：剥 0x / 去逗号换行横线 / 连续串按 2 字符切
  static ({List<int> bytes, String? err}) parseHexTolerant(String raw) {
    final cleaned = raw
        .replaceAll(RegExp(r'0[xX]'), ' ')
        .replaceAll(RegExp(r'[\s,，;；\-|]'), ' ');
    final parts = cleaned
        .trim()
        .split(' ')
        .where((e) => e.isNotEmpty)
        .toList();
    final out = <int>[];
    for (final p in parts) {
      if (p.length > 2) {
        if (p.length.isOdd) {
          return (bytes: const <int>[], err: '这一段长度是奇数：$p');
        }
        for (var i = 0; i < p.length; i += 2) {
          final piece = p.substring(i, i + 2);
          final v = int.tryParse(piece, radix: 16);
          if (v == null) {
            return (bytes: const <int>[], err: '非法字符：$piece（在 $p 第 ${i + 1} 个字符）');
          }
          out.add(v);
        }
      } else {
        final v = int.tryParse(p, radix: 16);
        if (v == null) return (bytes: const <int>[], err: '非法字节：$p');
        out.add(v);
      }
    }
    return (bytes: out, err: null);
  }

  /// TX 回显：字节 + 校验和 + 分包（无回执通道也能确认到底发出去了什么）
  static String _txLine(List<int> bytes) {
    final hex = bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(' ');
    final sum = bytes.fold<int>(0, (a, b) => (a + b) & 0xFF);
    return 'TX ${bytes.length}B: $hex | sum=${sum.toRadixString(16).padLeft(2, '0').toUpperCase()}';
  }
}
