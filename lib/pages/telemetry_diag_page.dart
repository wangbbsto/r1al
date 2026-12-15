import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../app.dart';

/// 遥测诊断页（3.0.1）。
///
/// 冷启电池/CAN 不刷新时，进「我的 → 关于 → 遥测诊断」，
/// 停留 10 秒后点右上角「复制」，把文本发给开发者即可定位：
/// 帧计数能区分「没发 / 发了没回 / 回了解析失败」，事件日志记录
/// arm 让路、闸门阻塞、重建、写失败与 GATT 重连的时间线。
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

  Future<void> _copy() async {
    final info = await PackageInfo.fromPlatform();
    final text = ble.ble.diagReport(
      appVersion: info.version,
      buildNumber: info.buildNumber,
    );
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('诊断日志已复制，可直接粘贴发送'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _manualRebuild() async {
    await ble.ble.rebuildGaugeSession('diag-manual');
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final report =
        ble.ble.diagReport(appVersion: _version, buildNumber: _build);
    return Scaffold(
      appBar: AppBar(
        title: const Text('遥测诊断'),
        actions: [
          IconButton(
            tooltip: '复制全部',
            icon: const Icon(Icons.copy),
            onPressed: _copy,
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _manualRebuild,
                    icon: const Icon(Icons.autorenew, size: 18),
                    label: const Text('手动重建电池订阅'),
                  ),
                ),
                const SizedBox(width: 8),
                FilterChip(
                  label: const Text('跟随底部'),
                  selected: _followBottom,
                  onSelected: (v) => setState(() => _followBottom = v),
                ),
              ],
            ),
          ),
          Expanded(
            child: Container(
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF0F1420),
                borderRadius: BorderRadius.circular(10),
              ),
              child: SingleChildScrollView(
                controller: _scroll,
                child: SelectableText(
                  report,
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
