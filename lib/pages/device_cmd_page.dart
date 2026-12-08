import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/auth_dialog_gate.dart';
import '../core/ble/ble_service.dart';
import '../core/proto/activation.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';
import '../core/ui.dart';
import 'widgets/activation_dialog.dart';

/// 参数配置（官方 `pages/config` = 设备管理指令）
///
/// 三组：模块操作（激活/反激活）、模块管理（设备查询/入库解绑/内测码/实验码）、
/// 高级设置（拉黑/移黑/服务器设置）。
///
/// 离线约束（用户锁定）：激活(0xAF)/反激活(0xAD)/服务器设置(本机存储) 可离线完成；
/// 设备查询/入库解绑/内测码/实验码/移黑 需官方服务器 → 提示离线不支持；
/// 设备拉黑 官方「暂不开发」。
class DeviceCmdPage extends StatefulWidget {
  const DeviceCmdPage({super.key});

  @override
  State<DeviceCmdPage> createState() => _DeviceCmdPageState();
}

class _DeviceCmdPageState extends State<DeviceCmdPage> {
  StreamSubscription? _rxSub;
  bool _connected = false;

  /// 激活流程中等待 0xAF 回包（data[0]：01 成功 / 00 校验失败 / 02 未激活）
  Completer<int>? _actWait;

  @override
  void initState() {
    super.initState();
    _connected = ble.ble.isConnected;
    ble.ble.connected.addListener(_onConn);
    _rxSub = ble.ble.rxFrames.listen((f) {
      if (f.type == Op.activate && f.data.isNotEmpty) {
        final w = _actWait;
        if (w != null && !w.isCompleted) {
          w.complete(f.data[0]);
        }
        // 非本页发起的 0xAF（如连上时的自动激活自检）不再弹 toast
      }
      if (f.type == Op.deactivate) _toast('模块已确认反激活');
    });
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    ble.ble.connected.removeListener(_onConn);
    super.dispose();
  }

  void _onConn() {
    if (mounted) setState(() => _connected = ble.ble.isConnected);
  }

  static String _actMsg(int code) => switch (code) {
        1 => '激活成功',
        2 => '设备未激活，请重试',
        _ => '激活失败：授权码错误',
      };

  bool _requireBle() {
    if (ble.ble.isConnected) return true;
    _toast('请先连接蓝牙');
    return false;
  }

