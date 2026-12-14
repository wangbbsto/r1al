import 'dart:async';
import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/auth_dialog_gate.dart';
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

class _BlePageState extends State<BlePage> {
  List<BleDeviceInfo> _results = [];
  StreamSubscription<int>? _authSub;
  bool _prompting = false;
  bool _scanning = false;
  List<CachedDevice> _cached = [];
  _BlePhase _phase = _BlePhase.list;
  String _connectingName = '';
  String _errorMsg = '';

  @override
  void initState() {
    super.initState();
    ble.ble.scanResults.addListener(_onScan);
    ble.ble.connected.addListener(_onConn);
    ble.ble.authTimedOut.addListener(_onAuthTimeout);
    // 认证事件与状态在进页即订阅：自动连接路径也要能收到 254/255
    _authSub = ble.ble.authEvents.listen(_onAuth);
    ble.ble.authenticated.addListener(_onAuthOk);
    // 主题切换/整树重建后按真实连接状态恢复，避免已连接却显示搜索列表；
    // 已连接时不再触发 autoConnect（防干扰现有连接）
    if (ble.ble.isConnected) {
      _phase = _BlePhase.connected;
    }
    _loadCached();
    // 进页即尝试缓存设备（按最近使用顺序，先命中先连）；已连接则跳过
    if (!ble.ble.isConnected) {
      unawaited(_autoConnectCached());
    }
  }

  Future<void> _loadCached() async {
    final list = await BleService.loadCachedDevices();
    if (!mounted) return;
    setState(() => _cached = list);
  }

