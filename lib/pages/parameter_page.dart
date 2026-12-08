import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/settings.dart';
import '../core/theme.dart';
import 'blebtn_page.dart';
import 'blehost_page.dart';
import 'module_switch_page.dart';
import 'rgb_page.dart';

/// 控制页（官方 4.0.2 set 页布局，用户验收稿）：
/// 3 个子 tab（快捷功能 / AP辅助 / 基础参数）+ 公共区
/// （扩展功能 D933、EAP 设置、FSD 设置、座椅调节/记忆、车门、模拟滚轮）。
/// 参数读写对齐 A3Settings 76B 配置帧；FSD 为官方 uiOnly 纯本地设置。
class ParameterPage extends StatefulWidget {
  const ParameterPage({super.key});

  @override
  State<ParameterPage> createState() => _ParameterPageState();
}

class _ParameterPageState extends State<ParameterPage> {
  // ---- 参数帧 ----
  Uint8List? _buf;
  Map<String, int> _values = {};
  String _rxDiag = '';
  final ScrollController _scroll = ScrollController();
  StreamSubscription? _rxSub;

  // ---- FSD 本地状态（uiOnly）----

  // ---- 实验室功能（官方 labToggle，纯本地）----

  /// 防连点：整帧回写较慢，避免连续点击产生多帧乱序
  bool _writing = false;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _load();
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
        _apply(cached, '未连接 · 显示最近缓存参数（不可写入）');
      } else {
        // 没有任何底帧：只显示字段默认值，并且禁止写入（避免用全 0 帧覆盖模块）
        if (!mounted) return;
        setState(() {
          _buf = null;
          _values = {};
          _rxDiag = '未连接 · 显示字段默认值（不可写入）';
        });
      }
      return;
    }
    setState(() {});
    try {
      await ble.ble.queryInfo();
    } catch (e) {
      setState(() => _rxDiag = '读取失败：$e');
    }
  }

  void _apply(Uint8List buf, [String? note]) {
    final vals = <String, int>{};
    for (final f in A3Settings.fields) {
      vals[f.id] = A3Settings.decodeField(buf, f);
    }
    if (!mounted) return;
    setState(() {
      _buf = buf;
      _values = vals;
      _rxDiag = note ?? '参数已读取';
    });
  }

  /// 写单个字段（读 A0 → 改位域 → 整帧回写 A3）
  ///
  /// ⚠️ 没有底帧时**绝不能写**：官方 `advancedSettings.writeConfig` 在
  /// `configBytes` 缺失时拒绝发送并提示「正在等待模块自动同步设置」，
  /// 否则会用一帧全 0 覆盖模块的所有参数。
  Future<void> _writeField(SettingsField f, int value) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (_writing) {
      _toast('上一条设置还在发送，请稍候');
      return;
    }
    final base = _buf ?? ble.ble.configBytes;
    if (base == null || base.length < 35) {
      _buf = null;
      _rxDiag = '正在等待模块上报参数，暂不能写入';
      setState(() {});
      _toast('正在等待模块自动同步设置');
      try {
        await ble.ble.queryInfo();
      } catch (_) {}
      return;
    }
    // 官方 updateState 的互斥：AP恢复 与 EAP辅助 不能同时开
    final patch = <String, int>{f.id: value};
    if (f.id == 'apAutoOpenType' && value > 0) patch['fsd'] = 0;
    if (f.id == 'fsd' && value > 0) patch['apAutoOpenType'] = 0;

    final out = A3Settings.merge(base, patch);
    _writing = true;
    try {
      await ble.ble.writeParams(out);
      if (!mounted) return;
      setState(() {
        _buf = out;
        patch.forEach((k, v) => _values[k] = v);
      });
      _toast('「${f.name}」已设置');
    } catch (e) {
      _toast('设置失败：$e');
    } finally {
      _writing = false;
    }
  }

  // ---- FSD（uiOnly，本地持久化）----
  // ---- 动作 ----
  void _toast(String msg, {bool err = false}) {
    R1Toast.show(context, msg, err: err);
  }

  // ---------- 选择器 ----------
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
                  style: TextStyle(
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
                          ? Icon(Icons.check, color: R1Theme.pri, size: 20)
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

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          _header(),
          Expanded(
            child: ListView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
              children: [
                if (!_canWrite) _lockBanner(),
                _toolsCard(),
                _pwdTile(),
                // 官方 set?scope=quick 分区顺序：
                // 模块设置 → 驾驶偏好 → 灯光提醒 → 座舱便利 → 鸣笛联动 → 门盖联动 → 实验功能
                for (final sec in _quickSectionOrder) ...[
                  if (_fieldsOf(sec).isNotEmpty) ...[
                    _section(sec),
                    _secCard(_fieldsOf(sec),
                        tail: sec == '驾驶偏好' ? _dangerRows() : const []),
                  ],
                ],
                _section('实验功能'),
                _labCard(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 参数锁定提示条（没有底帧 = 不能写）
  Widget _lockBanner() {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: R1Theme.warn.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: R1Theme.warn.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Icon(Icons.lock_outline, size: 16, color: R1Theme.warn),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              ble.ble.isConnected
                  ? '正在等待模块上报参数（0xA0），暂不可写入'
                  : '未连接模块：以下为字段默认值，仅供预览',
              style: TextStyle(fontSize: 12, color: R1Theme.warn),
            ),
          ),
        ],
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 4),
      child: Row(
        children: [
          ValueListenableBuilder<bool>(
            valueListenable: ble.ble.connected,
            builder: (_, ok, __) => ValueListenableBuilder<bool>(
              valueListenable: ble.ble.authenticated,
              builder: (_, authed, __) => Row(
                children: [
                  Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: ok
                          ? (authed ? R1Theme.greenBright : R1Theme.warn)
                          : R1Theme.danger,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    ok ? (authed ? '已连接' : '验证中…') : '未连接',
                    style: TextStyle(fontSize: 13, color: R1Theme.sub),
                  ),
                  IconButton(
                    tooltip: '重新读取参数',
                    onPressed: _load,
                    icon: Icon(Icons.refresh, size: 20, color: R1Theme.pri),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 当前模块硬件版本（0xA0 设备信息帧 byte0；未知为 0，官方视为全支持）
  int get _hwVer {
    final f = ble.ble.deviceInfoFrame;
    return (f != null && f.isNotEmpty) ? f[0] : 0;
  }

  /// 是否有可写底帧（未连接 / 还没收到 0xA0 时一律只读）
  bool get _canWrite => ble.ble.isConnected && _buf != null;

  List<SettingsField> get _quickFields => A3Settings.fields
      .where((f) =>
          f.group == '快捷功能设置' &&
          A3Settings.visibleInSettings(f, labOn: true, hwVer: _hwVer) &&
          !f.labToggle && // 实验室功能单独一行，不混在字段里
          f.id != 'beep' &&
          f.id != 'led') // beep/led 归基础参数 tab
      .toList();

  Widget _section(String title) => R1Section(title);

  /// 顶部模块工具入口（从「我的」收进来）
  Widget _toolsCard() {
    Widget item(IconData icon, String label, VoidCallback onTap) => Expanded(
          child: R1Pressable(
            onTap: onTap,
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 2),
              child: Column(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: R1Theme.cardSoft,
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(icon, size: 19, color: R1Theme.pri),
                  ),
                  const SizedBox(height: 6),
                  Text(label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: R1Theme.main)),
                ],
              ),
            ),
          ),
        );

    void go(Widget page) =>
        Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));

    return Card(
      margin: const EdgeInsets.only(top: 8, bottom: 4),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Column(
          children: [
            Row(
              children: [
                // 小程序：蓝牙按钮配对 → pages/bleHost（0xF0 主机配对）
                item(Icons.keyboard_alt_outlined, '蓝牙按钮配对',
                    () => go(const BleHostPage())),
                // 小程序：蓝牙按钮 → pages/bleBtn（0xBA 按钮配置）
                item(Icons.bluetooth_connected, '蓝牙按钮',
                    () => go(const BleBtnPage())),
                item(Icons.lightbulb_outline, '氛围灯', () => go(const RgbPage())),
              ],
            ),
            Row(
              children: [
                item(Icons.handyman_outlined, '维护模式', _goService),
                item(Icons.toggle_on_outlined, '模块开关',
                    () => go(const ModuleSwitchPage())),
                item(Icons.power_settings_new, '重启模块', _rebootModule),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _pwdTile() => Card(
        child: R1Pressable(
          onTap: _changePassword,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
            child: Row(
              children: [
                Icon(Icons.password, size: 19, color: R1Theme.pri),
                const SizedBox(width: 10),
                Expanded(
                  child: Text('修改密码',
                      style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: R1Theme.main)),
                ),
                Icon(Icons.chevron_right, size: 18, color: R1Theme.sub),
              ],
            ),
          ),
        ),
      );

  /// 维护模式：确认后发 0xA7 / 255（官方 serviceMode），失败给出提示
  Future<void> _goService() async {
    if (!ble.ble.isConnected) {
      R1Toast.show(context, '请先连接模块', err: true);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('维护模式'),
        content: const Text('车辆必须处于安全静止状态。确定进入维护模式吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('进入')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await ble.ble.send(Op.vehicleCtrl, [VehicleCmd.goService]);
      R1Toast.show(context, '维护模式指令已发送');
    } catch (e) {
      R1Toast.show(context, '发送失败：$e', err: true);
    }
  }

  Future<void> _rebootModule() async {
    final uid = ble.uid;
    if (!ble.ble.isConnected || uid == null) {
      R1Toast.show(context, '先连接模块', err: true);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重启模块'),
        content: const Text('重启期间蓝牙会断开，需要重新连接。确定重启吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('重启')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ble.ble.reboot(uid);
      if (mounted) R1Toast.show(context, '重启指令已发送');
    } catch (e) {
      if (mounted) R1Toast.show(context, '发送失败：$e', err: true);
    }
  }

  /// 修改密码（0xA9：deviceInfo[0..17] + 旧4位 + 新4位，共 26B）
  Future<void> _changePassword() async {
    final info = ble.ble.deviceInfoFrame;
    if (info == null || info.length < 18) {
      R1Toast.show(context, '先连接模块读取设备信息', err: true);
      return;
    }
    final oldCtl = TextEditingController();
    final newCtl = TextEditingController();
    final againCtl = TextEditingController();
    String? err;
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
        Widget field(String label, TextEditingController c) => Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: TextField(
                controller: c,
                keyboardType: TextInputType.number,
                maxLength: 4,
                obscureText: true,
                decoration: InputDecoration(labelText: label, counterText: ''),
              ),
            );
        return Padding(
          padding: EdgeInsets.fromLTRB(
              16, 16, 16, 16 + MediaQuery.of(ctx).viewInsets.bottom),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('修改模块密码',
                  style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: R1Theme.main)),
              const SizedBox(height: 4),
              Text('4 位数字，修改后需用新密码重新连接',
                  style: TextStyle(fontSize: 12, color: R1Theme.sub)),
              const SizedBox(height: 12),
              field('原密码', oldCtl),
              field('新密码', newCtl),
              field('确认新密码', againCtl),
              if (err != null)
                Text(err!,
                    style: TextStyle(fontSize: 12, color: R1Theme.danger)),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('取消')),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      onPressed: () {
                        final o = oldCtl.text,
                            n = newCtl.text,
                            a = againCtl.text;
                        if (o.length != 4 || n.length != 4 || a.length != 4) {
                          setSheet(() => err = '密码必须是 4 位数字');
                          return;
                        }
                        if (n != a) {
                          setSheet(() => err = '两次输入的新密码不一致');
                          return;
                        }
                        Navigator.pop(ctx, true);
                      },
                      child: const Text('确定'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      }),
    );
    if (ok != true || !mounted) return;
    final payload = <int>[
      ...info.sublist(0, 18),
      ...oldCtl.text.codeUnits,
      ...newCtl.text.codeUnits,
    ];
    try {
      await ble.ble.send(Op.legacyWl4, payload);
      if (mounted) R1Toast.show(context, '修改密码指令已发送');
    } catch (e) {
      if (mounted) R1Toast.show(context, '发送失败：$e', err: true);
    }
  }

  /// 官方「模块设置」页的分区顺序
  static const _quickSectionOrder = [
    '模块设置',
    '驾驶偏好',
    '灯光提醒',
    '座舱便利',
    '鸣笛联动',
    '门盖联动',
  ];

  List<SettingsField> _fieldsOf(String section) => A3Settings.fields
      .where((f) =>
          f.group == '快捷功能设置' &&
          f.section == section &&
          !f.labOnly &&
          !f.labToggle &&
          A3Settings.visibleInSettings(f, labOn: true, hwVer: _hwVer))
      .toList();

  /// 危险项开关状态（本地乐观值，硬件无回读）
  final Map<String, bool> _danger = {
    'drift': false,
    'front': false,
    'rear': false
  };

  /// 官方「驾驶偏好」卡尾：漂移模式 / 关闭前电机 / 关闭后电机
  /// 开启一律 P 挡前置 + 二次确认；关闭直接下发。
  List<Widget> _dangerRows() => [
        _dangerRow('drift', '漂移模式', '关闭 ESP 进入漂移模式，仅限封闭场地；开启前请挂入 P 挡',
            VehicleCmd.driftOn, VehicleCmd.driftOff),
        _dangerRow('front', '关闭前电机', '关闭前电机驱动；操作前请挂入 P 挡并确保车辆静止',
            VehicleCmd.offFrontMotor, VehicleCmd.onFrontMotor),
        _dangerRow('rear', '关闭后电机', '关闭后电机驱动；操作前请挂入 P 挡并确保车辆静止',
            VehicleCmd.offRearMotor, VehicleCmd.onRearMotor),
      ];

  Widget _dangerRow(
      String id, String name, String desc, int onCmd, int offCmd) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    style: TextStyle(
                        fontSize: 14,
                        color: R1Theme.main,
                        fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(desc, style: TextStyle(fontSize: 11, color: R1Theme.sub)),
              ],
            ),
          ),
          Switch(
            value: _danger[id] ?? false,
            activeTrackColor: R1Theme.swon,
            onChanged: (v) => _toggleDanger(id, name, v, onCmd, offCmd),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleDanger(
      String id, String name, bool on, int onCmd, int offCmd) async {
    if (!_canWrite) {
      _toast('未连接或参数未同步，暂不可操作', err: true);
      return;
    }
    if (on) {
      final gear = ble.ble.lastGauge?.gear ?? -1;
      if (gear != 1) {
        _toast('请先挂 P 挡再操作「$name」', err: true);
        return;
      }
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(name),
          content: const Text('该操作会影响车辆动力输出，请在安全环境下确认执行。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确认')),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => _danger[id] = on);
    try {
      await ble.ble.vehicleCtrl(on ? onCmd : offCmd);
      _toast('$name已${on ? '开启' : '关闭'}');
    } catch (_) {
      if (mounted) setState(() => _danger[id] = !on);
      _toast('下发失败，请重试', err: true);
    }
  }

  Widget _secCard(List<SettingsField> fs, {List<Widget> tail = const []}) =>
      Card(
        child: Column(
          children: [
            for (var i = 0; i < fs.length; i++) ...[
              if (i > 0) const Divider(height: 1, indent: 16, endIndent: 16),
              _fieldRow(fs[i]),
            ],
            for (final w in tail) ...[
              const Divider(height: 1, indent: 16, endIndent: 16),
              w,
            ],
          ],
        ),
      );

  /// 实验功能：实验室总开关 + 受控字段（安全带提醒 / 灯光实验）
  Widget _labCard() {
    final fs = A3Settings.fields
        .where((f) =>
            f.group == '快捷功能设置' &&
            f.labOnly &&
            A3Settings.visibleInSettings(f, labOn: true, hwVer: _hwVer))
        .toList();
    return Card(
      child: Column(
        children: [
          for (var i = 0; i < fs.length; i++) ...[
            if (i > 0) const Divider(height: 1, indent: 16, endIndent: 16),
            _fieldRow(fs[i]),
          ],
        ],
      ),
    );
  }

  /// 开关 / 下拉 通用行（对齐官方：switch 用 Switch；多值用 ▾ 选择器）
  ///
  /// 没有可用底帧（未连接 / 尚未收到 0xA0）时整行置灰只读——
  /// 官方 `advancedSettings` 同样用 `disabled` 锁住未连接时的控件。
  Widget _fieldRow(SettingsField f) {
    final cur = _values[f.id] ?? f.defaultValue;
    final enabled = _canWrite;
    return Opacity(
      opacity: enabled ? 1.0 : 0.55,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(f.name,
                      style: TextStyle(
                          fontSize: 14,
                          color: R1Theme.main,
                          fontWeight: FontWeight.w600)),
                  if (f.desc.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(f.desc,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: R1Theme.sub)),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            if (f.isSwitch)
              Switch(
                value: cur == f.swOn,
                onChanged: enabled
                    ? (v) => _writeField(f, v ? f.swOn : f.swOff)
                    : null,
              )
            else
              R1Pressable(
                onTap: enabled ? () => _pick(f) : null,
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
                        style: TextStyle(
                            fontSize: 12,
                            color: R1Theme.pri,
                            fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(width: 4),
                      Icon(Icons.arrow_drop_down, size: 16, color: R1Theme.pri),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ---- 公共区（tab 之外固定显示）----
}
