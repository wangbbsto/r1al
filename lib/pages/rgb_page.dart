import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/data/module_catalog.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/rgb.dart';
import '../core/proto/rgb_ambient.dart';
import '../core/theme.dart';
import 'replica_kit.dart';

/// RGB 氛围灯（0xB9，对齐官方 pages/rgb）
/// 两组：0=分区联动 1=整车效果；36 条指令 × 7B
class RgbPage extends StatefulWidget {
  const RgbPage({super.key});

  @override
  State<RgbPage> createState() => _RgbPageState();
}

class _RgbPageState extends State<RgbPage> {
  int _select = 0;
  int _activeRgb = 0;
  List<RgbItem> _items = [];
  // ambient 新格式（官方 8B×31）：_isAmbient 由回包头 A5 4C 03 判定
  List<AmbientItem> _amb = [];
  bool _isAmbient = false;
  Uint8List _raw = Uint8List(RgbCodec.configLen);
  String _msg = '等待模块自动同步氛围灯配置';
  bool _loading = false;
  bool _saving = false;
  StreamSubscription? _rxSub;
  Timer? _timer;

  static const _tabs = ['氛围灯分组', '常用场景'];
  static const _ambTabs = ['联动灯效', '场景灯效'];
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
    if (f.data.length == RgbAmbientCodec.len &&
        RgbAmbientCodec.isAmbient(f.data)) {
      _timer?.cancel();
      if (!mounted) return;
      final list = RgbAmbientCodec.parse(f.data);
      setState(() {
        _isAmbient = true;
        _raw = Uint8List.fromList(f.data);
        _amb = list;
        _items = [];
        _loading = false;
        _saving = false;
        _msg = RgbAmbientCodec.available(f.data)
            ? '已同步 ${list.length} 条氛围灯配置（ambient）'
            : '模块未安装氛围灯，下面只是本机草稿';
      });
      return;
    }
    if (f.data.length == RgbCodec.configLen) {
      _timer?.cancel();
      if (!mounted) return;
      setState(() {
        _isAmbient = false;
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
    _timer = Timer(Duration(seconds: 6), () {
      if (mounted) {
        setState(() {
          _loading = false;
          _msg = '未收到 256 字节 RGB 配置回包，请确认蓝牙密码已通过且模块在线';
        });
      }
    });
    try {
      // ambient 协议读配置就是单字节 [0]；旧格式要 [0, select]。
      // 先按 ambient 读，2 秒内没回包再按旧格式补一次，靠回包头自动认格式。
      await ble.ble.send(Op.rgb, const [0]);
      Future.delayed(const Duration(seconds: 2), () {
        if (!mounted || _saving || !_loading) return;
        if (_isAmbient || _items.isNotEmpty) return;
        ble.ble.send(Op.rgb, [0, _select]).catchError((_) {});
      });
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
    if (_isAmbient) {
      setState(() {
        _select = i;
        _activeRgb = -1;
      });
      return;
    }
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
    if (_isAmbient) {
      final err = RgbAmbientCodec.validate(_amb);
      if (err != null) {
        _toast(err);
        return;
      }
      final cfg = RgbAmbientCodec.encode(_amb, _raw);
      setState(() {
        _saving = true;
        _msg = '正在写入氛围灯配置并等待回读校验';
      });
      try {
        await ble.ble.send(Op.rgb, RgbAmbientCodec.buildWritePayload(cfg));
      } catch (e) {
        setState(() {
          _saving = false;
          _msg = '写入失败：$e';
        });
        return;
      }
      _timer?.cancel();
      _timer = Timer(const Duration(seconds: 6), () {
        if (mounted) {
          setState(() {
            _saving = false;
            _msg = '操作未全部完成，部分配置可能已生效，请重新读取核对';
          });
        }
      });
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
      _timer = Timer(Duration(seconds: 6), () {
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
        content: Text('写入后才会同步到模块'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('删除', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (_isAmbient) {
      try {
        await ble.ble.send(Op.rgb, const [3]);
        if (!mounted) return;
        setState(() {
          _amb = _amb.where((e) => e.slot <= 1).toList();
          _msg = '已请求模块清空场景灯效，写入后再读一次确认';
        });
        _toast('清空指令已发送');
      } catch (e) {
        _toast('发送失败：$e');
      }
      return;
    }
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
              ListTile(
                  title: Text('选择快捷指令',
                      style: TextStyle(fontWeight: FontWeight.w700))),
              for (final (name, _) in ModuleCatalog.buttonGroups)
                ListTile(
                  title: Text(name),
                  trailing: Icon(Icons.chevron_right),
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
                      style: TextStyle(fontWeight: FontWeight.w700))),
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

  /// ambient 两 tab：0=联动灯效(slot 0/1)，1=场景灯效(slot>=2)
  List<AmbientItem> get _ambVisible => _isAmbient
      ? _amb.where((e) => _select == 0 ? e.slot <= 1 : e.slot >= 2).toList()
      : const [];

  void _ambUpdate(int slot, AmbientItem Function(AmbientItem) f) {
    setState(() {
      for (var i = 0; i < _amb.length; i++) {
        if (_amb[i].slot == slot) _amb[i] = f(_amb[i]);
      }
      _msg = '配置已修改，写入后才会保存到模块';
    });
  }

  void _ambAdd() {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (_amb.length >= RgbAmbientCodec.maxSlots) {
      _toast('已达 ${RgbAmbientCodec.maxSlots} 条上限');
      return;
    }
    final used = _amb.map((e) => e.slot).toSet();
    var slot = 2;
    while (used.contains(slot) && slot < RgbAmbientCodec.maxSlots) {
      slot++;
    }
    setState(() {
      _amb.add(AmbientItem(slot: slot, trigger: 0, zones: 63));
      _msg = '已添加一条场景，写入后才会保存到模块';
    });
  }

  void _ambRemove(int slot) {
    if (slot <= 1) {
      _toast('第 0、1 条是联动灯效基准，不能删除');
      return;
    }
    setState(() {
      _amb.removeWhere((e) => e.slot == slot);
      _msg = '配置已修改，写入后才会保存到模块';
    });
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

  // 配色统一走 App 主题（浅/深色自动切换）
  static Color get _wxRgbInk => Rv.main;
  static Color get _wxRgbMuted => Rv.sub;
  static Color get _wxRgbLine => Rv.line2;
  static Color get _wxRgbAccent => Rv.pri;

  Widget _buildReplica(BuildContext context) {
    return Scaffold(
      backgroundColor: Rv.bg,
      body: SafeArea(
          child: Padding(
              padding: EdgeInsets.fromLTRB(0, 12, 0, 0),
              child: Column(children: [
                Padding(
                    padding: EdgeInsets.symmetric(horizontal: 12),
                    child: _wxRgbTitle(context)),
                SizedBox(height: 10),
                Padding(
                    padding: EdgeInsets.symmetric(horizontal: 12),
                    child: Container(
                        decoration: BoxDecoration(
                            border:
                                Border(bottom: BorderSide(color: _wxRgbLine))),
                        child: Row(children: [
                          _wxRgbTab(0,
                              _isAmbient ? _ambTabs[0] : '氛围灯分组'),
                          _wxRgbTab(1,
                              _isAmbient ? _ambTabs[1] : '常用场景'),
                        ]))),
                Expanded(
                    child: ListView(
                        padding: EdgeInsets.fromLTRB(12, 0, 12, 12),
                        children: [
                      SizedBox(
                          height: 44,
                          child: Row(children: [
                            Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: _msg.contains('修改') ||
                                            _msg.contains('失败')
                                        ? Color(0xFFBA8550)
                                        : Color(0xFF418570))),
                            SizedBox(width: 6),
                            Expanded(
                                child: Text(_msg,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        color: _wxRgbMuted, fontSize: 11.5))),
                            TextButton(
                                onPressed: _loading ? null : _load,
                                child: Text('重新读取',
                                    style: TextStyle(
                                        color: _wxRgbAccent, fontSize: 11.5))),
                          ])),
                      if (_isAmbient)
                        _ambMasterRow(),
                      if (_isAmbient) ...[
                        if (_ambVisible.isEmpty)
                          Container(
                              margin: EdgeInsets.only(top: 12),
                              padding: EdgeInsets.all(32),
                              decoration: BoxDecoration(
                                  color: Rv.card,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: _wxRgbLine)),
                              child: Text(
                                  _loading
                                      ? '正在读取…'
                                      : (_select == 0
                                          ? '模块未返回联动灯效基准'
                                          : '暂无场景灯效，点右下角添加'),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                      color: _wxRgbMuted, fontSize: 13)))
                        else
                          ..._ambVisible.map(_ambCard),
                      ] else if (_items.isEmpty)
                        Container(
                            margin: EdgeInsets.only(top: 12),
                            padding: EdgeInsets.all(32),
                            decoration: BoxDecoration(
                                color: Rv.card,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: _wxRgbLine)),
                            child: Text(_loading ? '正在读取…' : '暂无场景',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                    color: _wxRgbMuted, fontSize: 13)))
                      else
                        ...List.generate(_items.length, _wxRgbCard),
                    ])),
                Container(
                  padding: EdgeInsets.fromLTRB(12, 6, 12, 7),
                  decoration: BoxDecoration(
                      color: Rv.card,
                      border: Border(top: BorderSide(color: _wxRgbLine))),
                  child: Row(children: [
                    SizedBox(
                        width: 44,
                        height: 44,
                        child: OutlinedButton(
                            onPressed: (_isAmbient
                                  ? _ambVisible.isEmpty
                                  : _items.isEmpty)
                              ? null
                              : _removeAll,
                            style: OutlinedButton.styleFrom(
                                padding: EdgeInsets.zero,
                                side: BorderSide(color: _wxRgbLine),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(8.5))),
                            child: Text('•••',
                                style: TextStyle(
                                    color: _wxRgbMuted, letterSpacing: 1.5)))),
                    SizedBox(width: 6),
                    if (_select == 1) ...[
                      Expanded(
                          child: _wxRgbBottomButton(
                              '添加场景',
                              Icons.add,
                              _isAmbient ? _ambAdd : _add,
                              primary: false)),
                      SizedBox(width: 6),
                    ],
                    Expanded(
                        child: _wxRgbBottomButton(_saving ? '写入中…' : '写入模块',
                            null, _saving ? null : _save,
                            primary: true)),
                  ]),
                ),
              ]))),
    );
  }

  Widget _wxRgbTitle(BuildContext context) {
    return RvHeader(
      title: '氛围灯光配置',
      onBack: () {
        if (Navigator.of(context).canPop()) Navigator.of(context).pop();
      },
      actions: [
        RvIconBtn(Icons.refresh,
            onTap: _loading ? null : _load, tooltip: '重新读取'),
      ],
    );
  }

  Widget _wxRgbTab(int value, String label) {
    final selected = _select == value;
    return Expanded(
        child: InkWell(
            splashFactory: NoSplash.splashFactory,
            highlightColor: Colors.transparent,
            onTap: () => _switchTab(value),
            child: SizedBox(
                height: 44,
                child: Stack(children: [
                  Center(
                      child: Text(label,
                          style: TextStyle(
                              color: selected ? _wxRgbAccent : _wxRgbMuted,
                              fontSize: 13.5,
                              fontWeight: selected
                                  ? FontWeight.w700
                                  : FontWeight.w500))),
                  if (selected)
                    Positioned(
                        left: 52,
                        right: 52,
                        bottom: 0,
                        child: Container(
                            height: 2.5,
                            decoration: BoxDecoration(
                                color: _wxRgbAccent,
                                borderRadius: BorderRadius.vertical(
                                    top: Radius.circular(2.5))))),
                ]))));
  }

  static const _ambTones = [
    'FF00FF',
    '22D3EE',
    '0DF2A3',
    'A855F7',
    'F472B6',
    'FBBF24',
    'F87171',
    'FFFFFF',
  ];

  /// 前两条联动灯效的可选触发码（官方 ambientValidTriggers 白名单）
  static const _ambTriggers = <int, String>{
    0: '不绑定触发',
    80: 'AP 开启',
    81: 'AP 关闭',
    84: '车门打开',
    85: '车门关闭',
    104: '任意车门打开',
    105: '任意车门关闭',
    153: '转向灯 左',
    154: '转向灯 右',
    155: '双闪开启',
    156: '双闪关闭',
  };

  String _ambTitle(AmbientItem it) {
    if (it.slot == 0) return '联动灯效 1';
    if (it.slot == 1) return '联动灯效 2';
    return '场景 ${it.slot - 1}';
  }

  Color _ambColor(AmbientItem it) {
    final c = RgbAmbientCodec.normalizeColor(it.color);
    return Color(int.parse('FF${c.substring(0, 6)}', radix: 16));
  }

  /// 氛围灯总开关（ambient 头 byte3 bit0）
  Widget _ambMasterRow() {
    final ok = _raw.length == RgbAmbientCodec.len;
    final avail = ok && RgbAmbientCodec.available(_raw);
    final on = ok && RgbAmbientCodec.enabled(_raw);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
      decoration: BoxDecoration(
          color: Rv.card,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: _wxRgbLine)),
      child: Row(children: [
        Icon(Icons.lightbulb_outline, size: 16, color: _wxRgbAccent),
        const SizedBox(width: 7),
        Text('氛围灯总开关',
            style: TextStyle(
                color: _wxRgbInk, fontSize: 12.5, fontWeight: FontWeight.w600)),
        const Spacer(),
        Text(avail ? '模块已安装' : '未检测到模块',
            style: TextStyle(
                color: avail ? Rv.green : _wxRgbMuted, fontSize: 11)),
        Transform.scale(
            scale: 0.78,
            child: Switch(
                value: on,
                onChanged: (v) {
                  if (!ok) return;
                  setState(() {
                    _raw[3] = (_raw[3] & 0xFE) | (v ? 1 : 0);
                    _msg = '总开关已修改，写入后才会保存到模块';
                  });
                })),
      ]),
    );
  }

  Widget _ambCard(AmbientItem it) {
    final expanded = _activeRgb == it.slot;
    final tone = _ambColor(it);
    final on = it.run == 1;
    return Container(
      margin: const EdgeInsets.only(bottom: 7),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
          color: Rv.card,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: _wxRgbLine)),
      child: Column(children: [
        InkWell(
          splashFactory: NoSplash.splashFactory,
          highlightColor: Colors.transparent,
          onTap: () => setState(() => _activeRgb = expanded ? -1 : it.slot),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
            child: Row(children: [
              Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                      color: on ? tone : tone.withValues(alpha: 0.28),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                          color: on ? tone : _wxRgbLine, width: 1))),
              const SizedBox(width: 10),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    Text(_ambTitle(it),
                        style: TextStyle(
                            color: _wxRgbInk,
                            fontSize: 13,
                            fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(
                        it.trigger == 0
                            ? '未绑定触发 · 分区 ${it.zones}'
                            : '${_ambTriggers[it.trigger] ?? '触发码 ${it.trigger}'} · 分区 ${it.zones}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: _wxRgbMuted, fontSize: 11)),
                  ])),
              Transform.scale(
                  scale: 0.78,
                  child: Switch(
                      value: on,
                      onChanged: (v) => _ambUpdate(
                          it.slot, (e) => e..run = v ? 1 : 0))),
              Icon(expanded ? Icons.expand_less : Icons.expand_more,
                  size: 18, color: _wxRgbMuted),
            ]),
          ),
        ),
        if (expanded) ...[
          Container(height: 1, color: _wxRgbLine),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 12),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('颜色',
                      style: TextStyle(
                          color: _wxRgbMuted,
                          fontSize: 11,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  Wrap(spacing: 7, runSpacing: 7, children: [
                    ..._ambTones.map((c) => InkWell(
                        borderRadius: BorderRadius.circular(7),
                        onTap: () => _ambUpdate(
                            it.slot, (e) => e..color = c),
                        child: Container(
                            width: 30,
                            height: 30,
                            decoration: BoxDecoration(
                                color: Color(
                                    int.parse('FF$c', radix: 16)),
                                borderRadius: BorderRadius.circular(7),
                                border: Border.all(
                                    color: RgbAmbientCodec.normalizeColor(
                                                it.color) ==
                                            c
                                        ? _wxRgbAccent
                                        : _wxRgbLine,
                                    width: RgbAmbientCodec.normalizeColor(
                                                it.color) ==
                                            c
                                        ? 2
                                        : 1))))),
                    InkWell(
                        borderRadius: BorderRadius.circular(7),
                        onTap: () => _ambPickHex(it),
                        child: Container(
                            width: 30,
                            height: 30,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                                color: R1Theme.cardSoft,
                                borderRadius: BorderRadius.circular(7),
                                border: Border.all(color: _wxRgbLine)),
                            child: Text('hex',
                                style: TextStyle(
                                    color: _wxRgbMuted, fontSize: 9.5)))),
                  ]),
                  const SizedBox(height: 12),
                  _ambStepper('亮度', it.bright, 0, 20,
                      (v) => _ambUpdate(it.slot, (e) => e..bright = v)),
                  const SizedBox(height: 8),
                  _ambStepper('分区', it.zones, 0, 63,
                      (v) => _ambUpdate(it.slot, (e) => e..zones = v)),
                  const SizedBox(height: 12),
                  Text('呼吸',
                      style: TextStyle(
                          color: _wxRgbMuted,
                          fontSize: 11,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  Row(children: [
                    for (var b = 0; b < 4; b++) ...[
                      Expanded(
                          child: InkWell(
                              borderRadius: BorderRadius.circular(8),
                              onTap: () => _ambUpdate(
                                  it.slot, (e) => e..breathe = b),
                              child: Container(
                                  height: 30,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                      color: it.breathe == b
                                          ? _wxRgbAccent
                                              .withValues(alpha: 0.14)
                                          : R1Theme.cardSoft,
                                      borderRadius:
                                          BorderRadius.circular(8),
                                      border: Border.all(
                                          color: it.breathe == b
                                              ? _wxRgbAccent
                                              : _wxRgbLine)),
                                  child: Text(
                                      const ['关', '慢', '中', '快'][b],
                                      style: TextStyle(
                                          color: it.breathe == b
                                              ? _wxRgbAccent
                                              : _wxRgbMuted,
                                          fontSize: 11.5,
                                          fontWeight: it.breathe == b
                                              ? FontWeight.w700
                                              : FontWeight.w500))))),
                      if (b != 3) const SizedBox(width: 6),
                    ],
                  ]),
                  const SizedBox(height: 12),
                  InkWell(
                    splashFactory: NoSplash.splashFactory,
                    highlightColor: Colors.transparent,
                    onTap: () => _ambPickTrigger(it),
                    child: Container(
                        height: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                            color: R1Theme.cardSoft,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: _wxRgbLine)),
                        child: Row(children: [
                          Text('触发',
                              style: TextStyle(
                                  color: _wxRgbMuted, fontSize: 12)),
                          const SizedBox(width: 10),
                          Expanded(
                              child: Text(
                                  _ambTriggers[it.trigger] ??
                                      '触发码 ${it.trigger}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      color: _wxRgbInk, fontSize: 12.5))),
                          Icon(Icons.chevron_right,
                              size: 16, color: _wxRgbMuted),
                        ])),
                  ),
                  if (it.slot >= 2) ...[
                    const SizedBox(height: 10),
                    Align(
                        alignment: Alignment.centerLeft,
                        child: InkWell(
                            onTap: () => _ambRemove(it.slot),
                            child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    vertical: 4, horizontal: 2),
                                child: Text('删除这条场景',
                                    style: TextStyle(
                                        color: Rv.danger,
                                        fontSize: 11.5))))),
                  ],
                ]),
          ),
        ],
      ]),
    );
  }

  Widget _ambStepper(
      String label, int v, int lo, int hi, ValueChanged<int> onChanged) {
    return Row(children: [
      Text(label, style: TextStyle(color: _wxRgbMuted, fontSize: 12)),
      const Spacer(),
      _ambMini(Icons.remove, v > lo ? () => onChanged(v - 1) : null),
      SizedBox(
          width: 46,
          child: Text('$v',
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: _wxRgbInk,
                  fontSize: 13,
                  fontWeight: FontWeight.w700))),
      _ambMini(Icons.add, v < hi ? () => onChanged(v + 1) : null),
    ]);
  }

  Widget _ambMini(IconData icon, VoidCallback? onTap) {
    return InkWell(
        borderRadius: BorderRadius.circular(7),
        onTap: onTap,
        child: Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
                color: R1Theme.cardSoft,
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: _wxRgbLine)),
            child: Icon(icon,
                size: 15,
                color: onTap == null ? _wxRgbLine : _wxRgbMuted)));
  }

  Widget _wxRgbCard(int i) {
    final it = _items[i];
    final expanded = _activeRgb == i;
    return Container(
      margin: EdgeInsets.only(bottom: 7),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
          color: Rv.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: _wxRgbLine),
          boxShadow: expanded
              ? [
                  BoxShadow(
                      color: Color(0x0D14293F),
                      blurRadius: 9,
                      offset: Offset(0, 2))
                ]
              : null),
      child: Material(
          color: Colors.transparent,
          child: Column(children: [
            InkWell(
                splashFactory: NoSplash.splashFactory,
                highlightColor: Colors.transparent,
                onTap: () => setState(() => _activeRgb = expanded ? -1 : i),
                child: Padding(
                    padding: EdgeInsets.all(11),
                    child: Row(children: [
                      Container(
                          width: 21,
                          height: 21,
                          decoration: BoxDecoration(
                              color: _rgbColor(it.color),
                              borderRadius: BorderRadius.circular(6.5),
                              border: Border.all(color: Color(0x596C7F94)))),
                      SizedBox(width: 8),
                      Expanded(
                          child: Text(_cmdName(it.cmd),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  color: _wxRgbInk,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700))),
                      Text(it.run == 1 ? '启用' : '停用',
                          style: TextStyle(color: _wxRgbMuted, fontSize: 11.5)),
                      SizedBox(width: 8),
                      Icon(
                          expanded
                              ? Icons.keyboard_arrow_up
                              : Icons.keyboard_arrow_down,
                          size: 18,
                          color: _wxRgbMuted),
                    ]))),
            if (expanded)
              Padding(
                  padding: EdgeInsets.fromLTRB(12, 0, 12, 4),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _wxRgbPreview(it),
                        SizedBox(height: 12),
                        RvField(
                            label: '触发场景',
                            value: _cmdName(it.cmd),
                            onTap: () => _editItem(i, cmd: true)),
                        SizedBox(height: 12),
                        Row(children: [
                          Expanded(
                              child: Text('目标',
                                  style: TextStyle(
                                      color: _wxRgbInk,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600))),
                          Text(_select == 0 ? '氛围灯分组' : '常用场景',
                              style:
                                  TextStyle(color: _wxRgbMuted, fontSize: 12)),
                        ]),
                        SizedBox(height: 12),
                        Row(children: [
                          Expanded(
                              child: Text('颜色',
                                  style: TextStyle(
                                      color: _wxRgbInk,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600))),
                          InkWell(
                              onTap: () => _editHex(i),
                              child: Container(
                                  height: 34,
                                  padding: EdgeInsets.symmetric(horizontal: 8),
                                  decoration: BoxDecoration(
                                      color: Color(0xFFEEF3F7),
                                      borderRadius: BorderRadius.circular(7),
                                      border: Border.all(color: _wxRgbLine)),
                                  child: Center(
                                      child: Text(
                                          '#${RgbCodec.normalizeColor(it.color)}',
                                          style: TextStyle(
                                              color: _wxRgbMuted,
                                              fontSize: 12.5,
                                              fontFamily: 'Roboto'))))),
                        ]),
                        GridView.count(
                            crossAxisCount: 8,
                            shrinkWrap: true,
                            physics: NeverScrollableScrollPhysics(),
                            childAspectRatio: 1,
                            children: [
                              for (final c in _quickColors) _wxRgbTone(i, c)
                            ]),
                        Container(
                            decoration: BoxDecoration(
                                border:
                                    Border(top: BorderSide(color: _wxRgbLine))),
                            padding: EdgeInsets.symmetric(vertical: 5),
                            child: Column(children: [
                              _wxRgbParameter('亮度', it.bright,
                                  (v) => _editField(i, 'bright', v)),
                              _wxRgbParameter('呼吸', it.breathe,
                                  (v) => _editField(i, 'breathe', v)),
                              _wxRgbParameter('闪烁', it.blink,
                                  (v) => _editField(i, 'blink', v)),
                              _wxRgbParameter('特效', it.effect,
                                  (v) => _editField(i, 'effect', v)),
                            ])),
                        Container(
                            decoration: BoxDecoration(
                                border: Border.symmetric(
                                    horizontal: BorderSide(color: _wxRgbLine))),
                            child: Column(children: [
                              _wxRgbSwitchRow('启用场景联动', it.run == 1,
                                  key: ValueKey('rgb-run-$i'),
                                  onTap: () => _editField(
                                      i, 'run', it.run == 1 ? 0 : 1)),
                              _wxRgbSwitchRow('覆盖原车转向', it.effect == 1,
                                  onTap: () => _editField(
                                      i, 'effect', it.effect == 1 ? 0 : 1)),
                            ])),
                        Padding(
                            padding: EdgeInsets.symmetric(vertical: 4),
                            child: Text('开启后，转向灯触发时使用此处配置',
                                style: TextStyle(
                                    color: _wxRgbMuted,
                                    fontSize: 11.5,
                                    height: 1.5))),
                        Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              TextButton.icon(
                                  onPressed: _msg.contains('修改')
                                      ? null
                                      : () => _test(i),
                                  icon: Icon(Icons.send_outlined,
                                      size: 16, color: _wxRgbAccent),
                                  label: Text('测试已保存灯效',
                                      style: TextStyle(
                                          color: _wxRgbAccent, fontSize: 12))),
                              TextButton.icon(
                                  onPressed: () => _remove(i),
                                  icon: Icon(Icons.delete_outline,
                                      size: 16, color: Color(0xFFA04444)),
                                  label: Text('删除',
                                      style: TextStyle(
                                          color: Color(0xFFA04444),
                                          fontSize: 12))),
                            ]),
                      ])),
          ])),
    );
  }

  Widget _wxRgbPreview(RgbItem it) {
    return Container(
        padding: EdgeInsets.fromLTRB(12, 11, 12, 17.5),
        decoration: BoxDecoration(
            gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color(0xFF364250),
                  Color(0xFF18222E),
                  Color(0xFF111922)
                ]),
            borderRadius: BorderRadius.circular(9)),
        child: Column(children: [
          Row(children: [
            Expanded(
                child: Text('灯效预览',
                    style:
                        TextStyle(color: Color(0xFFF1F4F8), fontSize: 11.5))),
            Text('#${RgbCodec.normalizeColor(it.color)}',
                style: TextStyle(
                    color: Color(0xFFC3CFDB),
                    fontSize: 11.5,
                    fontFamily: 'Roboto'))
          ]),
          SizedBox(height: 15),
          Container(
              height: 5,
              margin: EdgeInsets.symmetric(horizontal: 2),
              padding: EdgeInsets.all(1),
              decoration: BoxDecoration(
                  color: Color(0xFF08121B),
                  borderRadius: BorderRadius.circular(20),
                  boxShadow: [
                    BoxShadow(
                        color: Color(0xFF506171),
                        offset: Offset(0, 1),
                        blurRadius: .5)
                  ]),
              child: Container(
                  decoration: BoxDecoration(
                      color: _rgbColor(it.color),
                      borderRadius: BorderRadius.circular(20),
                      boxShadow: [
                    BoxShadow(
                        color: _rgbColor(it.color),
                        blurRadius: 11,
                        spreadRadius: 1)
                  ]))),
        ]));
  }

  Widget _wxRgbTone(int i, String color) {
    final picked = RgbCodec.normalizeColor(_items[i].color) == color;
    return InkWell(
        onTap: () => _setColor(i, color),
        child: Center(
            child: Container(
                width: 25,
                height: 25,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border:
                        picked ? Border.all(color: _wxRgbInk, width: 2) : null),
                child: Container(
                    width: 19,
                    height: 19,
                    decoration: BoxDecoration(
                        color: _rgbColor(color),
                        shape: BoxShape.circle,
                        border: Border.all(color: Color(0x2E23394B)))))));
  }

  Widget _wxRgbParameter(String label, int value, ValueChanged<int> onChanged) {
    return SizedBox(
        height: 37,
        child: Row(children: [
          SizedBox(
              width: 42,
              child: Text(label,
                  style: TextStyle(color: _wxRgbInk, fontSize: 13))),
          Expanded(
              child: SliderTheme(
                  data: SliderThemeData(
                      trackHeight: 4,
                      thumbShape: RoundSliderThumbShape(enabledThumbRadius: 6),
                      overlayShape: SliderComponentShape.noOverlay),
                  child: Slider(
                      value: value.toDouble(),
                      min: 0,
                      max: 31,
                      activeColor: _wxRgbAccent,
                      inactiveColor: _wxRgbLine,
                      onChanged: (v) => onChanged(v.round())))),
          SizedBox(
              width: 26,
              child: Text('$value',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                      color: _wxRgbMuted,
                      fontSize: 12.5,
                      fontFamily: 'Roboto'))),
        ]));
  }

  Widget _wxRgbSwitchRow(String label, bool value,
      {Key? key, required VoidCallback onTap}) {
    return SizedBox(
        height: 52,
        child: Row(children: [
          Expanded(
              child: Text(label,
                  style: TextStyle(color: _wxRgbInk, fontSize: 13.5))),
          RvSwitch(
            switchKey: key,
            value: value,
            onChanged: (_) => onTap(),
          ),
        ]));
  }

  Widget _wxRgbBottomButton(String text, IconData? icon, VoidCallback? onTap,
      {required bool primary}) {
    return primary
        ? RvPrimaryBtn(text, icon: icon, onTap: onTap, height: 46)
        : RvSoftBtn(text, icon: icon, onTap: onTap, height: 46);
  }

  Future<void> _ambPickTrigger(AmbientItem it) async {
    final code = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Align(
                alignment: Alignment.centerLeft,
                child: Text('选择触发',
                    style: TextStyle(
                        color: _wxRgbInk,
                        fontSize: 14,
                        fontWeight: FontWeight.w700)))),
        Flexible(
            child: ListView(shrinkWrap: true, children: [
          for (final e in _ambTriggers.entries)
            ListTile(
                dense: true,
                title: Text(e.value,
                    style: TextStyle(
                        color: e.key == it.trigger ? _wxRgbAccent : _wxRgbInk,
                        fontSize: 13.5,
                        fontWeight: e.key == it.trigger
                            ? FontWeight.w700
                            : FontWeight.w500)),
                trailing: Text(
                    e.key == 0 ? '—' : '0x${e.key.toRadixString(16).toUpperCase()}',
                    style: TextStyle(color: _wxRgbMuted, fontSize: 11)),
                onTap: () => Navigator.pop(ctx, e.key)),
        ])),
        const SizedBox(height: 6),
      ])),
    );
    if (code == null) return;
    if (it.slot <= 1 &&
        code != 0 &&
        !RgbAmbientCodec.triggerWhitelist.contains(code)) {
      _toast('联动灯效只能用白名单触发');
      return;
    }
    _ambUpdate(it.slot, (e) => e..trigger = code);
  }

  Future<void> _ambPickHex(AmbientItem it) async {
    final ctrl = TextEditingController(
        text: RgbAmbientCodec.normalizeColor(it.color));
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('输入颜色（6 位十六进制）'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 6,
          textCapitalization: TextCapitalization.characters,
          decoration: const InputDecoration(
              hintText: 'FF00FF', counterText: '', isCollapsed: true),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true), child: Text('确定')),
        ],
      ),
    );
    if (ok != true) return;
    final v = ctrl.text.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    if (v.length != 6) {
      _toast('要 6 位十六进制，例如 FF00FF');
      return;
    }
    _ambUpdate(it.slot, (e) => e..color = v.toUpperCase());
  }

  Future<void> _editHex(int i) async {
    final ctrl =
        TextEditingController(text: RgbCodec.normalizeColor(_items[i].color));
    final value = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
                title: Text('设置 RGB 颜色'),
                content: TextField(
                    controller: ctrl,
                    maxLength: 6,
                    autofocus: true,
                    decoration:
                        InputDecoration(prefixText: '#', hintText: 'RRGGBB')),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx), child: Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, ctrl.text),
                      child: Text('确定'))
                ]));
    ctrl.dispose();
    if (value == null || !mounted) return;
    final clean = value.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    if (clean.length != 6) {
      _toast('请输入 6 位 RGB 色值');
      return;
    }
    _setColor(i, clean.toUpperCase());
  }

  @override
  Widget build(BuildContext context) => _buildReplica(context);

  Widget _buildRejectedV2(BuildContext context) {
    final bg = Color(0xFFF2F5F8);
    final accent = Color(0xFF305F96);
    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        title: Text('氛围灯设置'),
        actions: [
          IconButton(
            tooltip: '重新读取',
            onPressed: _loading ? null : _load,
            icon: Icon(Icons.refresh, color: accent),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: Color(0xFFDCE5EB)),
              ),
              child: Row(children: [
                Icon(Icons.circle,
                    size: 7,
                    color: _msg.contains('修改')
                        ? Color(0xFFBA8550)
                        : Color(0xFF418570)),
                SizedBox(width: 7),
                Expanded(
                    child: Text(_msg.isEmpty ? '模块配置已同步' : _msg,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            TextStyle(color: Color(0xFF526678), fontSize: 11))),
                TextButton(
                    onPressed: _loading ? null : _load, child: Text('重新读取')),
              ]),
            ),
          ),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: 12),
            child: Container(
              padding: EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: Color(0xFFEEF3F7),
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: Color(0xFFDCE5EB)),
              ),
              child: Row(children: [
                Expanded(child: _rgbGroupTab(0, '分区联动')),
                Expanded(child: _rgbGroupTab(1, '整车效果')),
              ]),
            ),
          ),
          Expanded(
            child: _items.isEmpty
                ? Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.lightbulb_outline,
                        size: 46, color: Color(0xFF526678)),
                    SizedBox(height: 9),
                    Text(_loading ? '正在读取…' : '暂无场景，点击下方新增场景',
                        style: TextStyle(color: Color(0xFF526678))),
                  ]))
                : ListView.builder(
                    padding: EdgeInsets.all(12),
                    itemCount: _items.length,
                    itemBuilder: (_, i) => _rgbReplicaCard(i),
                  ),
          ),
          Container(
            padding: EdgeInsets.fromLTRB(12, 7, 12, 10),
            decoration: BoxDecoration(
                color: Colors.white,
                border: Border(top: BorderSide(color: Color(0xFFDCE5EB)))),
            child: Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _add,
                  icon: Icon(Icons.add),
                  label: Text('添加场景'),
                ),
              ),
              SizedBox(width: 8),
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: accent),
                  onPressed: _saving ? null : _save,
                  icon: Icon(Icons.save_outlined, size: 17),
                  label: Text(_saving ? '写入中…' : '写入模块'),
                ),
              ),
              SizedBox(width: 6),
              IconButton(
                tooltip: '删除全部',
                onPressed: _items.isEmpty ? null : _removeAll,
                icon: Icon(Icons.delete_outline, color: Color(0xFFA04444)),
              ),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _rgbGroupTab(int value, String label) {
    final selected = _select == value;
    return GestureDetector(
      onTap: () => _switchTab(value),
      child: Container(
        height: 38,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? Color(0xFF305F96) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(label,
            style: TextStyle(
                color: selected ? Colors.white : Color(0xFF526678),
                fontSize: 13,
                fontWeight: FontWeight.w700)),
      ),
    );
  }

  Color _rgbColor(String hex) =>
      Color(0xFF000000 | int.parse(RgbCodec.normalizeColor(hex), radix: 16));

  Widget _rgbReplicaCard(int i) {
    final it = _items[i];
    return Container(
      margin: EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Color(0xFFDCE5EB)),
      ),
      child: Material(
        color: Colors.transparent,
        child: ExpansionTile(
          initiallyExpanded: i == 0,
          tilePadding: EdgeInsets.symmetric(horizontal: 12),
          childrenPadding: EdgeInsets.fromLTRB(12, 0, 12, 9),
          leading: Container(
            width: 23,
            height: 23,
            decoration: BoxDecoration(
              color: _rgbColor(it.color),
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: Color(0xFF9AAAB8)),
              boxShadow: [
                BoxShadow(
                    color: _rgbColor(it.color).withValues(alpha: .35),
                    blurRadius: 8)
              ],
            ),
          ),
          title: Text('场景 ${it.addr + 1}',
              style: TextStyle(
                  color: Color(0xFF1D3044),
                  fontSize: 15,
                  fontWeight: FontWeight.w700)),
          subtitle: Text(_cmdName(it.cmd),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Color(0xFF526678), fontSize: 10)),
          trailing: Text(it.run == 1 ? '启用' : '停用',
              style: TextStyle(
                  color: it.run == 1 ? Color(0xFF347D69) : Color(0xFF526678),
                  fontSize: 11)),
          children: [
            Container(
              height: 76,
              padding: EdgeInsets.all(11),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                    colors: [Color(0xFF364250), Color(0xFF111922)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Column(children: [
                Row(children: [
                  Text('灯效预览',
                      style: TextStyle(color: Color(0xFFF1F4F8), fontSize: 11)),
                  Spacer(),
                  Text('#${RgbCodec.normalizeColor(it.color)}',
                      style: TextStyle(
                          color: Color(0xFFC3CFDB),
                          fontSize: 11,
                          fontFamily: 'Roboto')),
                ]),
                Spacer(),
                Container(
                  height: 6,
                  decoration: BoxDecoration(
                      color: _rgbColor(it.color),
                      borderRadius: BorderRadius.circular(8),
                      boxShadow: [
                        BoxShadow(
                            color: _rgbColor(it.color),
                            blurRadius: 10,
                            spreadRadius: 2)
                      ]),
                ),
              ]),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text('触发场景'),
              subtitle: Text(_cmdName(it.cmd)),
              trailing: Icon(Icons.chevron_right),
              onTap: () => _editItem(i, cmd: true),
            ),
            Row(children: [
              Expanded(child: Text('启用此场景')),
              Switch(
                  value: it.run == 1,
                  activeTrackColor: Color(0xFF347D69),
                  onChanged: (v) => _editField(i, 'run', v ? 1 : 0)),
            ]),
            Text('颜色',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
            Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  for (final c in _quickColors)
                    GestureDetector(
                      onTap: () => _setColor(i, c),
                      child: Container(
                        width: 27,
                        height: 27,
                        decoration: BoxDecoration(
                          color: _rgbColor(c),
                          shape: BoxShape.circle,
                          border: Border.all(
                              color: it.color == c
                                  ? Color(0xFF1D3044)
                                  : Colors.white,
                              width: 2),
                          boxShadow: [
                            BoxShadow(color: Color(0xFFCBD5DF), spreadRadius: 1)
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Row(children: [
              SizedBox(width: 42, child: Text('亮度')),
              Expanded(
                  child: Slider(
                      value: it.bright.toDouble(),
                      max: 31,
                      divisions: 31,
                      onChanged: (v) => _editField(i, 'bright', v.round()))),
              Text('${it.bright}',
                  style: TextStyle(
                      color: Color(0xFF526678), fontFamily: 'Roboto')),
            ]),
            Wrap(spacing: 4, runSpacing: 3, children: [
              _miniStepper(
                  '呼吸', it.breathe, (v) => _editField(i, 'breathe', v)),
              _miniStepper('闪烁', it.blink, (v) => _editField(i, 'blink', v)),
              _miniStepper('特效', it.effect, (v) => _editField(i, 'effect', v)),
            ]),
            Row(children: [
              TextButton.icon(
                  onPressed: () => _test(i),
                  icon: Icon(Icons.play_arrow, color: Color(0xFF305F96)),
                  label: Text('测试已写入的灯效')),
              Spacer(),
              TextButton.icon(
                  onPressed: () => _remove(i),
                  icon: Icon(Icons.delete_outline, color: Color(0xFFA04444)),
                  label:
                      Text('删除', style: TextStyle(color: Color(0xFFA04444)))),
            ]),
          ],
        ),
      ),
    );
  }

  Widget _buildLegacy(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text('氛围灯',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            tooltip: '重新同步',
            onPressed: _loading ? null : _load,
            icon: Icon(Icons.refresh),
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
                padding: EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(_msg,
                          style: TextStyle(color: R1Theme.sub, fontSize: 12)),
                    ),
                  ],
                ),
              ),
            DefaultTabController(
              length: 2,
              child: Column(
                children: [
                  TabBar(
                    labelColor: Color(0xFF3CBE7E),
                    unselectedLabelColor: R1Theme.sub,
                    tabs: [Tab(text: '分区联动'), Tab(text: '整车效果')],
                    onTap: _switchTab,
                  ),
                ],
              ),
            ),
            Divider(height: 1),
            Expanded(
              child: _items.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.lightbulb_outline,
                              size: 48, color: R1Theme.sub),
                          SizedBox(height: 12),
                          Text(_loading ? '同步中…' : '暂无氛围灯指令',
                              style: TextStyle(color: R1Theme.sub)),
                          SizedBox(height: 6),
                          if (!_loading)
                            TextButton.icon(
                              onPressed: _load,
                              icon: Icon(Icons.refresh),
                              label: Text('重新同步'),
                            ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      padding: EdgeInsets.all(12),
                      itemCount: _items.length,
                      itemBuilder: (_, i) => _itemCard(i),
                    ),
            ),
            Divider(height: 1),
            Padding(
              padding: EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _add,
                      icon: Icon(Icons.add, size: 18),
                      label: Text('添加指令'),
                    ),
                  ),
                  SizedBox(width: 12),
                  OutlinedButton(
                    onPressed: _items.isEmpty ? null : _removeAll,
                    child: Text('删除全部'),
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
      margin: EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('第 ${i + 1} 条',
                    style: TextStyle(
                        color: Colors.blueGrey,
                        fontSize: 12,
                        fontFamily: 'Roboto')),
                Spacer(),
                IconButton(
                  tooltip: '删除',
                  iconSize: 18,
                  onPressed: () => _remove(i),
                  icon: Icon(Icons.close, color: R1Theme.sub),
                ),
              ],
            ),
            InkWell(
              onTap: () => _editItem(i, cmd: true),
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    SizedBox(width: 64, child: Text('触发按钮')),
                    Expanded(
                        child: Text(_cmdName(it.cmd),
                            style: TextStyle(fontWeight: FontWeight.w600))),
                    Icon(Icons.chevron_right, size: 18, color: R1Theme.sub),
                  ],
                ),
              ),
            ),
            Row(
              children: [
                SizedBox(width: 64, child: Text('运行')),
                Expanded(
                  child: Switch(
                    value: it.run == 1,
                    activeTrackColor: Color(0xFF3CBE7E),
                    onChanged: (v) => _editField(i, 'run', v ? 1 : 0),
                  ),
                ),
              ],
            ),
            Row(
              children: [
                SizedBox(width: 64, child: Text('颜色')),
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
                                      : R1Theme.sub,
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
                SizedBox(width: 64, child: Text('亮度')),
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
                Spacer(),
                TextButton.icon(
                  onPressed: () => _test(i),
                  icon: Icon(Icons.play_arrow,
                      size: 16, color: Color(0xFF3CBE7E)),
                  label: Text('测试'),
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
        Text(label, style: TextStyle(fontSize: 12, color: R1Theme.sub)),
        IconButton(
          iconSize: 16,
          visualDensity: VisualDensity.compact,
          onPressed: () => onChanged((v - 1).clamp(0, 31)),
          icon: Icon(Icons.remove_circle_outline),
        ),
        Text('$v', style: TextStyle(fontSize: 12, fontFamily: 'Roboto')),
        IconButton(
          iconSize: 16,
          visualDensity: VisualDensity.compact,
          onPressed: () => onChanged((v + 1).clamp(0, 31)),
          icon: Icon(Icons.add_circle_outline),
        ),
      ],
    );
  }
}
