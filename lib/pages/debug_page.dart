import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/proto/d933.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/param_table.dart';

/// 自建更强调试页：帧构造器 / hex直发 / 日志流 / 参数实时表
class DebugPage extends StatefulWidget {
  const DebugPage({super.key});

  @override
  State<DebugPage> createState() => _DebugPageState();
}

class _DebugPageState extends State<DebugPage>
    with SingleTickerProviderStateMixin {
  late TabController _tab;

  // 帧构造器
  int _opcode = Op.queryInfo;
  final _dataCtrl = TextEditingController();
  // hex 直发
  final _rawCtrl = TextEditingController();
  // 日志
  final List<String> _log = [];
  String _filter = '';
  bool _paused = false;

  @override
  void initState() {
    super.initState();
    _tab = TabController(length: 4, vsync: this);
    ble.ble.rxFrames.listen(_onFrame);
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (_paused) return;
    final hex = f.data
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(' ');
    final line =
        'RX 0x${f.type.toRadixString(16).toUpperCase()}  len=${f.data.length}  [$hex]';
    _pushLog(line);
  }

  void _pushLog(String line) {
    if (!mounted) return;
    setState(() {
      _log.add('${_log.length + 1}. $line');
      if (_log.length > 500) _log.removeAt(0);
    });
  }

  Future<void> _sendFrame() async {
    if (!ble.ble.isConnected) {
      _toast('未连接');
      return;
    }
    final data = <int>[];
    final s = _dataCtrl.text.trim();
    if (s.isNotEmpty) {
      for (final t in s.split(RegExp(r'[\s,，]+'))) {
        final v = int.tryParse(t, radix: 16);
        if (v == null || v > 0xFF) {
          _toast('数据字节非法: $t');
          return;
        }
        data.add(v);
      }
    }
    try {
      await ble.ble.send(_opcode, data);
      _pushLog(
          'TX 0x${_opcode.toRadixString(16).toUpperCase()}  len=${data.length}  [${data.map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join(' ')}]');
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

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content: Text(msg),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(milliseconds: 1200)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text('调试工具',
                  style:
                      TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            ),
          ),
          TabBar(
            controller: _tab,
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: const [
              Tab(text: '帧构造器'),
              Tab(text: 'hex直发'),
              Tab(text: '日志流'),
              Tab(text: '参数实时'),
            ],
          ),
          Expanded(
            child: TabBarView(
              controller: _tab,
              children: [
                _builderTab(),
                _rawTab(),
                _logTab(),
                const _LiveParams(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _builderTab() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        DropdownButtonFormField<int>(
          initialValue: _opcode,
          decoration: const InputDecoration(
              labelText: 'Opcode', border: OutlineInputBorder()),
          items: [
            for (final (name, op) in const [
              ('0xA0 查询设备信息', 0xA0),
              ('0xA1 免打扰', 0xA1),
              ('0xA2 按键事件', 0xA2),
              ('0xA3 写参数表', 0xA3),
              ('0xA4 恢复默认', 0xA4),
              ('0xA5 重启', 0xA5),
              ('0xA6 AP自动', 0xA6),
              ('0xA7 车辆控制', 0xA7),
              ('0xA8 蓝牙密码', 0xA8),
              ('0xAB 快捷指令配置', 0xAB),
              ('0xB0 关闭仪表', 0xB0),
              ('0xB9 氛围灯', 0xB9),
              ('0xBA 添加蓝牙按钮', 0xBA),
              ('0xBB 快捷指令测试', 0xBB),
              ('0xC0 自定义', 0xC0),
              ('0xC1 车辆类型', 0xC1),
              ('0xD0 仪表显示', 0xD0),
              ('0xF0 BLE host', 0xF0),
            ])
              DropdownMenuItem(value: op, child: Text(name)),
          ],
          onChanged: (v) => setState(() => _opcode = v ?? 0),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _dataCtrl,
          decoration: const InputDecoration(
            labelText: '数据（hex，空格分隔，可选）',
            hintText: '例如：01 02 03',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _sendFrame,
          icon: const Icon(Icons.send),
          label: const Text('发送业务帧（自动封装 55 7F + 校验）'),
        ),
        const SizedBox(height: 12),
        const Text('D933 命令速发：', style: TextStyle(color: Colors.grey)),
        Wrap(
          spacing: 8,
          children: [
            for (final p in D933Preset.presets)
              ActionChip(
                label: Text(p.name),
                onPressed: () async {
                  if (ble.ble.isConnected) {
                    await ble.ble.sendRaw(p.build());
                    _pushLog('RAW TX D933[${p.name}] '
                        '${p.build().map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join(' ')}');
                  } else {
                    _toast('未连接');
                  }
                },
              ),
          ],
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
            labelText: '裸帧 hex（空格分隔，不经 55 7F 封装）',
            hintText: 'D9 33 01 01 02 01 00 E9',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _sendRaw,
          icon: const Icon(Icons.send),
          label: const Text('发送裸帧'),
        ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('D933 帧校验说明',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Text(
                  '格式：D9 33 01 <子命令> <A> <B> 00 <XOR>\n'
                  'XOR = D9^33^01^子^A^B^00\n'
                  '例：01 02 01 → E9（tlssc）',
                  style: const TextStyle(color: Colors.grey, fontSize: 12),
                ),
              ],
            ),
          ),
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
                    labelText: '过滤（如 0xA0）',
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
              final isRx = line.startsWith('RX');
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