  /// 自动扫描 + 优先连接缓存设备（失败静默，留在列表等手动）
  Future<void> _autoConnectCached() async {
    if (_cached.isEmpty) {
      final list = await BleService.loadCachedDevices();
      if (list.isEmpty) return;
      if (mounted) setState(() => _cached = list);
    }
    try {
      await ble.ble.ensureReady();
      await ble.ble.autoConnect();
    } catch (_) {
      // 权限/适配器异常：静默，用户可手动扫描
    }
    if (mounted && ble.ble.isConnected) {
      setState(() => _phase = _BlePhase.connected);
    }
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

  Future<void> _scan({bool showAll = false}) async {
    // 手动扫描一律回到默认 FFF0 过滤；只有「显示全部蓝牙设备」入口传 true。
    BleService.scanAllDevices = showAll;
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

  /// 官方 ffkjBootInto：长按切换强制升级模式。
  /// 已开启 → 退出；扫描中 → 不允许进入（硬限制）。
  Future<void> _toggleForceBoot() async {
    if (ForceBoot.isModeActive()) {
      await ForceBoot.exit();
      if (mounted) R1Toast.show(context, '强制升级模式已退出');
      return;
    }
    if (_scanning) {
      R1Toast.show(context, '请先停止扫描，再长按进入强制升级模式', ok: false);
      return;
    }
    try {
      await ble.ble.disconnect();
    } catch (_) {}
    try {
      final ok = await ForceBoot.start();
      if (!mounted) return;
      R1Toast.show(
          context, ok ? '强制升级模式已开启（广播 FFKJ-BOOT / 62B5）' : '广播开启失败',
          ok: ok);
    } catch (e) {
      if (mounted) R1Toast.show(context, '开启强制升级模式失败：$e', ok: false);
    }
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
      if (!mounted) return;
      setState(() => _phase = _BlePhase.connected);
      if (ble.ble.isBootDevice) {
        // 官方：点击 BOOT 即进入，不要密码，提示处于升级模式
        _toast('模块处于升级模式：无需密码，只能升级运行固件');
      } else {
        _toast('已连接，正在验证蓝牙密码…');
      }
      unawaited(_loadCached());
      // 握手（0xA0，必要时 0xA8）由 BleService 负责；认证事件已在 initState 订阅。
      // 认证超时/失败都不再自动弹密码框：20s 后显示「验证超时」+ 手动入口。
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

  void _onAuthTimeout() {
    if (!mounted) return;
    // 刷写期间握手 0xA0 被 otaBusy 闸门挡掉，超时是误报，不提示
    if (BleService.otaBusy) return;
    // 只在蓝牙页可见时弹；别的页面（如刷写页）不跨页打扰。
    // 蓝牙页内的状态文案（验证超时，可手动输入密码）保留。
    if (rootTab.value != 1) return;
    setState(() {});
    if (ble.ble.authTimedOut.value && ble.ble.connected.value) {
      _toast('设备信息验证超时，可手动输入密码重试');
    }
  }

  void _onAuthOk() {
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _onAuth(int status) async {
    // 只有蓝牙页可见时由本页处理；其他 tab 交给 App 全局弹窗，避免双弹
    if (rootTab.value != 1) return;
    if (ble.ble.isBootDevice) return; // BOOT 引导固件无密码流程
    // 已认证成功（2×0xA0 / 0xA8=1）后，模块偶发的"需要密码"提示帧不再介入
    if (ble.ble.authenticated.value) return;
    if (!mounted) return;
    if (status == 1) {
      _prompting = false;
      return;
    }
    if (AuthDialogGate.activationOpen) return; // 激活弹窗优先，密码框不叠加
    if (status == 254) {
      // 254 = 模块明确要求人工输入，立即弹框（对齐小程序）
      _pwdGrace?.cancel();
      _pwdGrace = null;
      _prompting = true;
      await _promptPassword();
      return;
    }
    if (status == 0) {
      // status=0 是「缓存密码 + 默认 1234 都已被模块拒绝」的确定失败，
      // 不再等 2s 宽限，直接弹框，避免用户以为没反应。
      _pwdGrace?.cancel();
      _pwdGrace = null;
      await BleService.clearPasswordFor(ble.ble.deviceAddress.value);
      _prompting = true;
      await _promptPassword();
      return;
    }
    // 255 由 BleService 静默发缓存/默认 1234，留 2s 兜底；
    // 认证成功就不弹（_promptPassword 会短路）。
    if (_prompting) return;
    if (_pwdGrace?.isActive == true) return;
    _prompting = true;
    _pwdGrace = Timer(const Duration(milliseconds: 2000), () {
      _pwdGrace = null;
      if (!mounted) return;
      _promptPassword();
    });
  }

  Timer? _pwdGrace; // 255/0 后给默认密码认证留窗口

  Future<void> _promptPassword() async {
    if (AuthDialogGate.activationOpen) {
      _prompting = false;
      return;
    }
    if (ble.ble.authenticated.value) {
      // 0xA8=255 后 BleService 已静默试过默认 1234 并认证成功，不再弹密码。
      _prompting = false;
      return;
    }
    final controller = TextEditingController();
    final key = await BleService.loadPasswordFor(ble.ble.deviceAddress.value);
    if (!mounted) return;
    if (key.isNotEmpty) {
      controller.text = key;
      controller.selection =
          TextSelection(baseOffset: 0, extentOffset: key.length);
    }
    AuthDialogGate.passwordOpen = true;
    String? input;
    try {
      input = await showDialog<String>(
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
    } finally {
      AuthDialogGate.passwordOpen = false;
    }
    _prompting = false;
    if (input == null || input.trim().isEmpty) {
      return;
    }
    if (ble.ble.authenticated.value) return;
    if (AuthDialogGate.activationOpen) return;
    _prompting = true;
    final status = await ble.ble.verifyPassword(input.trim());
    _prompting = false;
    if (!mounted) return;
    if (status == 1) {
      _toast('蓝牙密码正确，已保存');
    } else if (status == 0) {
      _toast('蓝牙密码错误');
      if (mounted && !AuthDialogGate.activationOpen) {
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
    R1Toast.show(context, msg);
  }

  @override
  void dispose() {
    _pwdGrace?.cancel();
    _authSub?.cancel();
    ble.ble.authenticated.removeListener(_onAuthOk);
    ble.ble.authTimedOut.removeListener(_onAuthTimeout);
    ble.ble.scanResults.removeListener(_onScan);
    ble.ble.connected.removeListener(_onConn);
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
    final filtered = _results;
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
                      Text(
                          authed
                              ? '已连接 · 设备信息验证通过'
                              : (ble.ble.authTimedOut.value
                                  ? '已连接 · 验证超时，可手动输入密码'
                                  : '已连接 · 待验证蓝牙密码'),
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
            if (!authed) ...[
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () {
                    if (_prompting) return;
                    _prompting = true;
                    _promptPassword();
                  },
                  style: OutlinedButton.styleFrom(
                    foregroundColor: R1Theme.pri,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(R1Theme.radius),
                    ),
                  ),
                  icon: const Icon(Icons.lock_outline_rounded, size: 18),
                  label: const Text('输入蓝牙密码'),
                ),
              ),
              const SizedBox(height: 8),
            ],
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

  /// 已缓存设备：握手成功过的模块，优先自动连接
  Widget _cachedCard() {
    if (_cached.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 6),
          child: Row(
            children: [
              Text('已缓存设备',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: R1Theme.textSub)),
              const Spacer(),
            ],
          ),
        ),
        Card(
          child: Column(
            children: [
              for (var i = 0; i < _cached.length; i++) ...[
                if (i > 0) const Divider(height: 1, indent: 16, endIndent: 16),
                ListTile(
                  leading: Icon(
                      i == 0 ? Icons.bluetooth_connected : Icons.bluetooth,
                      color: i == 0 ? R1Theme.green : R1Theme.pri),
                  title: Row(
                    children: [
                      Flexible(
                        child: Text(
                          _cached[i].name.isEmpty ? '未命名设备' : _cached[i].name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (i == 0) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(
                            color: R1Theme.green.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text('上次使用',
                              style: TextStyle(
                                  fontSize: 10, color: R1Theme.green)),
                        ),
                      ],
                    ],
                  ),
                  subtitle: Text(_cached[i].address),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TextButton(
                        onPressed: () => _connect(
                            BleDeviceInfo(_cached[i].name, _cached[i].address)),
                        child: const Text('连接'),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.close, size: 16),
                        tooltip: '移出缓存',
                        onPressed: () async {
                          // 删除缓存：若正在连这台，先断开；再清设备缓存 + 密码缓存。
                          // 不加地址黑名单，重新连接需手动扫描并重新输入密码。
                          if (ble.ble.isConnected &&
                              ble.ble.deviceAddress.value.toLowerCase() ==
                                  _cached[i].address.toLowerCase()) {
                            await ble.ble.disconnect();
                          }
                          await BleService.removeCachedDevice(
                              _cached[i].address);
                          await _loadCached();
                          _toast('已移出缓存，下次需手动连接并输入密码');
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),
      ],
    );
  }

  Widget _scanCard(List<BleDeviceInfo> list) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _cachedCard(),
        GestureDetector(
          onLongPress: _toggleForceBoot,
          child: FilledButton.icon(
            onPressed: _scanning ? null : () => _scan(),
            icon: Icon(_scanning ? Icons.radar : Icons.bluetooth_searching),
            label: Text(_scanning ? '正在搜索附近的蓝牙模块…' : '开始扫描'),
          ),
        ),
        const SizedBox(height: 6),
        // 搜不到设备时的逃生口：点一下解除 FFF0 过滤显示全部蓝牙设备；
        // 再点「开始扫描」即恢复默认只显示 TSL 模块。
        Center(
          child: BleService.scanAllDevices
              ? Text('已显示全部设备',
                  style: TextStyle(fontSize: 12, color: R1Theme.pri))
              : InkWell(
                  onTap: () => _scan(showAll: true),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 4),
                    child: Text('搜不到设备？显示全部蓝牙设备',
                        style: TextStyle(fontSize: 12, color: R1Theme.pri)),
                  ),
                ),
        ),
        const SizedBox(height: 16),
        if (list.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 48),
            alignment: Alignment.center,
            child: Text(
              '点击「开始扫描」搜索附近模块\n（默认名称形如 TSL…）',
              textAlign: TextAlign.center,
              style: TextStyle(color: R1Theme.textSub, height: 1.7),
            ),
          )
        else
          Card(
            child: Column(
              children: [
                for (var i = 0; i < list.length; i++) ...[
                  if (i > 0)
                    const Divider(height: 1, indent: 16, endIndent: 16),
                  ListTile(
                    leading: const Icon(Icons.bluetooth),
                    title: Text(list[i].name.isEmpty ? '未命名设备' : list[i].name),
                    subtitle: Text(list[i].address),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _connect(list[i]),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }
}
