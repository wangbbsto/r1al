import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/data/module_catalog.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/rgb.dart';
import '../core/theme.dart';

/// RGB 氛围灯（0xB9，对齐官方 pages/rgb）
/// 两组：0=分区联动 1=整车效果；36 条指令 × 7B
class RgbPage extends StatefulWidget {
  const RgbPage({super.key});

  @override
  State<RgbPage> createState() => _RgbPageState();
}

class _RgbPageState extends State<RgbPage> {
  int _select = 0;
  List<RgbItem> _items = [];
  Uint8List _raw = Uint8List(RgbCodec.configLen);
  String _msg = '等待模块自动同步氛围灯配置';
  bool _loading = false;
  bool _saving = false;
  StreamSubscription? _rxSub;
  Timer? _timer;

  static const _tabs = ['分区联动', '整车效果'];
  static const _quickColors = [
    '22D3EE',
    '0DF2A3',
    'A855F7',
    'F472B6',
    'FBBF24',
    'F87171',
    '38BDF8',
    'FFFFFF',
    'FF00FF',
    '00FF00',
    'FF0000',
    '0000FF',
  ];

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _load();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type != Op.rgb) return;
    if (f.data.length == 1 && f.data[0] == 0xFF) {
      // 未安装氛围灯模块
      _timer?.cancel();
      if (mounted) {
        setState(() {
          _items = [];
          _loading = false;
          _msg = '此功能需车辆有氛围灯模块或已安装氛围灯模块';
        });
      }
      return;
    }
    if (f.data.length == RgbCodec.configLen) {
      _timer?.cancel();
      if (!mounted) return;
      setState(() {
        _raw = Uint8List.fromList(f.data);
        _items = RgbCodec.parse(f.data, _select, _tabs[_select]);
        _loading = false;
        _saving = false;
        _msg = _items.isEmpty
            ? '模块未配置当前组氛围灯，点击下方添加'
            : '已加载 ${_items.length} 条氛围灯指令';
      });
    }
  }

  Future<void> _load() async {
    if (!ble.ble.isConnected) {
      setState(() {
        _loading = false;
        _items = [];
        _msg = '蓝牙未连接，请先连接设备';
      });
      return;
    }
    setState(() {
      _loading = true;
      _msg = '正在同步${_tabs[_select]}配置';
    });
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 6), () {
      if (mounted) {
        setState(() {
          _loading = false;
          _msg = '未收到 256 字节 RGB 配置回包，请确认蓝牙密码已通过且模块在线';
        });
      }
    });
    try {
      await ble.ble.send(Op.rgb, [0, _select]);
    } catch (e) {
      _timer?.cancel();
      if (mounted) {
        setState(() {
          _loading = false;
          _msg = '同步氛围灯失败：$e';
        });
      }
    }
  }

  void _switchTab(int i) {
    if (i == _select) return;
    setState(() {
      _select = i;
      _items = [];
      _loading = true;
      _msg = '正在切换氛围灯配置组';
    });
    _load();
  }

  /// 写入并等回读校验
  Future<void> _save() async {
    if (_saving || !ble.ble.isConnected) {
      if (!ble.ble.isConnected) _toast('先连接蓝牙');
      return;
    }
    final cfg = RgbCodec.encode(_items, _select, _raw);
    setState(() {
      _saving = true;
      _msg = '正在写入 RGB 配置并等待回读校验';
    });
    try {
      await ble.ble.send(Op.rgb, RgbCodec.buildWritePayload(_select, cfg));
      _timer?.cancel();
      _timer = Timer(const Duration(seconds: 6), () {
        if (mounted) {
          setState(() {
            _saving = false;
            _msg = '写入回读校验超时，请重新读取确认模块状态';
          });
        }
      });
    } catch (e) {
      setState(() {
        _saving = false;
        _msg = '写入失败：$e';
      });
    }
  }

  Future<void> _test(int idx) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    try {
      await ble.ble.send(Op.rgb, [2, _select, idx]);
      _toast('测试指令已发送');
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  Future<void> _removeAll() async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除「${_tabs[_select]}」当前全部氛围灯指令？'),
        content: const Text('写入后才会同步到模块'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child:
                  const Text('删除', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await ble.ble.send(Op.rgb, [3, _select]);
      setState(() {
        _items = [];
        _msg = '已请求模块清空当前组配置';
      });
      _toast('删除指令已发送');
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  Future<void> _editItem(int idx, {bool cmd = false}) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final item = _items[idx];
    if (cmd) {
      // 选择快捷指令码（按钮组 → 选项）
      final group = await showModalBottomSheet<String>(
        context: context,
        builder: (ctx) => SafeArea(
          child: ListView(
            children: [
              const ListTile(
                  title: Text('选择快捷指令',
                      style: TextStyle(fontWeight: FontWeight.w700))),
              for (final (name, _) in ModuleCatalog.buttonGroups)
                ListTile(
                  title: Text(name),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.pop(ctx, name),
                ),
            ],
          ),
        ),
      );
      if (group == null || !mounted) return;
      final items =
          ModuleCatalog.buttonGroups.firstWhere((g) => g.$1 == group).$2;
      final label = await showModalBottomSheet<String>(
        context: context,
        builder: (ctx) => SafeArea(
          child: ListView(
            children: [
              ListTile(
                  title: Text(group,
                      style: const TextStyle(fontWeight: FontWeight.w700))),
              for (final (name, _) in items)
                ListTile(
                    title: Text(name), onTap: () => Navigator.pop(ctx, name)),
            ],
          ),
        ),
      );
      if (label == null || !mounted) return;
      final code = items.firstWhere((e) => e.$1 == label).$2;
      setState(() {
        _items[idx] = RgbItem(
            cmd: code,
            run: item.run,
            addr: item.addr,
            color: item.color,
            bright: item.bright,
            breathe: item.breathe,
            blink: item.blink,
            effect: item.effect);
        _msg = '配置已修改，写入后才会保存到模块';
      });
    }
  }

  void _editField(int idx, String field, int v) {
    final it = _items[idx];
    setState(() {
      _items[idx] = RgbItem(
          cmd: it.cmd,
          run: field == 'run' ? v : it.run,
          addr: field == 'addr' ? v : it.addr,
          color: it.color,
          bright: field == 'bright' ? v : it.bright,
          breathe: field == 'breathe' ? v : it.breathe,
          blink: field == 'blink' ? v : it.blink,
          effect: field == 'effect' ? v : it.effect);
      _msg = '配置已修改，写入后才会保存到模块';
    });
  }

  void _setColor(int idx, String color) {
    final it = _items[idx];
    setState(() {
      _items[idx] = RgbItem(
          cmd: it.cmd,
          run: it.run,
          addr: it.addr,
          color: color,
          bright: it.bright,
          breathe: it.breathe,
          blink: it.blink,
          effect: it.effect);
      _msg = '配置已修改，写入后才会保存到模块';
    });
  }

  void _add() {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (_items.length >= RgbCodec.itemCount) {
      _toast('已达 36 条上限');
      return;
    }
    setState(() {
      _items.add(RgbItem(
          cmd: 1,
          run: 1,
          addr: _select == 0 ? 1 : 2,
          color: 'FF00FF',
          bright: 20));
      _msg = '配置已修改，写入后才会保存到模块';
    });
  }

  void _remove(int idx) {
    setState(() {
      _items.removeAt(idx);
      _msg = '配置已修改，写入后才会保存到模块';
    });
  }

  void _toast(String m) {
    R1Toast.show(context, m);
  }

  String _cmdName(int code) =>
      ModuleCatalog.buttonName(code) ??
      'TSL 按钮 0x${code.toRadixString(16).toUpperCase().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('氛围灯',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            tooltip: '重新同步',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '写入中…' : '保存'),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_msg.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(_msg,
                          style: const TextStyle(
                              color: Colors.grey, fontSize: 12)),
                    ),
                  ],
                ),
              ),
            DefaultTabController(
              length: 2,
              child: Column(
                children: [
                  TabBar(
                    labelColor: const Color(0xFF3CBE7E),
                    unselectedLabelColor: Colors.grey,
                    tabs: const [Tab(text: '分区联动'), Tab(text: '整车效果')],
                    onTap: _switchTab,
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: _items.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.lightbulb_outline,
                              size: 48, color: Colors.grey),
                          const SizedBox(height: 12),
                          Text(_loading ? '同步中…' : '暂无氛围灯指令',
                              style: const TextStyle(color: Colors.grey)),
                          const SizedBox(height: 6),
                          if (!_loading)
                            TextButton.icon(
                              onPressed: _load,
                              icon: const Icon(Icons.refresh),
                              label: const Text('重新同步'),
                            ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: _items.length,
                      itemBuilder: (_, i) => _itemCard(i),
                    ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _add,
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('添加指令'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton(
                    onPressed: _items.isEmpty ? null : _removeAll,
                    child: const Text('删除全部'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _itemCard(int i) {
    final it = _items[i];
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('第 ${i + 1} 条',
                    style: const TextStyle(
                        color: Colors.blueGrey,
                        fontSize: 12,
                        fontFamily: 'monospace')),
                const Spacer(),
                IconButton(
                  tooltip: '删除',
                  iconSize: 18,
                  onPressed: () => _remove(i),
                  icon: const Icon(Icons.close, color: Colors.grey),
                ),
              ],
            ),
            InkWell(
              onTap: () => _editItem(i, cmd: true),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    const SizedBox(width: 64, child: Text('触发按钮')),
                    Expanded(
                        child: Text(_cmdName(it.cmd),
                            style:
                                const TextStyle(fontWeight: FontWeight.w600))),
                    const Icon(Icons.chevron_right,
                        size: 18, color: Colors.grey),
                  ],
                ),
              ),
            ),
            Row(
              children: [
                const SizedBox(width: 64, child: Text('运行')),
                Expanded(
                  child: Switch(
                    value: it.run == 1,
                    activeTrackColor: const Color(0xFF3CBE7E),
                    onChanged: (v) => _editField(i, 'run', v ? 1 : 0),
                  ),
                ),
              ],
            ),
            Row(
              children: [
                const SizedBox(width: 64, child: Text('颜色')),
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    children: [
                      for (final c in _quickColors)
                        GestureDetector(
                          onTap: () => _setColor(i, c),
                          child: Container(
                            width: 26,
                            height: 26,
                            decoration: BoxDecoration(
                              color:
                                  Color(0xFF000000 | int.parse(c, radix: 16)),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                  color: it.color == c
                                      ? Colors.white
                                      : Colors.grey,
                                  width: it.color == c ? 2 : 1),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            Row(
              children: [
                const SizedBox(width: 64, child: Text('亮度')),
                Expanded(
                  child: Slider(
                    value: it.bright.toDouble(),
                    max: 31,
                    divisions: 31,
                    label: '${it.bright}',
                    onChanged: (v) => _editField(i, 'bright', v.round()),
                  ),
                ),
              ],
            ),
            Row(
              children: [
                _miniStepper(
                    '呼吸', it.breathe, (v) => _editField(i, 'breathe', v)),
                _miniStepper('闪烁', it.blink, (v) => _editField(i, 'blink', v)),
                _miniStepper(
                    '特效', it.effect, (v) => _editField(i, 'effect', v)),
                const Spacer(),
                TextButton.icon(
                  onPressed: () => _test(i),
                  icon: const Icon(Icons.play_arrow,
                      size: 16, color: Color(0xFF3CBE7E)),
                  label: const Text('测试'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _miniStepper(String label, int v, ValueChanged<int> onChanged) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: const TextStyle(fontSize: 12, color: Colors.grey)),
        IconButton(
          iconSize: 16,
          visualDensity: VisualDensity.compact,
          onPressed: () => onChanged((v - 1).clamp(0, 31)),
          icon: const Icon(Icons.remove_circle_outline),
        ),
        Text('$v',
            style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
        IconButton(
          iconSize: 16,
          visualDensity: VisualDensity.compact,
          onPressed: () => onChanged((v + 1).clamp(0, 31)),
          icon: const Icon(Icons.add_circle_outline),
        ),
      ],
    );
  }
}