  /// 激活模块（E2/E3/E6）
  /// 1) 自检帧 FF FF：01 = 恒放行母版，00 = 真校验，02 = 未激活
  /// 2) 候选链：UID 12 位移各算一码，每帧 600ms，≤25 帧，命中即停
  /// 3) 结果四件套弹窗
  Future<void> _doAuth() async {
    if (!_requireBle()) return;
    final uid = ble.uid;
    if (uid == null || uid.length < 12) {
      _toast('未取得有效 UID，先连接查询');
      return;
    }
    AuthDialogGate.activationOpen = true;
    final input = await showActivationDialog(context, uidHex: _hexOf(uid));
    if (input == null || !mounted) {
      AuthDialogGate.activationOpen = false;
      return;
    }

    // 整个激活流程都保持互斥：0xAF=02 会触发 App 全局「是否激活」提示，
    // 不能让它叠在参数页正在执行的激活流程上。
    var progressOpen = true;
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.4)),
              const SizedBox(width: 14),
              Expanded(
                child: Text('正在自检并按 12 种位移尝试激活…',
                    style: TextStyle(fontSize: 14, color: R1Theme.main)),
              ),
            ],
          ),
        ),
      ),
    ));
    _ActResult r;
    try {
      r = await _activateFlow(uid, input);
    } catch (_) {
      r = _ActResult.noResponse;
    } finally {
      if (progressOpen && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        progressOpen = false;
      }
      AuthDialogGate.activationOpen = false;
    }
    if (!mounted) return;
    if (r == _ActResult.success) {
      // 激活成功后模块密码回到默认 1234：先发 0xA8 验证，再缓存供下次连接
      try {
        await ble.ble.bleKey('1234');
      } catch (_) {}
      await BleService.savePassword('1234');
      unawaited(ble.ble.rememberCurrentDevice());
      unawaited(ble.ble.queryInfo());
    }
    _showActResult(r);
  }

  static String _hexOf(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0').toUpperCase()).join(' ');

  /// 发送一帧 0xAF 并等待回包；null = 超时
  Future<int?> _sendAct(List<int> payload, Duration wait) async {
    final c = Completer<int>();
    _actWait = c;
    try {
      await ble.ble.send(Op.activate, payload);
    } catch (_) {
      _actWait = null;
      return null;
    }
    try {
      return await c.future.timeout(wait);
    } on TimeoutException {
      return null;
    } finally {
      if (identical(_actWait, c)) _actWait = null;
    }
  }

  /// UID 前 12 字节循环左移
  static Uint8List _rot12(List<int> uid, int shift) {
    final b = uid.take(12).toList();
    return Uint8List.fromList(List.generate(12, (i) => b[(i + shift) % 12]));
  }

  Future<_ActResult> _activateFlow(List<int> uid, String manual) async {
    // ---- E2 自检 ----
    final probe =
        await _sendAct([0xFF, 0xFF], const Duration(milliseconds: 2000));
    if (probe == 1) return _ActResult.lenient;

    // ---- E3 候选链 ----
    final cands = <int>[];
    for (var sh = 0; sh < 12; sh++) {
      cands.add(uidToKey(_rot12(uid, sh)));
    }
    final m = manual.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '');
    if (m.length == 4) {
      final v = int.tryParse(m, radix: 16);
      if (v != null) cands.add(v);
    }
    if (cands.length > 25) cands.removeRange(25, cands.length);

    var saw02 = false;
    var sawAny = false;
    for (final k in cands) {
      final r = await _sendAct(
          [(k >> 8) & 0xFF, k & 0xFF], const Duration(milliseconds: 600));
      if (r == 1) return _ActResult.success;
      if (r == 0) sawAny = true;
      if (r == 2) {
        saw02 = true;
        sawAny = true;
      }
    }
    if (saw02) return _ActResult.notActive;
    if (sawAny) return _ActResult.badCode;
    return _ActResult.noResponse;
  }

  /// E6 结果四件套弹窗
  void _showActResult(_ActResult r) {
    final (title, body, ok) = switch (r) {
      _ActResult.success => ('激活成功', '模块已激活，全部功能可用。', true),
      _ActResult.lenient => (
          '模块为恒放行母版',
          '自检返回 01：该模块不校验激活码，任意码均通过。\n'
              '已跳过候选链，可直接使用。',
          true
        ),
      _ActResult.badCode => (
          '激活失败：校验不符',
          '12 个候选码全部被拒绝（返回 00）。\n'
              '请确认 UID 是否正确，或改用「读取真实 UID」后重试。',
          false
        ),
      _ActResult.notActive => (
          '模块未激活 / 长度错',
          '模块返回 02：激活通道未就绪或激活码长度不对。\n'
              '重新连接模块后重试。',
          false
        ),
      _ActResult.noResponse => ('模块无响应', '全部帧均无回包。请确认已连接，且未停留在调试通道。', false),
    };
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(ok ? Icons.check_circle : Icons.error_outline,
                color: ok ? R1Theme.green : R1Theme.danger, size: 22),
            const SizedBox(width: 8),
            Expanded(child: Text(title)),
          ],
        ),
        content: Text(body),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
        ],
      ),
    );
  }

  // ---- E4：读真实 UID（0x53 开通道 + 0x52 读四页）----
  Future<void> _readRealUid() async {
    if (!_requireBle()) return;
    final uid0 = ble.uid;
    if (uid0 == null || uid0.length < 14) {
      _toast('未取得 14B UID，先连接查询');
      return;
    }
    _toast('正在读取，约 3 秒…');
    final ch = await _txRx(
        Op.uidChannel, const [0x00], Op.uidChannel, const Duration(seconds: 3));
    final chUid = (ch != null && ch.length >= 15) ? ch.sublist(1, 15) : null;
    final useUid = chUid ?? uid0;

    final pages = <String>[];
    Uint8List? p474;
    for (var seq = 472; seq <= 475; seq++) {
      final d = await _txRx(Op.uidPage, [seq >> 8, seq & 0xFF, ...useUid],
          Op.uidPage, const Duration(seconds: 2));
      if (d == null) {
        pages.add('页 $seq：无返回');
        continue;
      }
      pages.add('页 $seq：${d.length} B');
      if (seq == 474) p474 = d;
    }
    // 落点 0x77AA8 → 页 474 偏移 0x2A8（0x77AA8 - 0x77000 = 0xAA8 = 0x800 + 0x2A8）
    String realUid = '未定位';
    if (p474 != null && p474.length > 0x2A8 + 14) {
      realUid = _hexOf(p474.sublist(0x2A8, 0x2A8 + 14));
    }
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('读取真实 UID'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('0x53 通道 UID：\n${chUid == null ? '无返回' : _hexOf(chUid)}'),
            const SizedBox(height: 8),
            Text('0x77AA8 落点 UID：\n$realUid'),
            const SizedBox(height: 8),
            Text(pages.join('\n'),
                style: const TextStyle(fontSize: 12, color: Colors.grey)),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
        ],
      ),
    );
  }

  /// 发一帧并等待指定 opcode 回包
  Future<Uint8List?> _txRx(
      int type, List<int> payload, int expectType, Duration wait) async {
    final c = Completer<Uint8List>();
    final sub = ble.ble.rxFrames.listen((f) {
      if (f.type == expectType && !c.isCompleted) c.complete(f.data);
    });
    try {
      await ble.ble.send(type, payload);
      return await c.future.timeout(wait);
    } catch (_) {
      return null;
    } finally {
      await sub.cancel();
    }
  }

  /// 二次确认弹窗
  Future<bool> _confirm(
      String title, String body, String action, Color tone) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: tone),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(action),
          ),
        ],
      ),
    );
    return ok == true;
  }

  /// 发完即报：不等待回包（模块反激活/复位后断连，回包基本收不到）。
  /// 按用户口径，反激活/恢复默认都必须由 App 先断开，不等模块自己掉线。
  Future<bool> _sendNoWait(
    int op,
    List<int> payload,
    String doneMsg, {
    bool forgetPassword = false,
  }) async {
    var sent = true;
    try {
      await ble.ble.send(op, payload);
    } catch (_) {
      // 写入瞬间断开：固件已收到并开始复位，视为成功
      sent = true;
    }
    try {
      // 给固件 300ms 收帧/启动复位，再由 App 主动断开
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await ble.ble.disconnect();
      if (forgetPassword) {
        await BleService.clearPassword();
        await BleService.removeCachedDevice(ble.ble.deviceAddress.value);
      }
    } catch (_) {}
    if (mounted) _toast(doneMsg);
    return sent;
  }

  /// 反激活（0xAD 带 14B UID）：发完即报
  Future<void> _doDeactivate() async {
    if (!_requireBle()) return;
    final uid = ble.uid;
    if (uid == null || uid.length < 14) {
      _toast('未取得完整 UID，先连接查询');
      return;
    }
    if (!await _confirm(
      '反激活模块',
      '确定反激活当前模块吗？\n\n'
          '⚠️ 会解除激活并恢复出厂配置，模块随后会自动重启断开连接。',
      '反激活',
      R1Theme.danger,
    )) {
      return;
    }
    await _sendNoWait(Op.deactivate, uid, '反激活指令已发送，模块将重启',
        forgetPassword: true);
  }

  /// 恢复默认参数（0xA4 带 14B UID）：与反激活分开、独立二次确认
  Future<void> _doRestoreDefault() async {
    if (!_requireBle()) return;
    final uid = ble.uid;
    if (uid == null || uid.length < 14) {
      _toast('未取得完整 UID，先连接查询');
      return;
    }
    if (!await _confirm(
      '恢复默认参数',
      '确定恢复模块默认参数吗？\n\n'
          '⚠️ 只清参数、不解除激活；模块会重启断开连接。',
      '恢复默认',
      R1Theme.warn,
    )) {
      return;
    }
    await _sendNoWait(Op.restoreDefault, uid, '恢复默认指令已发送，模块将重启');
  }

  /// 设备查询 / 入库解绑 / 移黑：官方走服务器，离线不支持
  void _offlineOnly(String name) {
    _toast('$name 需官方服务器，纯离线模式不支持');
  }

  /// 服务器设置：本机保存域名（官方 localStorage，不影响离线）
  Future<void> _setHost() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    final cur = p.getString('server_url') ?? '';
    final ctrl = TextEditingController(text: cur);
    final input = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('服务器设置'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            hintText: 'www.iffrc.com',
            helperText: '仅支持 域名[:端口]，如 www.iffrc.com',
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, ''),
              child: const Text('恢复默认')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('保存')),
        ],
      ),
    );
    if (input == null || !mounted) return;
    if (input.isEmpty) {
      await p.remove('server_url');
      if (!mounted) return;
      _toast('已恢复默认域名');
      return;
    }
    if (!RegExp(r'^(https?://)?[\w.-]+(:\d{1,5})?$').hasMatch(input)) {
      _toast('仅支持 域名[:端口]，如 www.iffrc.com');
      return;
    }
    await p.setString('server_url', input);
    if (!mounted) return;
    _toast('域名已保存（离线模式不联网）');
  }

  void _toast(String msg) {
    R1Toast.show(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    final groups = [
      (
        '模块操作',
        [
          _Item('auth', '激活模块', '激活当前模块', Icons.verified_user_outlined,
              const [Color(0xFF22D3EE), Color(0xFF0EA5E9)], _doAuth),
          _Item('reset', '反激活模块', '解除激活并恢复出厂', Icons.restart_alt,
              const [Color(0xFFA855F7), Color(0xFF6366F1)], _doDeactivate),
          _Item(
              'restore',
              '恢复默认参数',
              '仅清参数，不解除激活',
              Icons.settings_backup_restore,
              const [Color(0xFFF59E0B), Color(0xFFF43F5E)],
              _doRestoreDefault),
        ],
      ),
      (
        '模块管理',
        [
          _Item(
              'deviceSelect',
              '设备查询',
              '输入设备ID或车辆VIN查询',
              Icons.search,
              const [Color(0xFFF59E0B), Color(0xFFF43F5E)],
              () => _offlineOnly('设备查询')),
          _Item(
              'goDefault',
              '入库解绑',
              '输入设备ID或车辆VIN解绑',
              Icons.link_off,
              const [Color(0xFF22D3EE), Color(0xFF0EA5E9)],
              () => _offlineOnly('入库解绑')),
          _Item(
              'getBetaTestCode',
              '生成内测码',
              '输入设备ID生成内测码',
              Icons.vpn_key_outlined,
              const [Color(0xFFA855F7), Color(0xFF6366F1)],
              () => _offlineOnly('生成内测码')),
          _Item(
              'getExperimentCode',
              '生成实验码',
              '输入设备ID生成实验码',
              Icons.science_outlined,
              const [Color(0xFFF59E0B), Color(0xFFF43F5E)],
              () => _offlineOnly('生成实验码')),
        ],
      ),
      (
        '高级设置',
        [
          _Item(
              'goBlacklist',
              '设备拉黑',
              '输入设备ID或车辆VIN拉黑（暂不开发）',
              Icons.block,
              const [Color(0xFF22D3EE), Color(0xFF0EA5E9)],
              () => _toast('设备拉黑 暂不开发')),
          _Item(
              'goBlacklistExit',
              '设备移黑',
              '输入设备ID或车辆VIN移黑',
              Icons.person_off_outlined,
              const [Color(0xFFA855F7), Color(0xFF6366F1)],
              () => _offlineOnly('设备移黑')),
          _Item('hostset', '服务器设置', '配置服务器域名', Icons.dns_outlined,
              const [Color(0xFFF59E0B), Color(0xFFF43F5E)], _setHost),
        ],
      ),
    ];

    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('参数配置',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 4, 18, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text('设备管理指令',
                        style: TextStyle(fontSize: 13, color: R1Theme.sub)),
                  ),
                  _StatusChip(connected: _connected),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                children: [
                  for (final (name, items) in groups) ...[
                    Padding(
                      padding: const EdgeInsets.only(top: 14, bottom: 8),
                      child: Text(name,
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: R1Theme.sub)),
                    ),
                    Card(
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        children: [
                          for (var i = 0; i < items.length; i++) ...[
                            if (i > 0) Divider(height: 1, indent: 62),
                            _tile(items[i]),
                          ],
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tile(_Item it) {
    return R1Pressable(
      onTap: it.onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: it.tone,
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(it.icon, size: 20, color: Colors.white),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(it.name,
                      style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: R1Theme.main)),
                  const SizedBox(height: 2),
                  Text(it.desc,
                      style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                ],
              ),
            ),
            Icon(Icons.chevron_right, size: 20, color: R1Theme.sub),
          ],
        ),
      ),
    );
  }
}

enum _ActResult { success, lenient, badCode, notActive, noResponse }

class _StatusChip extends StatelessWidget {
  final bool connected;
  const _StatusChip({required this.connected});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: connected ? const Color(0xFFE8F8EF) : const Color(0xFFF3F4F6),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: connected ? R1Theme.green : R1Theme.sub,
            ),
          ),
          const SizedBox(width: 5),
          Text(connected ? '已连接·参数配置' : '未连接',
              style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: connected ? R1Theme.green : R1Theme.sub)),
        ],
      ),
    );
  }
}

class _Item {
  final String id;
  final String name;
  final String desc;
  final IconData icon;
  final List<Color> tone;
  final VoidCallback onTap;
  const _Item(this.id, this.name, this.desc, this.icon, this.tone, this.onTap);
}
