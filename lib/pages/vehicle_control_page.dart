import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../core/proto/opcodes.dart';
import '../core/proto/settings.dart';
import '../core/theme.dart';

/// 车辆控制全屏子页（首页「车辆控制」入口；官方 vehicle 页结构）：
/// 灯光喇叭（开关组）/ 电池充电 / 上锁解锁 / 电机 / 漂移 / 座椅按摩。
class VehicleControlPage extends StatefulWidget {
  const VehicleControlPage({super.key});

  @override
  State<VehicleControlPage> createState() => _VehicleControlPageState();
}

class _VehicleControlPageState extends State<VehicleControlPage> {
  final Map<String, bool> _sw = {};
  int _wheelSide = 0; // 0=左 1=右
  String _nameD = '主驾座椅';
  String _nameP = '副驾座椅';
  Uint8List? _paramBuf;

  /// 座椅卡改名态：0=主驾 1=副驾 -1=都不在
  int _renameSeat = -1;
  final Map<int, String> _memNames = {}; // 记忆按钮本地显示名（cmd → 名称）
  final Map<int, TextEditingController> _memCtrls = {};
  TextEditingController? _titleCtrl;
  int _lastMemoryLongPress = 0;
  static const _memNameKey = 'seatMemNames';

  StreamSubscription? _rxSub;

