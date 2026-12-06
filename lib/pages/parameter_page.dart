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
import 'maintenance_page.dart';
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
  final Map<String, dynamic> _fsd = {};

  // ---- 实验室功能（官方 labToggle，纯本地）----
  bool _labOn = false;

  /// 防连点：整帧回写较慢，避免连续点击产生多帧乱序
  bool _writing = false;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _load();
    _loadFsd();
    _loadLab();
  }

  Future<void> _loadLab() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() => _labOn = p.getBool('lab_enabled') ?? false);
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    _scroll.dispose();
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
  Future<void> _loadFsd() async {
    const defaults = <String, dynamic>{
      'fsdMod': false, 'fsdChinaMode': false, 'fsdHwMode': 0,
      'fsdSuppressIsa': false, 'fsdSuppressNag': false, 'fsdSpeedOffset': 0,
      'fsdSpeedSrc': 0, 'fsdSpeedProf': 0,
    };
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      for (final e in defaults.entries) {
        _fsd[e.key] = prefs.get(e.key) ?? e.value;
      }
    });
  }

  Future<void> _saveFsd(String key, dynamic v) async {
    final prefs = await SharedPreferences.getInstance();
    if (v is bool) {
      await prefs.setBool(key, v);
    } else if (v is int) {
      await prefs.setInt(key, v);
    } else {
      await prefs.setString(key, v.toString());
    }
  }

  void _setFsd(String key, dynamic v) {
    setState(() => _fsd[key] = v);
    _saveFsd(key, v);
  }

  // ---- 动作 ----
  void _toast(String msg) { R1Toast.show(context, msg); }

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

  void _pickFsd(String id, List<(int, String)> options) {
    showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final (val, name) in options)
                    ListTile(
                      title: Text(name,
                          style: TextStyle(
                              fontSize: 14,
                              color: (_fsd[id] ?? 0) == val
                                  ? R1Theme.pri
                                  : R1Theme.main,
                              fontWeight: (_fsd[id] ?? 0) == val
                                  ? FontWeight.w700
                                  : FontWeight.w400)),
                      trailing: (_fsd[id] ?? 0) == val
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
    ).then((v) {
      if (v != null && mounted) _setFsd(id, v);
    });
  }

  // ---------- 构建 ----------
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
                if (_rxDiag.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(_rxDiag,
                        style: TextStyle(
                            fontSize: 11, color: R1Theme.sub)),
                  ),
                _section('模块设置'),
                _quickList(),
                _section('基础参数'),
                _basicList(),
                _section('AP辅助参数'),
                _apList(),
                ..._commonSections(),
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
          A3Settings.visibleInSettings(f, labOn: _labOn, hwVer: _hwVer) &&
          !f.labToggle && // 实验室功能单独一行，不混在字段里
          f.id != 'beep' &&
          f.id != 'led') // beep/led 归基础参数 tab
      .toList();

  List<SettingsField> get _apFields => A3Settings.fields
      .where((f) =>
          f.group == 'AP辅助参数设置' &&
          A3Settings.visibleInSettings(f, labOn: _labOn, hwVer: _hwVer))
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

    void go(Widget page) => Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => page));

    return Card(
      margin: const EdgeInsets.only(top: 8, bottom: 4),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          children: [
            item(Icons.keyboard_alt_outlined, '蓝牙按钮配对',
                () => go(const BleBtnPage())),
            item(Icons.bluetooth_connected, '蓝牙按钮',
                () => go(const BleHostPage())),
            item(Icons.lightbulb_outline, '氛围灯', () => go(const RgbPage())),
            item(Icons.handyman_outlined, '维护模式',
                () => go(const MaintenancePage())),
            item(Icons.power_settings_new, '重启模块', _rebootModule),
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
                        final o = oldCtl.text, n = newCtl.text, a = againCtl.text;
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

  Widget _quickList() => Card(
        child: Column(
          children: [
            for (var i = 0; i < _quickFields.length; i++) ...[
              if (i > 0) const Divider(height: 1, indent: 16, endIndent: 16),
              _fieldRow(_quickFields[i]),
            ],
            const Divider(height: 1, indent: 16, endIndent: 16),
            _labRow(),
          ],
        ),
      );

  /// 实验室功能总开关（官方 labToggle：纯本地，不写 0xA3）
  Widget _labRow() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('实验室功能',
                    style: TextStyle(
                        fontSize: 14,
                        color: R1Theme.main,
                        fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text('开启后显示测试中的受控配置（仅本机）',
                    style: TextStyle(fontSize: 11, color: R1Theme.sub)),
              ],
            ),
          ),
          Switch(
            value: _labOn,
            activeTrackColor: R1Theme.swon,
            onChanged: (v) async {
              final p = await SharedPreferences.getInstance();
              await p.setBool('lab_enabled', v);
              if (!mounted) return;
              setState(() => _labOn = v);
            },
          ),
        ],
      ),
    );
  }

  Widget _apList() => Card(
        child: Column(
          children: [
            for (var i = 0; i < _apFields.length; i++) ...[
              if (i > 0) const Divider(height: 1, indent: 16, endIndent: 16),
              _fieldRow(_apFields[i]),
            ],
          ],
        ),
      );

  Widget _basicList() => Card(
        child: Column(
          children: [
            for (var i = 0; i < 2; i++) ...[
              if (i > 0) const Divider(height: 1, indent: 16, endIndent: 16),
              _fieldRow(A3Settings.fields.firstWhere((f) =>
                  f.id == (i == 0 ? 'beep' : 'led'))),
            ],
          ],
        ),
      );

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
                          style: TextStyle(
                              fontSize: 11, color: R1Theme.sub)),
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
                      Icon(Icons.arrow_drop_down,
                          size: 16, color: R1Theme.pri),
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
  List<Widget> _commonSections() => [
        const R1Section('EAP 设置'),
        Card(
          child: Column(
            children: [
              _fieldRow(A3Settings.fields
                  .firstWhere((f) => f.id == 'fsd')),
            ],
          ),
        ),
        const R1Section('FSD 设置（需固件支持）'),
        _fsdCard(),
      ];

  Widget _fsdCard() {
    const hwMode = <(int, String)>[
      (0, '自动检测'), (1, 'HW3'), (2, 'HW4'), (3, '旧版'),
    ];
    const speedSrc = <(int, String)>[
      (0, '跟随拨杆'), (1, '自动限速'),
    ];
    const speedProf = <(int, String)>[
      (0, '标准'), (1, '柔和'), (2, '激进'),
    ];
    return Card(
      child: Column(
        children: [
          _fsdSwitch('fsdMod', 'FSD 改装', '开启 FSD 改装功能'),
          _fsdSwitch('fsdChinaMode', '中国模式', '国行车型专属适配 (CN)'),
          _fsdSelect('fsdHwMode', '硬件模式', '按车型硬件自动匹配', hwMode),
          _fsdSwitch('fsdSuppressIsa', '抑制 ISA 提示音', 'HW4 车型关闭强制提示音'),
          _fsdSwitch('fsdSuppressNag', '抑制转向提醒', '关闭方向盘手持提醒'),
          _fsdNumber('fsdSpeedOffset', '速度偏移', 'FSD 巡航速度偏移量（-20 ~ +30 km/h）'),
          _fsdSelect('fsdSpeedSrc', '速度来源', 'FSD 巡航速度的来源方式', speedSrc),
          _fsdSelect('fsdSpeedProf', '速度档位', 'FSD 巡航速度风格', speedProf),
        ],
      ),
    );
  }

  Widget _fsdSwitch(String id, String name, String desc) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    style:  TextStyle(
                        fontSize: 14,
                        color: R1Theme.main,
                        fontWeight: FontWeight.w600)),
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(desc,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                           TextStyle(fontSize: 11, color: R1Theme.sub)),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Switch(
            value: _fsd[id] == true,
            onChanged: (v) => _setFsd(id, v),
          ),
        ],
      ),
    );
  }

  Widget _fsdSelect(
      String id, String name, String desc, List<(int, String)> options) {
    final cur = (_fsd[id] ?? 0) as int;
    final label = options.any((o) => o.$1 == cur)
        ? options.firstWhere((o) => o.$1 == cur).$2
        : options.first.$2;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    style:  TextStyle(
                        fontSize: 14,
                        color: R1Theme.main,
                        fontWeight: FontWeight.w600)),
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(desc,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                           TextStyle(fontSize: 11, color: R1Theme.sub)),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          R1Pressable(
            onTap: () => _pickFsd(id, options),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: R1Theme.cardSoft,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: R1Theme.line),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(label,
                      style:  TextStyle(
                          fontSize: 12,
                          color: R1Theme.pri,
                          fontWeight: FontWeight.w600)),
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

  Widget _fsdNumber(String id, String name, String desc) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    style:  TextStyle(
                        fontSize: 14,
                        color: R1Theme.main,
                        fontWeight: FontWeight.w600)),
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(desc,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                           TextStyle(fontSize: 11, color: R1Theme.sub)),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: 96,
            child: TextField(
              keyboardType: TextInputType.number,
              controller: TextEditingController(text: '${_fsd[id] ?? 0}'),
              textAlign: TextAlign.center,
              style:  TextStyle(fontSize: 13, color: R1Theme.main),
              decoration: InputDecoration(
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                suffixText: 'km/h',
                suffixStyle:
                     TextStyle(fontSize: 10, color: R1Theme.sub),
              ),
              onSubmitted: (v) {
                final n = int.tryParse(v.trim());
                if (n == null) {
                  _toast('请输入数字');
                  return;
                }
                _setFsd(id, n.clamp(-20, 30));
              },
            ),
          ),
        ],
      ),
    );
  }
}
