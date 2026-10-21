import 'dart:typed_data';
import 'package:flutter/material.dart';

import '../app.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/param_table.dart';

/// 设置页：qdq 178B 参数表读写（纯离线）
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  List<int> _table = ParamTable.fresh();
  final Map<String, TextEditingController> _textCtrl = {};
  final Map<String, int> _choiceVal = {};
  bool _loaded = false;

  // 枚举字段选项
  static const _choices = <String, List<(String, int)>>{
    'lcdDir': [('旋转0度', 0), ('旋转90度(默认)', 1), ('旋转180度', 2), ('旋转270度', 3)],
    'chargingMode': [('关闭', 0), ('开启', 1)],
    'relayEnable': [('关闭', 0), ('开启(默认)', 1)],
    'tempProtection': [
      ('关闭(默认)', 0), ('45°C', 45), ('50°C', 50), ('55°C', 55), ('60°C', 60),
      ('65°C', 65), ('70°C', 70), ('75°C', 75), ('80°C', 80), ('85°C', 85),
      ('90°C', 90), ('95°C', 95), ('100°C', 100),
    ],
    'autoLock': [
      ('关闭', 0), ('15秒(默认)', 15), ('30秒', 30), ('1分钟', 60),
      ('2分钟', 120), ('3分钟', 180), ('4分钟', 240),
    ],
    'disTempIndex': [('项0', 0), ('项1', 1), ('项2', 2), ('项3', 3)],
    'disWhIndex': [('已充电量(默认)', 0), ('继电器状态', 1), ('DC电压测量', 2)],
    'startPageTime': [
      ('默认', 0), ('1', 1), ('2', 2), ('3', 3), ('4', 4), ('5', 5), ('6', 6), ('7', 7),
    ],
  };

  static const _volCur = {
    'maxVol': '最高电压(V) 100-700',
    'maxCur': '最大电流(A) 1-400',
    'minVol': '最低电压(V) 30-400',
    'minCur': '最小电流(A) 0-200',
  };

  @override
  void initState() {
    super.initState();
    // 文本字段控制器
    for (final f in ParamTable.qdqFields) {
      if (_isText(f)) {
        _textCtrl[f.id] = TextEditingController();
      }
    }
    // 监听固件 0xA0 响应（参数表）
    ble.ble.rxFrames.listen(_onFrame);
    Future.delayed(const Duration(milliseconds: 300), _load);
  }

  bool _isText(ParamField f) =>
      f.id == 'bleKey' ||
      f.id == 'lcdKey' ||
      f.id == 'bleName' ||
      f.id == 'vin';

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length >= 178) {
      _applyTable(ParamTable.parse(f.data));
    }
  }

  Future<void> _load() async {
    if (ble.ble.isConnected) {
      await ble.ble.queryInfo();
    }
  }

  void _applyTable(List<int> table) {
    setState(() {
      _table = table;
      _loaded = true;
      for (final f in ParamTable.qdqFields) {
        final v = f.read(table);
        if (_isText(f)) {
          _textCtrl[f.id]!.text =
              ParamTable.readString(table, f.offset, f.length);
        } else if (_choices.containsKey(f.id)) {
          _choiceVal[f.id] = v;
        }
      }
    });
  }

  /// 打包所有字段回 178B 表并发送 0xA3
  Future<void> _save() async {
    if (!ble.ble.isConnected) {
      _toast('未连接');
      return;
    }
    final t = List.of(_table);
    for (final f in ParamTable.qdqFields) {
      if (_isText(f)) {
        ParamTable.writeString(t, f.offset, f.length, _textCtrl[f.id]!.text);
      } else if (_choices.containsKey(f.id)) {
        f.write(t, _choiceVal[f.id] ?? 0);
      }
    }
    try {
      await ble.ble.writeParams(t);
      _toast('参数已写入');
    } catch (e) {
      _toast('写入失败: $e');
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(milliseconds: 1200),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Row(
              children: [
                const Text('参数设置',
                    style:
                        TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
                const Spacer(),
                OutlinedButton.icon(
                  onPressed: _load,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('读取'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _save,
                  icon: const Icon(Icons.save, size: 16),
                  label: const Text('写入'),
                ),
              ],
            ),
          ),
          Expanded(
            child: !_loaded
                ? const Center(
                    child: Text('尚未读取参数\n请连接模块后点「读取」',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.grey)),
                  )
                : ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      _group('蓝牙 / 身份'),
                      for (final id in ['bleKey', 'lcdKey', 'bleName', 'vin'])
                        _textField(id),
                      _group('显示'),
                      for (final id in [
                        'lcdBrightness', 'lockBrightness', 'autoLock', 'lcdDir',
                      ])
                        if (_choices.containsKey(id)) _choiceField(id),
                      _group('功能'),
                      for (final id in [
                        'chargingMode', 'relayEnable', 'tempProtection',
                        'disTempIndex', 'disWhIndex', 'startPageTime',
                      ])
                        if (_choices.containsKey(id)) _choiceField(id),
                      _group('电压 / 电流（×10 存储）'),
                      for (final id in ['maxVol', 'maxCur', 'minVol', 'minCur'])
                        _textField(id),
                      const SizedBox(height: 16),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _group(String title) => Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 6),
        child: Text(title,
            style: const TextStyle(
                color: Colors.blueGrey,
                fontSize: 13,
                fontWeight: FontWeight.w700)),
      );

  Widget _textField(String id) {
    final f = ParamTable.qdqFields.firstWhere((x) => x.id == id);
    final hint = _volCur[id];
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: TextField(
        controller: _textCtrl[id],
        maxLength: id == 'bleKey'
            ? 4
            : id == 'lcdKey'
                ? 6
                : id == 'bleName'
                    ? 18
                    : 17,
        decoration: InputDecoration(
          labelText: f.name,
          hintText: hint,
          counterText: '',
          border: const OutlineInputBorder(),
        ),
      ),
    );
  }

  Widget _choiceField(String id) {
    final f = ParamTable.qdqFields.firstWhere((x) => x.id == id);
    final options = _choices[id]!;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DropdownButtonFormField<int>(
        initialValue: _choiceVal[id] ?? options.first.$2,
        decoration: InputDecoration(
          labelText: f.name,
          border: const OutlineInputBorder(),
        ),
        items: [
          for (final (label, v) in options)
            DropdownMenuItem(value: v, child: Text(label)),
        ],
        onChanged: (v) => setState(() => _choiceVal[id] = v ?? 0),
      ),
    );
  }
}
