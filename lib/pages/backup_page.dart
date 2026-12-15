import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/flavor.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/proto/backup.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// 配置备份与恢复（按用户图：说明 + 创建备份（备注选填 200 字）+ 历史备份列表）
/// 备份内容：设置参数(0xA0[0]/0xA3)、快捷指令(0xAB[2]/0xAB)、蓝牙按钮(0xBA[2]/0xBA)
/// 本地存储为 SharedPreferences（key backup_v3），历史多条可恢复/删除。
class BackupPage extends StatefulWidget {
  const BackupPage({super.key});

  @override
  State<BackupPage> createState() => _BackupPageState();
}

/// 一条历史备份记录
class _BackupRec {
  String name; // 备注（空 → R1al）
  String version; // V1
  String time;
  final Map<int, String> blocks = {}; // dataId → hex

  _BackupRec({required this.name, required this.version, required this.time});
}

class _BackupPageState extends State<BackupPage> {
  final List<_BackupRec> _records = [];
  bool _loading = false;
  bool _backingUp = false; // 正在创建新备份
  _BackupRec? _draft; // 正在读取的备份缓冲
  String _msg = '';
  StreamSubscription? _rxSub;
  Timer? _timer;
  int _readingId = -1;
  final _noteCtrl = TextEditingController();