  @override
  void initState() {
    super.initState();
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    _loadNames();
    final cached = ble.ble.configBytes;
    if (cached != null) _paramBuf = cached;
    if (ble.ble.isConnected) unawaited(ble.ble.queryInfo());
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length >= 60) {
      if (mounted) setState(() => _paramBuf = Uint8List.fromList(f.data));
    }
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    super.dispose();
  }

  Future<void> _loadNames() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    final raw = p.getString(_memNameKey);
    setState(() {
      _nameD = p.getString('seatNameD') ?? '主驾座椅';
      _nameP = p.getString('seatNameP') ?? '副驾座椅';
      if (raw != null && raw.isNotEmpty) {
        try {
          final m = jsonDecode(raw) as Map<String, dynamic>;
          m.forEach((k, v) => _memNames[int.parse(k)] = '$v');
        } catch (_) {}
      }
    });
  }

  /// 铅笔改名：不再弹窗，直接把标题和记忆按钮变成可编辑状态
  void _toggleRenameSeat(bool driver) {
    setState(() {
      final target = driver ? 0 : 1;
      final on = _renameSeat != target;
      _renameSeat = on ? target : -1;
      if (on) {
        _titleCtrl?.dispose();
        _titleCtrl = TextEditingController(text: driver ? _nameD : _nameP);
      }
    });
  }

  Future<void> _saveSeatTitle(bool driver, String v) async {
    final name = v.trim();
    if (name.isEmpty) return;
    final p = await SharedPreferences.getInstance();
    await p.setString(driver ? 'seatNameD' : 'seatNameP', name);
    if (!mounted) return;
    setState(() {
      if (driver) {
        _nameD = name;
      } else {
        _nameP = name;
      }
    });
  }

  String _memLabel(int cmd, String fallback) => _memNames[cmd] ?? fallback;

  TextEditingController _memCtrl(int cmd, String fallback) {
    final c = _memCtrls.putIfAbsent(
        cmd, () => TextEditingController(text: _memLabel(cmd, fallback)));
    return c;
  }

  Future<void> _saveMemName(int cmd, String v) async {
    final name = v.trim();
    setState(() {
      if (name.isEmpty) {
        _memNames.remove(cmd);
      } else {
        _memNames[cmd] = name;
      }
    });
    final p = await SharedPreferences.getInstance();
    await p.setString(
        _memNameKey, jsonEncode(_memNames.map((k, v) => MapEntry('$k', v))));
  }

  Future<void> _sendFun(int code, String label) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    try {
      await ble.ble.send(Op.execFun, [code]);
      _toast('$label 已发送');
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  /// 危险动作：关闭前/后电机、开/关漂移 → 必须 P 挡 + 二次确认
  Future<bool> _dangerGuard(int cmd, String label) async {
    const danger = {
      VehicleCmd.offFrontMotor,
      VehicleCmd.offRearMotor,
      VehicleCmd.driftOn,
      VehicleCmd.driftOff,
    };
    if (!danger.contains(cmd)) return true;
    final gear = ble.ble.lastGauge?.gear ?? -1;
    if (gear != 1) {
      _toast('请先挂 P 挡再操作「$label」', err: true);
      return false;
    }
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(label),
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
    return ok == true;
  }

  Future<void> _sendVehicle(int cmd, String label) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    if (!await _dangerGuard(cmd, label)) return;
    if (!mounted) return;
    try {
      await ble.ble.vehicleCtrl(cmd);
      _toast('$label 已发送');
    } catch (_) {}
  }

  void _toggle(String id, String label, int onCode, int offCode) {
    final on = !(_sw[id] ?? false);
    _sw[id] = on;
    setState(() {});
    _sendFun(on ? onCode : offCode, label);
  }

  void _toast(String msg, {bool err = false}) =>
      R1Toast.show(context, msg, err: err);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(title: const Text('车辆控制')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
          children: [
            // 官方 vehicleControl 页结构：车身控制 → 座椅与记忆 → 座舱便利 → 模拟滚轮
            _bodyCard(),
            const R1Section('座椅与记忆'),
            _seatSection(),
            const R1Section('座舱便利'),
            _cabinCard(),
            const R1Section('模拟滚轮'),
            _wheelCard(),
          ],
        ),
      ),
    );
  }

  /// 开关组卡（本地状态 + 开/关码）
  Widget _swCard(List<(String, int, int)> items) {
    return Card(
      child: Column(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const Divider(height: 1, indent: 16, endIndent: 16),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(items[i].$1,
                        style: TextStyle(
                            fontSize: 14,
                            color: R1Theme.main,
                            fontWeight: FontWeight.w600)),
                  ),
                  Switch(
                    value: _sw[items[i].$1] ?? false,
                    onChanged: (v) => _toggle(
                        items[i].$1, items[i].$1, items[i].$2, items[i].$3),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 按钮组卡（点按即发；viaVehicle=true 走 0xA7 车辆控制）
  Widget _btnCard(List<(String, int)> items, {bool viaVehicle = false}) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              Expanded(
                child: R1Pressable(
                  onTap: () => viaVehicle
                      ? _sendVehicle(items[i].$2, items[i].$1)
                      : _sendFun(items[i].$2, items[i].$1),
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 11),
                    decoration: BoxDecoration(
                      color: R1Theme.cardSoft,
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(color: R1Theme.line2),
                    ),
                    child: Center(
                      child: Text(items[i].$1,
                          style: TextStyle(
                              fontSize: 12,
                              color: R1Theme.main,
                              fontWeight: FontWeight.w600)),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---- 座椅调节（按住发送，松开停止）----
  Widget _seatCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                    child: Center(
                        child: Text('主驾',
                            style: TextStyle(
                                fontSize: 12,
                                color: R1Theme.sub,
                                fontWeight: FontWeight.w600)))),
                Expanded(
                    child: Center(
                        child: Text('副驾',
                            style: TextStyle(
                                fontSize: 12,
                                color: R1Theme.sub,
                                fontWeight: FontWeight.w600)))),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _seatPad(const [
                    (VehicleCmd.seatFrontDriver, '前移'),
                    (VehicleCmd.seatRearDriver, '后移'),
                    (VehicleCmd.seatFrontDriver + 2, '靠背前'),
                    (VehicleCmd.seatRearDriver + 2, '靠背后'),
                  ]),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _seatPad(const [
                    (VehicleCmd.seatFrontPassenger, '前移'),
                    (VehicleCmd.seatRearPassenger, '后移'),
                    (VehicleCmd.seatFrontPassenger + 2, '靠背前'),
                    (VehicleCmd.seatRearPassenger + 2, '靠背后'),
                  ]),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _seatPad(List<(int, String)> cmds) {
    return GridView.count(
      crossAxisCount: 2,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 6,
      crossAxisSpacing: 6,
      childAspectRatio: 2.4,
      children: [
        for (final (cmd, label) in cmds)
          _HoldPad(
            cmd: cmd,
            label: label,
            onSend: (c) => _sendVehicle(c, label),
            onStop: () => _sendVehicle(VehicleCmd.seatStop, '座椅停止'),
          ),
      ],
    );
  }

  // ---- 座椅记忆 ----
  Widget _memoryCard() {
    // 主驾 52/54/56 = 记忆1-3，女王 60、露营 58（官方 driverMemory）
    const driver = <(int, String)>[
      (VehicleCmd.memoryDriver1, '记忆1'),
      (VehicleCmd.memoryDriver2, '记忆2'),
      (VehicleCmd.memoryDriver3, '记忆3'),
      (VehicleCmd.memoryDriverQueen, '女王模式'),
      (VehicleCmd.memoryDriverCamp, '露营模式'),
    ];
    // 副驾 62/64/66 = 记忆1-3，**女王 70、露营 68**（官方 passengerMemory，勿颠倒）
    const passenger = <(int, String)>[
      (VehicleCmd.memoryPassenger1, '记忆1'),
      (VehicleCmd.memoryPassenger2, '记忆2'),
      (VehicleCmd.memoryPassenger3, '记忆3'),
      (VehicleCmd.memoryPassengerQueen, '女王模式'),
      (VehicleCmd.memoryPassengerCamp, '露营模式'),
    ];
    Widget col(List<(int, String)> items) => GridView.count(
          crossAxisCount: 3,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 6,
          crossAxisSpacing: 6,
          childAspectRatio: 2.3,
          children: [
            for (final (cmd, label) in items)
              R1Pressable(
                onTap: () => _sendVehicle(cmd, '恢复$label'),
                // 官方 sendSeatMemory：长按 = 保存（发送 a+1，先确认）
                onLongPress: () => _saveMemory(cmd, label),
                child: Container(
                  decoration: BoxDecoration(
                    color: R1Theme.cardSoft,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: R1Theme.line2),
                  ),
                  child: Center(
                    child: Text(label,
                        style: TextStyle(
                            fontSize: 11,
                            color: R1Theme.main,
                            fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
          ],
        );
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                    child: Center(
                        child: Text('主驾',
                            style: TextStyle(
                                fontSize: 12,
                                color: R1Theme.sub,
                                fontWeight: FontWeight.w600)))),
                Expanded(
                    child: Center(
                        child: Text('副驾',
                            style: TextStyle(
                                fontSize: 12,
                                color: R1Theme.sub,
                                fontWeight: FontWeight.w600)))),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: col(driver)),
                const SizedBox(width: 10),
                Expanded(child: col(passenger)),
              ],
            ),
            const SizedBox(height: 6),
            Text('点击 = 恢复该位置，长按 = 保存当前位置',
                style: TextStyle(fontSize: 11, color: R1Theme.sub)),
          ],
        ),
      ),
    );
  }

  /// 长按保存座椅位置：官方发「恢复码 + 1」
  Future<void> _saveMemory(int cmd, String label) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    _lastMemoryLongPress = DateTime.now().millisecondsSinceEpoch;
    // 官方 sendSeatMemory：长按弹「确定保存X？」，确认后发 a+1
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('确定保存$label？'),
        content: const Text('把当前座椅位置保存到这个记忆位'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确定')),
        ],
      ),
    );
    if (ok == true) await _sendVehicle(cmd + 1, '保存$label');
  }

  // ---- 车门 / 前备箱 / 后备箱 ----
  Widget _doorCard() {
    // 四门走 0xA7 车辆控制码；前备箱/后备箱是 0xBB 功能码（官方 functionOptions 40/41）
    const doors = <(int, String)>[
      (VehicleCmd.doorFrontLeft, '左前门'),
      (VehicleCmd.doorFrontRight, '右前门'),
      (VehicleCmd.doorRearLeft, '左后门'),
      (VehicleCmd.doorRearRight, '右后门'),
      (FunCmd.frunkToggle, '前备箱'),
      (FunCmd.trunkToggle, '后备箱'),
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            for (var i = 0; i < doors.length; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              Expanded(
                child: R1Pressable(
                  // 门码 <4 走 0xA7 车辆控制；前备箱/后备箱走 0xBB 功能码
                  onTap: () => doors[i].$1 < 4
                      ? _sendVehicle(doors[i].$1, doors[i].$2)
                      : _sendFun(doors[i].$1, doors[i].$2),
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 11),
                    decoration: BoxDecoration(
                      color: R1Theme.cardSoft,
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(color: R1Theme.line2),
                    ),
                    child: Center(
                      child: Text(doors[i].$2,
                          style: TextStyle(
                              fontSize: 12,
                              color: R1Theme.main,
                              fontWeight: FontWeight.w600)),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---- 模拟滚轮（官方 WHEEL_ACTIONS：走 0xBB 功能码，不是 0xA2 按键事件）----

  /// 顺序固定：0=中键 1=上 2=下 3=左 4=右
  static const List<(int, String)> _wheelLeftKeys = [
    (FunCmd.wheelLeftCenter, '播放/暂停'),
    (FunCmd.wheelLeftUp, '音量+1'),
    (FunCmd.wheelLeftDown, '音量-1'),
    (FunCmd.wheelLeftLeft, '上一曲'),
    (FunCmd.wheelLeftRight, '下一曲'),
  ];

  static const List<(int, String)> _wheelRightKeys = [
    (FunCmd.wheelRightCenter, '最高限速'),
    (FunCmd.wheelRightUp, '车速+1'),
    (FunCmd.wheelRightDown, '车速-1'),
    (FunCmd.wheelRightLeft, '车距+1'),
    (FunCmd.wheelRightRight, '车距-1'),
  ];

  Future<void> _sendWheel(int code, String label) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    try {
      await ble.ble.execFun(code);
    } catch (_) {}
  }

  // ---------------- 车身控制（官方 body-car 热区图） ----------------

  /// 车身热区：500×270 设计稿等比缩放到卡片宽度
  Widget _bodyCard() {
    Widget part({
      required String label,
      required int code,
      double? left,
      double? top,
      double? width,
      double? height,
      BorderRadius? radius,
      bool big = false,
    }) {
      return Positioned(
        left: left,
        top: top,
        width: width,
        height: height,
        child: R1Pressable(
          onTap: () => _sendVehicle(code, label),
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: R1Theme.card.withValues(alpha: .92),
              borderRadius: radius ?? BorderRadius.circular(10),
              border: Border.all(color: R1Theme.line2),
              boxShadow: [
                BoxShadow(
                    color: const Color(0xFF0F172A).withValues(alpha: .06),
                    blurRadius: 6,
                    offset: const Offset(0, 2)),
              ],
            ),
            child: Text(label,
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: big ? 12.5 : 11.5,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
          ),
        ),
      );
    }

    Widget lockBtn(String label, int code, {required bool unlock}) {
      return R1Pressable(
        onTap: () => _sendVehicle(code, label),
        child: Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: unlock
                ? R1Theme.pri.withValues(alpha: .12)
                : R1Theme.card.withValues(alpha: .92),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: unlock ? R1Theme.pri : R1Theme.line2),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(unlock ? Icons.lock_open : Icons.lock,
                  size: 18, color: unlock ? R1Theme.pri : R1Theme.sub),
              const SizedBox(height: 2),
              Text(unlock ? '解锁' : '锁定',
                  style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                      color: unlock ? R1Theme.pri : R1Theme.sub)),
            ],
          ),
        ),
      );
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 10, 10, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('车身控制',
                style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: R1Theme.main)),
            const SizedBox(height: 2),
            Text('点击车身部位切换开合 · 中控锁支持解锁/锁定',
                style: TextStyle(fontSize: 10.5, color: R1Theme.sub)),
            const SizedBox(height: 6),
            Center(
              child: SizedBox(
                width: 300,
                height: 430,
                child: Stack(
                  children: [
                    // 车身底座（车头朝上：上圆角大 = 车头）
                    Positioned(
                      left: 42,
                      top: 14,
                      width: 216,
                      height: 402,
                      child: Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: R1Theme.isDark
                                ? const [Color(0xFF0B1B2E), Color(0xFF132A44)]
                                : const [Color(0xFFF7FBFF), Color(0xFFD8E4F3)],
                          ),
                          borderRadius: const BorderRadius.only(
                            topLeft: Radius.circular(60),
                            topRight: Radius.circular(60),
                            bottomLeft: Radius.circular(42),
                            bottomRight: Radius.circular(42),
                          ),
                          border: Border.all(
                              color: const Color(0xFF38BDF8)
                                  .withValues(alpha: .55),
                              width: 2),
                        ),
                      ),
                    ),
                    // 座舱（浅色内圈）
                    Positioned(
                      left: 86,
                      top: 108,
                      width: 128,
                      height: 244,
                      child: Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: R1Theme.isDark
                                ? const [Color(0xFF0F2238), Color(0xFF1A3552)]
                                : const [Color(0xFFE2ECF8), Color(0xFFCFE0F2)],
                          ),
                          borderRadius: BorderRadius.circular(46),
                          border: Border.all(
                              color: const Color(0xFF38BDF8)
                                  .withValues(alpha: .4)),
                        ),
                      ),
                    ),
                    // 前备箱（车头）
                    part(
                        label: '前备箱',
                        code: 8,
                        left: 86,
                        top: 30,
                        width: 128,
                        height: 70,
                        radius: const BorderRadius.only(
                          topLeft: Radius.circular(26),
                          topRight: Radius.circular(26),
                          bottomLeft: Radius.circular(10),
                          bottomRight: Radius.circular(10),
                        )),
                    // 后备箱（车尾）
                    part(
                        label: '后备箱',
                        code: 9,
                        left: 86,
                        top: 334,
                        width: 128,
                        height: 66,
                        radius: const BorderRadius.only(
                          topLeft: Radius.circular(10),
                          topRight: Radius.circular(10),
                          bottomLeft: Radius.circular(26),
                          bottomRight: Radius.circular(26),
                        )),
                    // 左侧两门
                    part(
                        label: '左前门',
                        code: VehicleCmd.doorFrontLeft,
                        left: 38,
                        top: 126,
                        width: 56,
                        height: 80,
                        big: true),
                    part(
                        label: '左后门',
                        code: VehicleCmd.doorRearLeft,
                        left: 38,
                        top: 216,
                        width: 56,
                        height: 80,
                        big: true),
                    // 右侧两门
                    part(
                        label: '右前门',
                        code: VehicleCmd.doorFrontRight,
                        left: 206,
                        top: 126,
                        width: 56,
                        height: 80,
                        big: true),
                    part(
                        label: '右后门',
                        code: VehicleCmd.doorRearRight,
                        left: 206,
                        top: 216,
                        width: 56,
                        height: 80,
                        big: true),
                    // 后视镜（官方 11 左 / 12 右）
                    part(
                        label: '后视镜',
                        code: 11,
                        left: 30,
                        top: 92,
                        width: 44,
                        height: 26,
                        radius: BorderRadius.circular(8)),
                    part(
                        label: '后视镜',
                        code: 12,
                        left: 226,
                        top: 92,
                        width: 44,
                        height: 26,
                        radius: BorderRadius.circular(8)),
                    Positioned(
                        left: 88,
                        top: 186,
                        child: lockBtn('解锁', VehicleCmd.unlock, unlock: true)),
                    Positioned(
                        left: 152,
                        top: 186,
                        child: lockBtn('锁定', VehicleCmd.lock, unlock: false)),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------- 座椅与记忆（主驾/副驾两卡） ----------------

  Widget _seatSection() => Column(
        children: [
          _seatCardNew(true),
          const SizedBox(height: 12),
          _seatCardNew(false),
        ],
      );

  Widget _seatCardNew(bool driver) {
    final name = driver ? _nameD : _nameP;
    final renaming = _renameSeat == (driver ? 0 : 1);
    final massKey = driver ? 'massageD' : 'massageP';
    final dirs = driver
        ? const [
            (VehicleCmd.seatFrontDriver, '前移'),
            (VehicleCmd.seatRearDriver, '后移'),
            (VehicleCmd.seatFrontDriver + 2, '靠背前'),
            (VehicleCmd.seatRearDriver + 2, '靠背后'),
          ]
        : const [
            (VehicleCmd.seatFrontPassenger, '前移'),
            (VehicleCmd.seatRearPassenger, '后移'),
            (VehicleCmd.seatFrontPassenger + 2, '靠背前'),
            (VehicleCmd.seatRearPassenger + 2, '靠背后'),
          ];
    final mems = driver
        ? const [
            (VehicleCmd.memoryDriver1, '记忆1'),
            (VehicleCmd.memoryDriver2, '记忆2'),
            (VehicleCmd.memoryDriver3, '记忆3'),
            (VehicleCmd.memoryDriverQueen, '女王'),
            (VehicleCmd.memoryDriverCamp, '露营'),
          ]
        : const [
            (VehicleCmd.memoryPassenger1, '记忆1'),
            (VehicleCmd.memoryPassenger2, '记忆2'),
            (VehicleCmd.memoryPassenger3, '记忆3'),
            (VehicleCmd.memoryPassengerQueen, '女王'),
            (VehicleCmd.memoryPassengerCamp, '露营'),
          ];
    final massageOn = _sw[massKey] ?? false;

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (renaming)
                  SizedBox(
                    width: 132,
                    height: 30,
                    child: TextField(
                      controller: _titleCtrl,
                      autofocus: false,
                      maxLines: 1,
                      textInputAction: TextInputAction.done,
                      style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          color: R1Theme.main),
                      decoration: InputDecoration(
                        isDense: true,
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                        filled: true,
                        fillColor: R1Theme.cardSoft,
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                            borderSide: BorderSide(color: R1Theme.pri)),
                        enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                            borderSide: BorderSide(color: R1Theme.pri)),
                      ),
                      onSubmitted: (v) => _saveSeatTitle(driver, v),
                    ),
                  )
                else
                  Text(name,
                      style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          color: R1Theme.main)),
                const SizedBox(width: 6),
                R1Pressable(
                  onTap: () => _toggleRenameSeat(driver),
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                        color:
                            renaming ? R1Theme.pri.withValues(alpha: .18) : R1Theme.cardSoft,
                        borderRadius: BorderRadius.circular(8)),
                    child: Icon(renaming ? Icons.check : Icons.edit_outlined,
                        size: 15, color: R1Theme.pri),
                  ),
                ),
                const Spacer(),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(driver ? '主驾按摩' : '副驾按摩',
                        style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: R1Theme.pri)),
                    SizedBox(
                      height: 30,
                      child: FittedBox(
                        fit: BoxFit.contain,
                        child: Switch(
                          value: massageOn,
                          onChanged: (_) => _toggle(
                              massKey,
                              driver ? '主驾按摩' : '副驾按摩',
                              driver
                                  ? VehicleCmd.massageDriverOn
                                  : VehicleCmd.massagePassengerOn,
                              driver
                                  ? VehicleCmd.massageDriverOff
                                  : VehicleCmd.massagePassengerOff),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
            Text(driver ? '点按记忆恢复，长按保存' : '含副驾按摩与记忆控制',
                style: TextStyle(fontSize: 11.5, color: R1Theme.sub)),
            const SizedBox(height: 10),
            Row(
              children: [
                for (var i = 0; i < dirs.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  Expanded(
                    child: _HoldPad(
                      cmd: dirs[i].$1,
                      label: dirs[i].$2,
                      onSend: (c) => _sendVehicle(c, dirs[i].$2),
                      onStop: () =>
                          _sendVehicle(VehicleCmd.seatStop, '座椅停止'),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                for (var i = 0; i < mems.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: Container(
                        decoration: BoxDecoration(
                          color: R1Theme.cardSoft,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                              color: renaming ? R1Theme.pri : R1Theme.line2),
                        ),
                        child: renaming
                            ? Center(
                                child: TextField(
                                  controller:
                                      _memCtrl(mems[i].$1, mems[i].$2),
                                  textAlign: TextAlign.center,
                                  textAlignVertical: TextAlignVertical.center,
                                  maxLines: 1,
                                  strutStyle: const StrutStyle(
                                      height: 1.0, forceStrutHeight: true),
                                  textInputAction: TextInputAction.done,
                                  style: TextStyle(
                                      fontSize: 11,
                                      height: 1.0,
                                      fontWeight: FontWeight.w600,
                                      color: R1Theme.main),
                                  decoration: const InputDecoration(
                                      isDense: true,
                                      contentPadding: EdgeInsets.zero,
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      disabledBorder: InputBorder.none,
                                      isCollapsed: true),
                                  onSubmitted: (v) =>
                                      _saveMemName(mems[i].$1, v),
                                  onTapOutside: (_) =>
                                      _saveMemName(mems[i].$1,
                                          _memCtrl(mems[i].$1, mems[i].$2).text),
                                ),
                              )
                            : R1Pressable(
                                onTap: () => _restoreMemory(
                                    mems[i].$1, _memLabel(mems[i].$1, mems[i].$2)),
                                onLongPress: () => _saveMemory(
                                    mems[i].$1, _memLabel(mems[i].$1, mems[i].$2)),
                                child: Center(
                                  child: Text(
                                    _memLabel(mems[i].$1, mems[i].$2),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: R1Theme.main),
                                  ),
                                ),
                              ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 官方 sendSeatMemory：点按弹「确定恢复X？」，确认后才发。
  Future<void> _restoreMemory(int cmd, String label) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    // 长按刚结束（650ms 内）时松手触发的点按要吞掉，否则保存后又弹恢复
    if (DateTime.now().millisecondsSinceEpoch - _lastMemoryLongPress < 650) {
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('确定恢复$label？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确定')),
        ],
      ),
    );
    if (ok == true) await _sendVehicle(cmd, '恢复$label');
  }

  // ---------------- 座舱便利 ----------------

  Widget _cabinCard() {
    Widget row(SettingsField f) {
      final v = _paramBuf == null
          ? f.defaultValue
          : A3Settings.decodeField(_paramBuf!, f);
      return Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(f.name,
                style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: R1Theme.main)),
            const SizedBox(height: 2),
            Text(f.desc, style: TextStyle(fontSize: 11, color: R1Theme.sub)),
            const SizedBox(height: 8),
            // 等宽网格：≤3 项一行均分，4 项两列两行均分（旧 Wrap 会排成 3+1，
            // 末行只剩一个短按钮、右端留白，视觉上是歪的）
            Builder(builder: (_) {
              final n = f.options.length;
              final cols = n <= 3 ? n : 2;
              final rows = (n + cols - 1) ~/ cols;
              Widget cell(int i) {
                final (val, name) = f.options[i];
                final on = v == val;
                return R1Pressable(
                  onTap: () => _setParam(f, val),
                  child: Container(
                    height: 34,
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    decoration: BoxDecoration(
                      color: on
                          ? R1Theme.pri.withValues(alpha: .14)
                          : Colors.transparent,
                      border:
                          Border.all(color: on ? R1Theme.pri : R1Theme.line),
                      borderRadius: BorderRadius.circular(17),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(name,
                          maxLines: 1,
                          style: TextStyle(
                              fontSize: 11.5,
                              fontWeight:
                                  on ? FontWeight.w700 : FontWeight.w400,
                              color: on ? R1Theme.pri : R1Theme.main)),
                    ),
                  ),
                );
              }

              return Column(
                children: [
                  for (var r = 0; r < rows; r++) ...[
                    if (r > 0) const SizedBox(height: 6),
                    Row(
                      children: [
                        for (var c = 0; c < cols; c++) ...[
                          if (c > 0) const SizedBox(width: 6),
                          Expanded(
                            child: (r * cols + c) < n
                                ? cell(r * cols + c)
                                : const SizedBox(height: 34),
                          ),
                        ],
                      ],
                    ),
                  ],
                ],
              );
            }),
          ],
        ),
      );
    }

    final fields = A3Settings.fields.where((f) => f.section == '座舱便利').toList();
    return Card(
      child: Column(
        children: [
          for (var i = 0; i < fields.length; i++) ...[
            if (i > 0)
              Divider(
                  height: 1, indent: 14, endIndent: 14, color: R1Theme.line),
            row(fields[i]),
          ],
        ],
      ),
    );
  }

  Future<void> _setParam(SettingsField f, int val) async {
    final base = _paramBuf ?? ble.ble.configBytes;
    if (!ble.ble.isConnected || base == null) {
      _toast('先连接模块读取参数', err: true);
      return;
    }
    try {
      final out = A3Settings.merge(base, {f.id: val});
      await ble.ble.writeParams(out);
      if (!mounted) return;
      setState(() => _paramBuf = out);
      _toast('「${f.name}」已设置');
    } catch (e) {
      _toast('发送失败：$e', err: true);
    }
  }

  // ---------------- 模拟滚轮 ----------------

  Widget _wheelCard() {
    final keys = _wheelSide == 0 ? _wheelLeftKeys : _wheelRightKeys;
    Widget key(String label, int code, {bool center = false}) => R1Pressable(
          onTap: () => _sendWheel(code, label),
          child: Container(
            width: center ? 62 : 60,
            height: center ? 62 : 50,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: R1Theme.card,
              borderRadius: BorderRadius.circular(center ? 31 : 12),
              border: Border.all(color: R1Theme.line2),
              boxShadow: [
                BoxShadow(
                    color: const Color(0xFF0F172A).withValues(alpha: .06),
                    blurRadius: 8,
                    offset: const Offset(0, 2)),
              ],
            ),
            child: Text(label,
                style: TextStyle(
                    fontSize: center ? 13 : 12,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
          ),
        );

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 16),
        child: Column(
          children: [
            Row(
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('模拟滚轮',
                        style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: R1Theme.main)),
                    const SizedBox(height: 3),
                    Text('当前操作 · ${_wheelSide == 0 ? '左滚轮' : '右滚轮'}',
                        style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                  ],
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: const Color(0xFF3F4759),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Row(
                    children: [
                      for (var i = 0; i < 2; i++)
                        R1Pressable(
                          onTap: () => setState(() => _wheelSide = i),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 7),
                            decoration: BoxDecoration(
                              color: _wheelSide == i
                                  ? const Color(0xFF22D3EE)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(9),
                            ),
                            child: Text(i == 0 ? '左滚轮' : '右滚轮',
                                style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: _wheelSide == i
                                        ? const Color(0xFF062A33)
                                        : Colors.white70)),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Center(
              child: Container(
                width: 232,
                height: 232,
                decoration: BoxDecoration(
                  color: R1Theme.isDark
                      ? const Color(0xFF0A1828)
                      : const Color(0xFFEAF4FB),
                  shape: BoxShape.circle,
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Align(
                        alignment: const Alignment(0, -0.66),
                        child: key(keys[1].$2, keys[1].$1)),
                    Align(
                        alignment: const Alignment(0, 0.66),
                        child: key(keys[2].$2, keys[2].$1)),
                    Align(
                        alignment: const Alignment(-0.66, 0),
                        child: key(keys[3].$2, keys[3].$1, center: false)),
                    Align(
                        alignment: const Alignment(0.66, 0),
                        child: key(keys[4].$2, keys[4].$1, center: false)),
                    key('确认', keys[0].$1, center: true),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 座椅方向按住控件：按下立即发送一次，按住持续定时发送，松开发送停止指令。
class _HoldPad extends StatefulWidget {
  final int cmd;
  final String label;
  final void Function(int) onSend;
  final VoidCallback onStop;
  const _HoldPad({
    required this.cmd,
    required this.label,
    required this.onSend,
    required this.onStop,
  });

  @override
  State<_HoldPad> createState() => _HoldPadState();
}

class _HoldPadState extends State<_HoldPad> {
  Timer? _timer;
  bool _holding = false;

  void _start() {
    if (_holding) return;
    _holding = true;
    widget.onSend(widget.cmd); // 立即响应
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      if (mounted && _holding) widget.onSend(widget.cmd);
    });
  }

  void _stop() {
    if (!_holding) return;
    _holding = false;
    _timer?.cancel();
    _timer = null;
    widget.onStop();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _start(),
      onTapUp: (_) => _stop(),
      onTapCancel: _stop,
      onLongPressStart: (_) => _start(),
      onLongPressEnd: (_) => _stop(),
      onLongPressCancel: _stop,
      child: AnimatedScale(
        scale: _holding ? 0.95 : 1.0,
        duration: const Duration(milliseconds: 120),
        child: Container(
          height: 36,
          decoration: BoxDecoration(
            color: _holding
                ? R1Theme.pri.withValues(alpha: 0.12)
                : R1Theme.cardSoft,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: _holding ? R1Theme.pri : R1Theme.line2),
          ),
          child: Center(
            child: Text(widget.label,
                style: TextStyle(
                    fontSize: 12,
                    color: _holding ? R1Theme.pri : R1Theme.main,
                    fontWeight: FontWeight.w600)),
          ),
        ),
      ),
    );
  }
}
