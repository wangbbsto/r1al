import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

import '../app.dart' show ble;
import '../core/ble/ble_service.dart';
import '../core/license.dart';

/// Lite 版启动验证页：未验证前只能在这里选蓝牙、连设备、取识别码、输密码。
class LockPage extends StatefulWidget {
  final VoidCallback onUnlocked;
  const LockPage({super.key, required this.onUnlocked});

  @override
  State<LockPage> createState() => _LockPageState();
}

class _LockPageState extends State<LockPage> {
  bool _scanning = false;
  String _connecting = '';
  String _idCode = '';
  String _err = '';
  String _diag = '';
  final _pwd = TextEditingController();
  Timer? _vinTimer;
  Timer? _tick;
  int _cooldown = 0;

  @override
  void initState() {
    super.initState();
    ble.ble.scanResults.addListener(_onScan);
    ble.ble.connected.addListener(_onConn);
  }

  @override
  void dispose() {
    _vinTimer?.cancel();
    _tick?.cancel();
    ble.ble.scanResults.removeListener(_onScan);
    ble.ble.connected.removeListener(_onConn);
    _pwd.dispose();
    super.dispose();
  }

  void _onScan() {
    if (mounted) setState(() {});
  }

  void _onConn() {
    if (!mounted) return;
    setState(() => _connecting = '');
    if (ble.ble.connected.value) {
      _scanning = false;
      _pollIdentity();
    }
  }

  /// 连接后等设备信息帧（最多 8 秒），车架号与 UID 都到齐后再算识别码
  void _pollIdentity() {
    _vinTimer?.cancel();
    var tries = 0;
    _vinTimer = Timer.periodic(const Duration(milliseconds: 400), (t) {
      final code = License.idCode(
          License.vinFromConfig(ble.ble.configBytes), ble.ble.uid);
      if (code.isNotEmpty) {
        t.cancel();
        if (mounted) setState(() => _idCode = code);
        return;
      }
      if (++tries > 20) {
        t.cancel();
        if (mounted) setState(() => _err = '没读取到设备信息，请断开后重连一次');
      }
    });
  }

  static String _mmss(int s) =>
      s >= 60 ? '${s ~/ 60} 分 ${s % 60} 秒' : '$s 秒';

