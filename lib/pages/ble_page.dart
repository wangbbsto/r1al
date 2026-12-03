import 'dart:async';
import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/ble/ble_service.dart';
import '../core/proto/forceboot.dart';
import '../core/theme.dart';

/// 蓝牙页（官方 4.0.2「蓝牙」tab）：扫描 / 连接 / 密码认证 / 断开。
/// 连接认证流程从首页迁出，首页只保留状态与控制。
class BlePage extends StatefulWidget {
  const BlePage({super.key});

  @override
  State<BlePage> createState() => _BlePageState();
}

enum _BlePhase { list, connecting, connected, error }

class _BlePageState extends State<BlePage> with WidgetsBindingObserver {
  final _nameFilter = TextEditingController();
  List<BleDeviceInfo> _results = [];
  Timer? _autoAuthTimer;
  StreamSubscription<int>? _authSub;
  bool _prompting = false;
  bool _scanning = false;
  _BlePhase _phase = _BlePhase.list;
  String _connectingName = '';
  String _errorMsg = '';
  /// 「最近连接」缓存（最多 5 条，最新在前）
  List<CachedDevice> _cached = const [];
  bool _autoOn = true;

  @override
  void initState() {
    super.initState();
    ble.ble.scanResults.addListener(_onScan);
    ble.ble.connected.addListener(_onConn);
    // 主题切换/整树重建后按真实连接状态恢复，避免已连接却显示搜索列表；
    // 已连接时不再触发 autoConnect（防干扰现有连接）
    if (ble.ble.isConnected) {
      _phase = _BlePhase.connected;
    }
    // md「缓存设备自动连接」：进页先走快速路径，未命中再 60ms 轮询扫描（5s 上限，
    // 命中即停扫再建链），连接成功后台跟进认证，失败静默。
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadCached());
    unawaited(_loadAutoPref());
    unawaited(_autoConnectOnEnter());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 切后台再回前台：链路仍在则走 connectedDevices 快速路径，无扫描
    if (state == AppLifecycleState.resumed && !ble.ble.isConnected) {
      unawaited(_autoConnectOnEnter());
    }
  }

  Future<void> _autoConnectOnEnter() async {
    if (!mounted || ble.ble.isConnected) return;
    if (!BleService.autoConnectEnabled) return;
    try {
      await ble.ble.ensureReady();
    } catch (_) {
      return; // 权限/适配器异常：交给用户手动扫描
    }
    if (!mounted || ble.ble.isConnected) return;
    final ok = await ble.ble.autoConnect();
    if (!mounted) return;
    if (ok) {
      setState(() => _phase = _BlePhase.connected);
      await _loadCached();
    }
  }

  Future<void> _loadCached() async {
    final list = await BleService.loadCachedDevices();
    if (!mounted) return;
    setState(() => _cached = list);
  }

  Future<void> _loadAutoPref() async {
    await BleService.loadAutoConnectPref();
    if (!mounted) return;
    setState(() => _autoOn = BleService.autoConnectEnabled);
  }

  void _onScan() {
    if (mounted) {
      setState(() {
        _results = ble.ble.scanResults.value;
        _scanning = ble.ble.state.value == BleState.scanning;
      });
    }
  }

  void _onConn() {
    if (!mounted) return;
    if (ble.ble.isConnected) {
      if (_phase == _BlePhase.list || _phase == _BlePhase.connecting) {
        _phase = _BlePhase.connected;
      }
    } else {
      if (_phase == _BlePhase.connected || _phase == _BlePhase.error) {
        _phase = _BlePhase.list;
      }
    }
    setState(() {});
  }

  Future<void> _scan() async {
    if (ForceBoot.isModeActive()) {
      // 官方：强制升级模式中拒绝扫描
      R1Toast.show(context, '强制升级模式中，请先退出该模式再扫描', ok: false);
      return;
    }
    setState(() {
      _results = [];
      _scanning = true;
      _errorMsg = '';
    });
    try {
      await ble.ble.ensureReady();
      await ble.ble.startScan();
    } catch (e) {
      if (mounted) {
        setState(() {
          _scanning = false;
          _errorMsg = '$e';
        });
        R1Toast.show(context, '$e', ok: false);
      }
      return;
    }
    // 扫描 10 秒，结果由 scanResults 实时推送
    await Future.delayed(const Duration(seconds: 10));
    await ble.ble.stopScan();
    if (mounted) setState(() => _scanning = false);
  }

  Future<void> _connect(BleDeviceInfo d) async {
    ble.ble.markUserConnect(); // 阻止自动重连干扰手动流程
    if (mounted) {
      setState(() {
        _phase = _BlePhase.connecting;
        _connectingName = d.name.isEmpty ? d.address : d.name;
      });
    }
    try {
      await ble.ble.connect(d);
      ble.ble.resetAutoAttempts();
      unawaited(_loadCached());
      if (!mounted) return;
      setState(() => _phase = _BlePhase.connected);
      _toast('已连接，正在验证蓝牙密码…');
      await ble.ble.queryInfo();
      _authSub?.cancel();
      _authSub = ble.ble.authEvents.listen(_onAuth);
      ble.ble.authenticated.addListener(_onAuthOk);
      // v1.30 方案B 兜底：5s 未认证不重连循环；有配置帧=成功，无则弹框介入
      _autoAuthTimer?.cancel();
      _autoAuthTimer = Timer(const Duration(seconds: 5), () async {
        if (!mounted ||
            !ble.ble.connected.value ||
            ble.ble.authenticated.value) {
          return;
        }
        if (ble.ble.configBytes != null) {
          ble.ble.authenticated.value = true;
          // 连接成功静默：顶部状态条/首页已有"已连接"标识，不再弹居中提示
        } else if (await BleService.hasSavedPassword()) {
          _onAuth(255);
        } else {
          _onAuth(254);
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _phase = _BlePhase.error;
          _errorMsg = e.toString();
        });
        _toast('连接失败: $e');
      }
    }
  }

  void _onAuthOk() {
    // 连接成功静默：顶部状态条/首页已有"已连接"标识，不再弹居中提示
  }

  Future<void> _onAuth(int status) async {
    // 已认证成功（配置帧/0xA8=1）后，模块偶发的"需要密码"提示帧不再介入
    if (ble.ble.authenticated.value) return;
    if (status == 1 || _prompting || !mounted) return;
    if (status == 0) {
      BleService.clearPassword();
    } else if (status == 254 || status == 255) {
      if (await BleService.hasSavedPassword()) {
        unawaited(_autoVerify());
        return;
      }
    }
    _prompting = true;
    _promptPassword();
  }

  /// 自动验证节流闸：连续「254/255 → 自动重连 → 再 254/255」时，
  /// 15s 内只自动重连一次；自动路径失败保持静默（连接仍挂着，等模块
  /// 后续 0xA0/0xA8 帧自然完成认证），仅用户手动连接或密码错误才弹框。
  DateTime? _lastAutoVerifyAt;

  Future<void> _autoVerify() async {
    final now = DateTime.now();
    if (_lastAutoVerifyAt != null &&
        now.difference(_lastAutoVerifyAt!) < const Duration(seconds: 15)) {
      // 节流：自动路径不打扰（不弹框、不重连），等待下一次自然认证事件
      return;
    }
    _lastAutoVerifyAt = now;
    final code = await BleService.loadPassword();
    if (code.isEmpty || !mounted) return;
    _toast('正在自动验证密码…');
    final r = await ble.ble.verifyPassword(code);
    if (!mounted) return;
    if (r == 0) {
      // 密码错误：存的不对，清掉并弹框让用户重输（唯一必须打扰的场景）
      _prompting = true;
      _promptPassword();
    } else if (r == 1) {
      // 自动验证成功：无需动作
    } else if (ble.ble.userHandsOn) {
      // 用户手动连接会话：验证失败需要用户介入，弹框（密码已预填）
      _prompting = true;
      _promptPassword();
    }
    // 自动路径（非手动接管）的 null/-2/255：静默，保持「验证中」，
    // 由模块 0xA0/0xA8 帧自然完成认证或 15s 后由下一事件重试
  }

  Future<void> _promptPassword() async {
    final controller = TextEditingController();
    final key = await BleService.loadPassword();
    if (!mounted) return;
    if (key.isNotEmpty) {
      controller.text = key;
      controller.selection =
          TextSelection(baseOffset: 0, extentOffset: key.length);
    }
    final input = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('请输入蓝牙密码'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 4,
          keyboardType: TextInputType.text,
          obscureText: true,
          decoration: const InputDecoration(
            hintText: '蓝牙密码（4位，默认 1234）',
            counterText: '',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, null),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              if (controller.text.trim().length != 4) return;
              Navigator.pop(ctx, controller.text);
            },
            child: const Text('验证'),
          ),
        ],
      ),
    );
    _prompting = false;
    if (input == null || input.trim().isEmpty) {
      if (input != null && mounted) {
        _prompting = true;
        _promptPassword();
      }
      return;
    }
    _prompting = true;
    final status = await ble.ble.verifyPassword(input.trim());
    _prompting = false;
    if (!mounted) return;
    if (status == 1) {
      _toast('蓝牙密码正确，已保存');
    } else if (status == 0) {
      _toast('蓝牙密码错误');
      if (mounted) {
        _prompting = true;
        _promptPassword();
      }
    } else if (status == -2) {
      _toast('自动重连失败，请手动重连后再试');
    } else {
      _toast(status == null ? '密码验证无响应' : '密码验证待确认');
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    R1Toast.show(context, msg);
  }

  @override
  void dispose() {
    _authSub?.cancel();
    _autoAuthTimer?.cancel();
    ble.ble.authenticated.removeListener(_onAuthOk);
    ble.ble.scanResults.removeListener(_onScan);
    ble.ble.connected.removeListener(_onConn);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 阶段与真实连接状态兜底对齐（重建、异常路径后 _phase 可能过期）
    if (ble.ble.isConnected) {
      if (_phase != _BlePhase.connecting && _phase != _BlePhase.connected) {
        _phase = _BlePhase.connected;
      }
    } else if (_phase == _BlePhase.connected) {
      _phase = _BlePhase.list;
    }
    final authed = ble.ble.authenticated.value;
    final filtered = _nameFilter.text.trim().isEmpty
        ? _results
        : _results
            .where((d) => d.name
                .toLowerCase()
                .contains(_nameFilter.text.trim().toLowerCase()))
            .toList();
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          const Text('蓝牙',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
          const SizedBox(height: 14),
          switch (_phase) {
            _BlePhase.connecting => _connectingCard(),
            _BlePhase.connected => _connectedCard(authed),
            _BlePhase.error => _errorCard(),
            _BlePhase.list => _scanCard(filtered),
          },
        ],
      ),
    );
  }

  Widget _connectingCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            const SizedBox(height: 6),
            const SizedBox(
              width: 26,
              height: 26,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(height: 14),
            Text('正在连接 $_connectingName…',
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
            const SizedBox(height: 4),
            Text('蓝牙通道建立 + 服务发现 + 密码验证',
                style: TextStyle(fontSize: 12, color: R1Theme.sub)),
            const SizedBox(height: 16),
            OutlinedButton(
              onPressed: () {
                ble.ble.disconnect();
                setState(() => _phase = _BlePhase.list);
              },
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            Icon(Icons.error_outline, size: 34, color: R1Theme.danger),
            const SizedBox(height: 10),
            Text('连接失败',
                style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
            const SizedBox(height: 6),
            Text(_errorMsg,
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: R1Theme.sub)),
            const SizedBox(height: 14),
            FilledButton(
              onPressed: () => setState(() => _phase = _BlePhase.list),
              child: const Text('返回设备列表'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _connectedCard(bool authed) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Row(
              children: [
                Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: authed ? R1Theme.greenBright : R1Theme.warn,
                    boxShadow: [
                      BoxShadow(
                        color: (authed ? R1Theme.greenBright : R1Theme.warn)
                            .withValues(alpha: 0.6),
                        blurRadius: 10,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ValueListenableBuilder<String>(
                        valueListenable: ble.ble.deviceName,
                        builder: (_, name, __) => Text(
                          name.isEmpty ? 'TSL设备' : name,
                          style: const TextStyle(
                              fontSize: 17, fontWeight: FontWeight.w700),
                        ),
                      ),
                      Text(authed ? '已连接 · 设备信息验证通过' : '验证中…',
                          style:
                              TextStyle(fontSize: 12, color: R1Theme.textSub)),
                    ],
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: R1Theme.green.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(999),
                    border:
                        Border.all(color: R1Theme.green.withValues(alpha: 0.4)),
                  ),
                  child: Text('TSL9',
                      style: TextStyle(color: R1Theme.green, fontSize: 12)),
                ),
              ],
            ),
            const SizedBox(height: 14),
            // 断开连接：全宽红色描边按钮，破坏性操作一目了然
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () => ble.ble.disconnect(),
                style: OutlinedButton.styleFrom(
                  foregroundColor: R1Theme.danger,
                  side:
                      BorderSide(color: R1Theme.danger.withValues(alpha: 0.55)),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(R1Theme.radius),
                  ),
                  textStyle: const TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w700),
                ),
                icon: const Icon(Icons.link_off, size: 18),
                label: const Text('断开连接'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _scanCard(List<BleDeviceInfo> list) {
    final sorted = [...list]..sort((a, b) => b.rssi.compareTo(a.rssi));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_cached.isNotEmpty) ...[
          _recentCard(),
          const SizedBox(height: 12),
        ],
        TextField(
          controller: _nameFilter,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(
            labelText: '过滤设备名（留空扫全部）',
            prefixIcon: Icon(Icons.search),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _scanning ? null : _scan,
          icon: Icon(_scanning ? Icons.radar : Icons.bluetooth_searching),
          label: Text(_scanning ? '正在搜索附近的蓝牙模块…' : '开始扫描'),
        ),
        const SizedBox(height: 16),
        if (sorted.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 40),
            alignment: Alignment.center,
            child: Text(
              _scanning
                  ? '正在搜索附近模块…'
                  : '点击「开始扫描」搜索附近模块\n（默认名称形如 TSL…）',
              textAlign: TextAlign.center,
              style: TextStyle(color: R1Theme.textSub, height: 1.7),
            ),
          )
        else
          Card(
            child: Column(
              children: [
                for (var i = 0; i < sorted.length; i++) ...[
                  if (i > 0)
                    const Divider(height: 1, indent: 16, endIndent: 16),
                  _deviceTile(sorted[i]),
                ],
              ],
            ),
          ),
      ],
    );
  }

  /// 设备行：名称 + 地址 + 信号条
  Widget _deviceTile(BleDeviceInfo d) {
    return ListTile(
      leading: Icon(Icons.bluetooth, color: R1Theme.pri),
      title: Text(d.name.isEmpty ? '未命名设备' : d.name),
      subtitle: Text(d.address),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _signalBar(d.rssi),
          const SizedBox(width: 6),
          const Icon(Icons.chevron_right),
        ],
      ),
      onTap: () => _connect(d),
    );
  }

  /// 三格信号条：>-60 满格 / -60~-80 两格 / <-80 一格
  Widget _signalBar(int rssi) {
    final level = rssi >= -60
        ? 3
        : rssi >= -80
            ? 2
            : 1;
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (var i = 1; i <= 3; i++)
          Container(
            width: 3,
            height: 4.0 + i * 3,
            margin: const EdgeInsets.only(left: 2),
            decoration: BoxDecoration(
              color: i <= level
                  ? R1Theme.pri
                  : R1Theme.line,
              borderRadius: BorderRadius.circular(1.5),
            ),
          ),
      ],
    );
  }

  /// 「最近连接」：缓存设备一键连 + 自动连接开关
  Widget _recentCard() {
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 8, 2),
            child: Row(
              children: [
                Icon(Icons.history, size: 16, color: R1Theme.pri),
                const SizedBox(width: 6),
                Text('最近连接',
                    style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: R1Theme.main)),
                const Spacer(),
                Text('${_cached.length}/5',
                    style: TextStyle(fontSize: 11.5, color: R1Theme.sub)),
              ],
            ),
          ),
          for (final c in _cached)
            ListTile(
              dense: true,
              leading: const Icon(Icons.bluetooth_connected, size: 18),
              title: Text(c.name.isEmpty ? '未命名设备' : c.name,
                  style: const TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w600)),
              subtitle: Text(c.address,
                  style: TextStyle(fontSize: 11.5, color: R1Theme.sub)),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed: _phase == _BlePhase.connecting
                        ? null
                        : () => _connect(
                              BleDeviceInfo(c.name, c.address),
                            ),
                    child: const Text('连接'),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 16),
                    color: R1Theme.sub,
                    tooltip: '从最近连接里移除',
                    onPressed: () async {
                      await BleService.removeCachedDevice(c.address);
                      await _loadCached();
                    },
                  ),
                ],
              ),
            ),
          Divider(height: 1, indent: 14, endIndent: 14, color: R1Theme.line),
          SwitchListTile(
            dense: true,
            value: _autoOn,
            title: const Text('自动连接',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            subtitle: Text('启动 App 时自动连最近用过的模块',
                style: TextStyle(fontSize: 11.5, color: R1Theme.sub)),
            onChanged: (v) async {
              setState(() => _autoOn = v);
              await BleService.setAutoConnectEnabled(v);
            },
          ),
        ],
      ),
    );
  }
}
