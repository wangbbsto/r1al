import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app.dart';
import '../core/proto/ota.dart';

/// 更多页：本地 OTA 刷写 / 离线帮助 / 关于
class MorePage extends StatelessWidget {
  const MorePage({super.key});

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('更多',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: const Icon(Icons.system_update_alt, color: Colors.cyan),
              title: const Text('固件刷写（本地 OTA）'),
              subtitle: const Text('选择设备里的 .bin 文件刷入模块'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const OtaPage()),
              ),
            ),
          ),
          Card(
            child: ListTile(
              leading: const Icon(Icons.help_outline, color: Colors.orange),
              title: const Text('离线帮助'),
              subtitle: const Text('已收录的帮助内容（不联网）'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const HelpPage()),
              ),
            ),
          ),
          Card(
            child: ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('关于'),
              subtitle: const Text('R1al v1.0.0 · 纯离线 · 无网络权限'),
            ),
          ),
          const SizedBox(height: 24),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              '本应用完全离线运行：无 INTERNET 权限，不包含任何服务器信息。\n'
              '协议基于 TSL9 模块（CH32V208）官方小程序逆向。',
              style: TextStyle(color: Colors.grey, fontSize: 12, height: 1.6),
            ),
          ),
        ],
      ),
    );
  }
}

/// 本地 OTA 刷写页
class OtaPage extends StatefulWidget {
  const OtaPage({super.key});

  @override
  State<OtaPage> createState() => _OtaPageState();
}

class _OtaPageState extends State<OtaPage> {
  int _pageSize = 256;
  String? _filePath;
  int _fileSize = 0;
  bool _running = false;
  double _progress = 0;
  String _status = '';

  OtaController? _ctrl;

  Future<void> _pick() async {
    final res = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['bin'],
    );
    if (res == null || res.files.isEmpty) return;
    final f = res.files.first;
    setState(() {
      _filePath = f.path;
      _fileSize = f.size;
      _status = '';
      _progress = 0;
    });
  }

  Future<void> _flash() async {
    if (_filePath == null) {
      _toast('先选择固件 .bin');
      return;
    }
    if (!ble.ble.isConnected) {
      _toast('未连接模块');
      return;
    }
    final bin = await _readBin(_filePath!);
    if (bin == null) {
      _toast('读取固件失败');
      return;
    }
    final uid = ble.uid;
    if (uid == null) {
      _toast('未取得模块 UID，先连接并查询');
      return;
    }
    if (bin.length < 1024) {
      _toast('固件太小，拒绝刷写');
      return;
    }
    final builder = OtaBuilder(pageSize: _pageSize, uid: uid, isApp: 1);
    setState(() {
      _running = true;
      _progress = 0;
      _status = '开始刷写…';
    });
    _ctrl = OtaController(
      builder: builder,
      onSend: (type, data) {
        // 通过 0x55 0x7F 业务帧通道发送 OTA 帧
        ble.ble.send(type, data);
      },
      onLog: (m) => _log(m),
      onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      },
      onFinished: (ok, msg) {
        if (!mounted) return;
        setState(() {
          _running = false;
          _status = ok ? '刷写成功' : '刷写失败';
        });
        showDialog(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(ok ? '成功' : '失败'),
            content: Text(msg),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('好')),
            ],
          ),
        );
      },
    );
    _ctrl!.start(bin);
  }

  Future<Uint8List?> _readBin(String path) async {
    try {
      final f = await File(path).readAsBytes();
      return f;
    } catch (_) {
      return null;
    }
  }

  void _log(String m) {
    if (!mounted) return;
    setState(() => _status = m);
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content: Text(msg),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(milliseconds: 1500)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('固件刷写')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: ListTile(
              leading: const Icon(Icons.description),
              title: Text(_filePath == null
                  ? '未选择固件'
                  : _filePath!.split('/').last),
              subtitle: Text(_fileSize > 0 ? '${_fileSize} 字节' : '选择设备内 .bin'),
              trailing: OutlinedButton(
                onPressed: _running ? null : _pick,
                child: const Text('选择'),
              ),
            ),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<int>(
            initialValue: _pageSize,
            decoration: const InputDecoration(
                labelText: 'OTA 页大小（含2B序号）', border: OutlineInputBorder()),
            items: const [
              DropdownMenuItem(value: 128, child: Text('128 字节')),
              DropdownMenuItem(value: 256, child: Text('256 字节')),
              DropdownMenuItem(value: 512, child: Text('512 字节')),
            ],
            onChanged: _running ? null : (v) => setState(() => _pageSize = v ?? 256),
          ),
          const SizedBox(height: 8),
          const Text(
            '提示：页大小必须与模块固件端一致。默认 256；'
            '若刷写失败且报页校验错误，换 128/512 重试。',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: _running ? null : _flash,
            icon: const Icon(Icons.flash_on),
            label: Text(_running ? '刷写中…' : '开始刷写'),
          ),
          if (_running || _status.isNotEmpty) ...[
            const SizedBox(height: 20),
            LinearProgressIndicator(value: _progress),
            const SizedBox(height: 8),
            Text(
              '进度 ${(_progress * 100).toStringAsFixed(0)}%\n$_status',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.grey, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}

/// 离线帮助页（assets/help 静态化）
class HelpPage extends StatelessWidget {
  const HelpPage({super.key});

  static const _items = [
    ('连接模块', '打开首页点击「扫描设备」，选择 TSL 模块连接。连接后若模块要求密码，输入蓝牙密码（默认 1234）。'),
    ('模拟滚轮', '首页按住方向键 = 按下滚轮，松开 = 停止。对应按键事件 0xA2（1-5 按下 / 6 释放）。'),
    ('D933 命令', 'D933 面板可开关大哥固件的扩展功能（tlssc/绿灯起步/屏蔽摄像头/eap），「全部关闭」一次发送关闭所有。'),
    ('参数设置', '设置页读取/写入 178B 参数表（0xA0/0xA3）：蓝牙密码、名称、VIN、亮度、方向、电压电流上下限等。'),
    ('固件刷写', '更多 → 固件刷写：选择设备内 .bin 文件，按 OTA 协议分包刷入模块。刷写过程中勿断开蓝牙、勿退出。'),
    ('调试工具', '调试页提供帧构造器、hex 直发、日志流与参数实时表，适合协议研究与故障排查。'),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('离线帮助')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          for (final (t, d) in _items)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(t,
                        style: const TextStyle(
                            fontWeight: FontWeight.w600, fontSize: 15)),
                    const SizedBox(height: 4),
                    Text(d,
                        style: const TextStyle(
                            color: Colors.grey, fontSize: 13, height: 1.5)),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