  /// 冷却 / 锁定期间每秒刷新一次
  void _startTick() {
    _tick?.cancel();
    _tick = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      setState(() {
        if (_cooldown > 0) _cooldown--;
      });
      if (_cooldown <= 0 && License.lockRemainSeconds() <= 0) t.cancel();
    });
  }

  Future<void> _ensurePermission() => ble.ble.ensureReady();

  Future<void> _scan() async {
    setState(() {
      _err = '';
      _diag = '';
      _scanning = true;
    });
    try {
      await _ensurePermission();
      final supported = await FlutterBluePlus.isSupported;
      if (!supported) throw '这台设备不支持低功耗蓝牙（BLE）';
      final st = await FlutterBluePlus.adapterState
          .where((s) => s != BluetoothAdapterState.unknown)
          .first
          .timeout(const Duration(seconds: 3),
              onTimeout: () => BluetoothAdapterState.unknown);
      if (st == BluetoothAdapterState.off) throw '手机蓝牙没打开，请先在系统里打开蓝牙';
      if (st == BluetoothAdapterState.unauthorized) throw '系统未授权蓝牙，请到设置里允许';
      await ble.ble.startScan();
    } catch (e) {
      if (mounted) {
        setState(() {
          _scanning = false;
          _err = '$e';
        });
      }
      return;
    }
    // 扫描 12 秒后停止，期间结果实时刷新
    await Future<void>.delayed(const Duration(seconds: 12));
    await ble.ble.stopScan();
    if (!mounted) return;
    setState(() {
      _scanning = false;
      _diag = '本轮收到 ${ble.ble.scanResults.value.length} 个设备广播';
    });
  }

  Future<void> _connect(BleDeviceInfo d) async {
    setState(() {
      _connecting = d.name;
      _err = '';
    });
    await ble.ble.connect(d);
  }

  Future<void> _submit() async {
    final lock = License.lockRemainSeconds();
    if (lock > 0) {
      _startTick();
      setState(() => _err = '尝试次数过多，请 ${_mmss(lock)} 后再试');
      return;
    }
    if (_cooldown > 0) return;
    if (_idCode.isEmpty) {
      setState(() => _err = '请先连接设备');
      return;
    }
    if (License.verify(_idCode, _pwd.text)) {
      // 写本地，下次启动直接进入，不再要求输入
      await License.unlock(_idCode);
      License.unlocked = true;
      widget.onUnlocked();
    } else {
      await License.recordFail();
      final lockNow = License.lockRemainSeconds();
      final wait = License.retryDelaySeconds();
      setState(() {
        _cooldown = wait;
        if (lockNow > 0) {
          _err = '尝试次数过多，请 ${_mmss(lockNow)} 后再试';
        } else {
          _err = wait > 0 ? '密码不正确，请 $wait 秒后再试' : '密码不正确';
        }
      });
      _startTick();
    }
  }

  @override
  Widget build(BuildContext context) {
    final results = ble.ble.scanResults.value;
    final connected = ble.ble.connected.value;
    final cs = Theme.of(context).colorScheme;
    final lockLeft = License.lockRemainSeconds();
    final busy = lockLeft > 0 || _cooldown > 0;
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 32, 20, 24),
          children: [
            Icon(Icons.lock_outline, size: 56, color: cs.primary),
            const SizedBox(height: 12),
            const Center(
              child: Text('启动验证',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
            ),
            const SizedBox(height: 6),
            const Center(
              child: Text('连接设备获取设备识别码，输入启动密码后解锁全部功能',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: Colors.grey)),
            ),
            const SizedBox(height: 24),

            // 设备区
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text('选择设备',
                            style: TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w600)),
                        const Spacer(),
                        if (connected)
                          const Text('已连接',
                              style: TextStyle(
                                  fontSize: 12, color: Colors.green,
                                  fontWeight: FontWeight.w600)),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (!connected)
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: _scanning ? null : _scan,
                          icon: Icon(_scanning
                              ? Icons.bluetooth_searching
                              : Icons.search),
                          label: Text(_scanning ? '扫描中…' : '扫描附近设备'),
                        ),
                      ),
                    if (!connected && results.isNotEmpty)
                      for (final d in results)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.bluetooth, size: 20),
                          title: Text(d.name.isEmpty ? '(未命名)' : d.name),
                          subtitle: Text(d.address,
                              style: const TextStyle(fontSize: 11)),
                          trailing: _connecting == d.name
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2))
                              : const Icon(Icons.chevron_right, size: 18),
                          onTap: _connecting.isEmpty
                              ? () => _connect(d)
                              : null,
                        ),
                    if (!connected && !_scanning && results.isEmpty)
                      const Padding(
                        padding: EdgeInsets.only(top: 8),
                        child: Text('没有找到设备，确认模块已上电后再扫一次',
                            style:
                                TextStyle(fontSize: 12, color: Colors.grey)),
                      ),
                  ],
                ),
              ),
            ),

            // 识别码区
            if (_idCode.isNotEmpty) ...[
              const SizedBox(height: 16),
              Card(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('设备识别码',
                          style: TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: SelectableText(
                              _idCode,
                              style: const TextStyle(
                                  fontSize: 26,
                                  fontWeight: FontWeight.bold,
                                  letterSpacing: 3),
                            ),
                          ),
                          IconButton(
                            tooltip: '复制识别码',
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: _idCode));
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                    content: Text('识别码已复制'),
                                    duration: Duration(seconds: 1)),
                              );
                            },
                            icon: const Icon(Icons.copy, size: 20),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      const Text('把识别码填进「启动密码生成器」得到 8 位密码',
                          style: TextStyle(fontSize: 12, color: Colors.grey)),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                enableSuggestions: false,
                autocorrect: false,
                controller: _pwd,
                keyboardType: TextInputType.number,
                maxLength: 8,
                style: const TextStyle(fontSize: 18, letterSpacing: 3),
                decoration: const InputDecoration(
                  labelText: '启动密码',
                  hintText: '8 位数字',
                  counterText: '',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) {
                  if (!busy) _submit();
                },
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: busy ? null : _submit,
                  child: Text(busy
                      ? (lockLeft > 0
                          ? '锁定中 ${_mmss(lockLeft)}'
                          : '请稍候 $_cooldown 秒')
                      : '解锁'),
                ),
              ),
            ],

            if (_err.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_err,
                        style: const TextStyle(color: Colors.red, fontSize: 13)),
                    if (_err.contains('权限') || _err.contains('授权'))
                      TextButton.icon(
                        onPressed: () => openAppSettings(),
                        icon: const Icon(Icons.settings, size: 16),
                        label: const Text('打开系统设置授权'),
                      ),
                  ],
                ),
              ),
            if (_diag.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_diag,
                    style: const TextStyle(color: Colors.grey, fontSize: 12)),
              ),
          ],
        ),
      ),
    );
  }
}