  static const _prefKey = 'backup_v3';

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    // 备份要连读三块 256B 大帧，关闸门让调度器静默（等写链排空 + 静默）
    unawaited(ble.ble.beginExclusive('backup'));
    _loadLocal();
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _timer?.cancel();
    _noteCtrl.dispose();
    ble.ble.endExclusive();
    super.dispose();
  }

  Future<void> _loadLocal() async {
    final p = await SharedPreferences.getInstance();
    final s = p.getString(_prefKey);
    if (s == null || s.isEmpty) return;
    try {
      final list = (jsonDecode(s) as List).cast<Map<String, dynamic>>();
      if (!mounted) return;
      setState(() {
        // 旧格式（数组元素=单块，含 id/backupData）→ 合成一条 R1al 记录
        if (list.isNotEmpty && list.first.containsKey('backupData')) {
          final rec = _BackupRec(
            name: kAppName,
            version: 'V1',
            time: (list.first['create_time'] as String?) ?? '',
          );
          for (final e in list) {
            final id = e['id'];
            final d = e['backupData'];
            if (id is int && d is String && d.isNotEmpty) {
              rec.blocks[id] = d;
            }
          }
          if (rec.blocks.isNotEmpty) _records.add(rec);
          return;
        }
        // 新格式：数组元素=记录（name/version/time/blocks）
        for (final e in list) {
          final rec = _BackupRec(
            name: ((e['name'] as String?) ?? '').trim().isEmpty
                ? kAppName
                : (e['name'] as String).trim(),
            version: (e['version'] as String?) ?? 'V1',
            time: (e['time'] as String?) ?? '',
          );
          final blk = (e['blocks'] as Map<String, dynamic>?) ?? {};
          for (final k in blk.keys) {
            final id = int.tryParse(k);
            final d = blk[k];
            if (id != null && d is String && d.isNotEmpty) {
              rec.blocks[id] = d;
            }
          }
          if (rec.blocks.isNotEmpty) _records.add(rec);
        }
      });
    } catch (_) {}
  }

  Future<void> _saveLocal() async {
    final p = await SharedPreferences.getInstance();
    final list = [
      for (final r in _records)
        {
          'name': r.name,
          'version': r.version,
          'time': r.time,
          'blocks': r.blocks.map((k, v) => MapEntry(k.toString(), v)),
        }
    ];
    await p.setString(_prefKey, jsonEncode(list));
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (_readingId < 0 || _draft == null) return;
    for (final t in BackupModel.types) {
      if (f.type != t.readType || t.dataId != _readingId) continue;
      // dataId 0：35..256 字节；1/2：256 字节
      final ok = t.dataId == 0
          ? (f.data.length >= 35 && f.data.length <= 256)
          : f.data.length == 256;
      if (!ok) continue;
      _timer?.cancel();
      if (!mounted) return;
      setState(() {
        _draft!.blocks[t.dataId] = BackupModel.hex(f.data);
        _readingId = -1;
        _loading = false;
        _msg = '已读取 ${t.name}';
      });
      _nextBackup();
    }
  }

  void _nextBackup() {
    if (!_backingUp || _draft == null) return;
    final missing = BackupModel.types
        .where((t) => !_draft!.blocks.containsKey(t.dataId))
        .toList();
    if (missing.isEmpty) {
      // 三块齐：生成历史记录
      final note = _noteCtrl.text.trim();
      final rec = _BackupRec(
        name: note.isEmpty ? kAppName : note,
        version: 'V1',
        time: _now(),
      );
      rec.blocks.addAll(_draft!.blocks);
      if (!mounted) return;
      setState(() {
        _records.insert(0, rec);
        _draft = null;
        _backingUp = false;
        _msg = '';
        _noteCtrl.clear();
      });
      _saveLocal();
      _toast('备份完成');
      return;
    }
    _startRead(missing.first);
  }

  Future<void> _startRead(BackupType t) async {
    if (!ble.ble.isConnected) {
      _toast('请先连接蓝牙');
      return;
    }
    setState(() {
      _readingId = t.dataId;
      _loading = true;
      _msg = '正在同步模块${t.name}…';
    });
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 6), () {
      if (!mounted) return;
      setState(() {
        _readingId = -1;
        _loading = false;
        _backingUp = false;
        _draft = null;
        _msg = '同步${t.name}超时，请重试';
      });
    });
    try {
      await ble.ble.send(t.readType, t.readPayload);
    } catch (e) {
      _timer?.cancel();
      if (!mounted) return;
      setState(() {
        _readingId = -1;
        _loading = false;
        _backingUp = false;
        _draft = null;
        _msg = '同步失败：$e';
      });
    }
  }

  Future<void> _doBackup() async {
    if (!ble.ble.isConnected) {
      _toast('请先连接蓝牙');
      return;
    }
    if (_loading) return;
    setState(() {
      _backingUp = true;
      _draft = _BackupRec(name: '', version: 'V1', time: _now());
      _msg = '';
    });
    _startRead(BackupModel.types[0]);
  }

  Future<void> _doRestore(_BackupRec rec) async {
    if (!ble.ble.isConnected) {
      _toast('请先连接蓝牙');
      return;
    }
    final blocks = rec.blocks.entries.where((e) => e.value.isNotEmpty).toList();
    if (blocks.isEmpty) {
      _toast('该备份无数据');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复备份'),
        content: Text('将把「${rec.name}」的 ${blocks.length} 块备份'
            '（设置参数/快捷指令/蓝牙按钮）写入模块，继续？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('恢复')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _loading = true);
    for (final t in BackupModel.types) {
      final data = rec.blocks[t.dataId];
      if (data == null || data.isEmpty) continue;
      final bytes = BackupModel.unhex(data);
      if (bytes == null) continue;
      try {
        await ble.ble.send(t.writeType, bytes);
        await Future.delayed(const Duration(milliseconds: 120));
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() => _loading = false);
    _toast('恢复完成');
  }

  Future<void> _deleteRec(_BackupRec rec) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除备份'),
        content: Text('确定删除「${rec.name}」这份备份吗？删除后不可恢复。'),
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
    setState(() => _records.remove(rec));
    _saveLocal();
    _toast('已删除');
  }

  String _now() {
    final t = DateTime.now();
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} '
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  void _toast(String m) {
    R1Toast.show(context, m);
  }

  @override
  Widget build(BuildContext context) {
    final canBackup = ble.ble.isConnected && !_loading;
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('配置备份与恢复',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // ---- 配置说明 ----
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '手动保存模块配置和仪表盘等小程序偏好，换设备后可一并恢复',
                      style: TextStyle(
                          color: R1Theme.sub, fontSize: 13, height: 1.6),
                    ),
                    SizedBox(height: 6),
                    Text(
                      '支持读取的模块会额外保存座椅位置；当前固件尚不支持位置导入，恢复座椅名称不会恢复位置。',
                      style: TextStyle(
                          color: R1Theme.sub, fontSize: 13, height: 1.6),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 18),
            // ---- 创建备份 ----
            const Text('创建备份',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            TextField(
              controller: _noteCtrl,
              maxLength: 200,
              decoration: const InputDecoration(
                isDense: true,
                hintText: '填写备注，例如：换机前备份（选填）',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 4),
            if (_msg.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(_msg,
                    style: TextStyle(color: R1Theme.sub, fontSize: 12)),
              ),
            FilledButton.icon(
              onPressed: canBackup ? _doBackup : null,
              icon: const Icon(Icons.save_alt, size: 18),
              label: const Text('立即备份'),
            ),
            const SizedBox(height: 18),
            // ---- 历史备份 ----
            const Text('历史备份',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            if (_records.isEmpty)
              Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Center(
                  child: Text('暂无备份',
                      style: TextStyle(color: R1Theme.sub, fontSize: 13)),
                ),
              ),
            for (final rec in _records) _recCard(rec, _loading),
          ],
        ),
      ),
    );
  }

  Widget _recCard(_BackupRec rec, bool loading) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(rec.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w700)),
                ),
                Text(rec.version,
                    style: TextStyle(color: R1Theme.sub, fontSize: 12)),
              ],
            ),
            const SizedBox(height: 4),
            Text(rec.time,
                style: TextStyle(color: R1Theme.sub, fontSize: 12)),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF22C55E)),
                    onPressed: loading ? null : () => _doRestore(rec),
                    child: const Text('恢复'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                        backgroundColor: Colors.redAccent),
                    onPressed: loading ? null : () => _deleteRec(rec),
                    child: const Text('删除'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
