import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../app.dart';
import '../core/diag_log.dart';

/// 遥测诊断页（3.0.2 诊断版）。
///
/// 数据来源：
/// - BleService 状态头 + 帧计数；
/// - [DiagLog] 全局时间线（App 启动/前后台、连接阶段、认证、arm、
///   页面独占、CAN 原始字节、5s 心跳、重建、写失败、用户关键操作）。
/// 日志实时落盘，杀进程后仍可在本页「分享上次启动日志」。
class TelemetryDiagPage extends StatefulWidget {
  const TelemetryDiagPage({super.key});

  @override
  State<TelemetryDiagPage> createState() => _TelemetryDiagPageState();
}

class _TelemetryDiagPageState extends State<TelemetryDiagPage> {
  Timer? _timer;
  String _version = '';
  String _build = '';
  final ScrollController _scroll = ScrollController();
  bool _followBottom = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    PackageInfo.fromPlatform().then((p) {
      if (mounted) {
        setState(() {
          _version = p.version;
          _build = p.buildNumber;
        });
      }
    });
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted) return;
      setState(() {});
      if (_followBottom && _scroll.hasClients) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) {
            _scroll.jumpTo(_scroll.position.maxScrollExtent);
          }
        });
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  String get _report =>
      ble.ble.diagReport(appVersion: _version, buildNumber: _build);

  Future<File> _writeExportFile(String content, String tag) async {
    final dir = await getTemporaryDirectory();
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp =
        '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
    final f = File('${dir.path}/R1al_diag_${tag}_$stamp.txt');
    await f.writeAsString(content);
    return f;
  }

  Future<void> _shareCurrent() async {
    setState(() => _busy = true);
    try {
      await DiagLog.instance.flush();
      final f = await _writeExportFile(_report, 'current');
      await Share.shareXFiles(
        [XFile(f.path, mimeType: 'text/plain')],
        subject: 'R1al 诊断日志（本次）',
        text: 'R1al 遥测诊断日志',
      );
    } catch (e) {
      if (mounted) _toast('导出失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copyCurrent() async {
    await Clipboard.setData(ClipboardData(text: _report));
    if (!mounted) return;
    _toast('本次日志已复制');
  }

  Future<void> _sharePrevious() async {
    setState(() => _busy = true);
    try {
      final prev = await DiagLog.instance.readPrevious();
      if (prev.trim().isEmpty) {
        _toast('没有找到上次启动的日志文件');
        return;
      }
      final f = await _writeExportFile(
          '==== R1al 上次启动日志 ====\n$prev', 'previous');
      await Share.shareXFiles(
        [XFile(f.path, mimeType: 'text/plain')],
        subject: 'R1al 诊断日志（上次启动）',
      );
    } catch (e) {
      if (mounted) _toast('导出失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copyPrevious() async {
    final prev = await DiagLog.instance.readPrevious();
    if (prev.trim().isEmpty) {
      _toast('没有上次日志');
      return;
    }
    await Clipboard.setData(ClipboardData(text: prev));
    if (!mounted) return;
    _toast('上次日志已复制');
  }

  Future<void> _manualRebuild() async {
    await ble.ble
        .rebuildGaugeSession('diag-manual', forceCloseC0: true);
    if (mounted) setState(() {});
  }

  void _toast(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasPrev = DiagLog.instance.previousFile != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('遥测诊断'),
        actions: [
          IconButton(
            tooltip: '复制本次',
            icon: const Icon(Icons.copy),
            onPressed: _copyCurrent,
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: _busy ? null : _shareCurrent,
                  icon: const Icon(Icons.ios_share, size: 18),
                  label: const Text('导出/分享本次'),
                ),
                OutlinedButton.icon(
                  onPressed: _manualRebuild,
                  icon: const Icon(Icons.autorenew, size: 18),
                  label: const Text('重建订阅'),
                ),
                if (hasPrev)
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _sharePrevious,
                    icon: const Icon(Icons.history, size: 18),
                    label: const Text('分享上次启动'),
                  ),
                if (hasPrev)
                  TextButton(
                    onPressed: _copyPrevious,
                    child: const Text('复制上次'),
                  ),
                FilterChip(
                  label: const Text('跟随底部'),
                  selected: _followBottom,
                  onSelected: (v) => setState(() => _followBottom = v),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '复现后请勿杀进程，直接导出；若已重启，用「分享上次启动」。',
                style: TextStyle(fontSize: 11, color: Colors.orange.shade800),
              ),
            ),
          ),
          Expanded(
            child: Container(
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 12),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF0F1420),
                borderRadius: BorderRadius.circular(10),
              ),
              child: SingleChildScrollView(
                controller: _scroll,
                child: SelectableText(
                  _report,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 10.5,
                    height: 1.35,
                    color: Color(0xFFB8C4D6),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
