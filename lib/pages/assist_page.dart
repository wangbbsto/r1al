import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/settings.dart';
import '../core/theme.dart';

/// 辅助驾驶全屏子页（首页「辅助驾驶」入口；官方 AP辅助参数设置组）：
/// 一键AP / AP恢复 / 滚轮策略 / 加减策略 / AP免打扰 等 14 项参数。
class AssistPage extends StatefulWidget {
  const AssistPage({super.key});

  @override
  State<AssistPage> createState() => _AssistPageState();
}

class _AssistPageState extends State<AssistPage> {
  Uint8List? _buf;
  Map<String, int> _values = {};
  bool _loaded = false;
  String _msg = '尚未读取参数';
  StreamSubscription? _rxSub;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _load();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    super.dispose();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length >= 60) {
      _apply(f.data);
    }
  }

  Future<void> _load() async {
    if (!ble.ble.isConnected) {
      final cached = ble.ble.configBytes;
      if (cached != null) {
        _apply(cached);
      }
      return;
    }
    try {
      await ble.ble.queryInfo();
    } catch (_) {}
  }

  void _apply(Uint8List buf) {
    final vals = <String, int>{};
    for (final f in A3Settings.fields) {
      vals[f.id] = A3Settings.decodeField(buf, f);
    }
    if (!mounted) return;
    setState(() {
      _buf = buf;
      _values = vals;
      _loaded = true;
      _msg = '参数已读取';
    });
  }

  Future<void> _writeField(SettingsField f, int value) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final out = A3Settings.merge(_buf ?? Uint8List(A3Settings.frameLen), {f.id: value});
    try {
      await ble.ble.writeParams(out);
      setState(() {
        _buf = out;
        _values[f.id] = value;
      });
      _toast('「${f.name}」已设置');
    } catch (e) {
      _toast('设置失败：$e');
    }
  }

  Future<void> _pick(SettingsField f) async {
    final idx = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
              child: Text(f.name,
                  style:  TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: R1Theme.main)),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final (val, name) in f.options)
                    ListTile(
                      title: Text(name,
                          style: TextStyle(
                              fontSize: 14,
                              color: (_values[f.id] ?? f.defaultValue) == val
                                  ? R1Theme.pri
                                  : R1Theme.main,
                              fontWeight:
                                  (_values[f.id] ?? f.defaultValue) == val
                                      ? FontWeight.w700
                                      : FontWeight.w400)),
                      trailing: (_values[f.id] ?? f.defaultValue) == val
                          ?  Icon(Icons.check,
                              color: R1Theme.pri, size: 20)
                          : null,
                      onTap: () => Navigator.pop(ctx, val),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    if (idx == null) return;
    await _writeField(f, idx);
  }

  void _toast(String msg) {
    if (!mounted) return;
    R1Toast.show(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    final fields =
        A3Settings.fields.where((f) => f.group == 'AP辅助参数设置').toList();
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(title: const Text('辅助驾驶')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
          children: [
            if (!_loaded)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_msg,
                    style:  TextStyle(fontSize: 12, color: R1Theme.sub)),
              ),
            Card(
              child: Column(
                children: [
                  for (var i = 0; i < fields.length; i++) ...[
                    if (i > 0)
                      const Divider(height: 1, indent: 16, endIndent: 16),
                    _fieldRow(fields[i]),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _fieldRow(SettingsField f) {
    final cur = _values[f.id] ?? f.defaultValue;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(f.name,
                    style:  TextStyle(
                        fontSize: 14,
                        color: R1Theme.main,
                        fontWeight: FontWeight.w600)),
                if (f.desc.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(f.desc,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:  TextStyle(
                            fontSize: 11, color: R1Theme.sub)),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          if (f.isSwitch)
            Switch(
              value: cur == f.swOn,
              onChanged: (v) => _writeField(f, v ? f.swOn : f.swOff),
            )
          else
            R1Pressable(
              onTap: () => _pick(f),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: R1Theme.cardSoft,
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: R1Theme.line),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      f.options.any((o) => o.$1 == cur)
                          ? f.options.firstWhere((o) => o.$1 == cur).$2
                          : (f.options.isEmpty ? '' : f.options.first.$2),
                      style:  TextStyle(
                          fontSize: 12,
                          color: R1Theme.pri,
                          fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(width: 4),
                     Icon(Icons.arrow_drop_down,
                        size: 16, color: R1Theme.pri),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
