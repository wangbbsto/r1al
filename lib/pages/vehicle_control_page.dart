import 'dart:async';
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
    setState(() {
      _nameD = p.getString('seatNameD') ?? '主驾座椅';
      _nameP = p.getString('seatNameP') ?? '副驾座椅';
    });
  }

  Future<void> _renameSeat(bool driver) async {
    final ctl = TextEditingController(text: driver ? _nameD : _nameP);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名座椅'),
        content: TextField(
            controller: ctl,
            autofocus: true,
            maxLength: 6,
            decoration: const InputDecoration(hintText: '最多 6 个字')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: const Text('保存')),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;
    final p = await SharedPreferences.getInstance();
    await p.setString(driver ? 'seatNameD' : 'seatNameP', name);
    if (mounted) setState(() => driver ? _nameD = name : _nameP = name);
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
            // 顶部：座椅与记忆（主驾/副驾两张卡，按摩开关在卡内右上角）
            const R1Section('座椅与记忆'),
            _seatSection(),
            const R1Section('车门 / 前备箱 / 后备箱'),
            _doorCard(),
            const R1Section('灯光喇叭'),
            _swCard(const [
              // 仅保留雾灯爆闪（与首页 5 开关不重复；前爆闪/后爆闪/领航/脉冲喇叭已上首页）
              ('前雾灯爆闪', FunCmd.frontFogStrobeOn, FunCmd.frontFogStrobeOff),
              ('后雾灯爆闪', FunCmd.rearFogStrobeOn, FunCmd.rearFogStrobeOff),
            ]),
            const R1Section('电池充电'),
            _btnCard(const [
              ('电池预热开', FunCmd.battHeatOn),
              ('电池预热关', FunCmd.battHeatOff),
              ('充电盖板开', FunCmd.chargeDoorOn),
              ('充电盖板关', FunCmd.chargeDoorOff),
              ('解锁充电枪', FunCmd.chargeGunUnlock),
            ]),
            const R1Section('上锁解锁'),
            _btnCard(const [
              ('锁车', FunCmd.lockCar),
              ('解锁', FunCmd.unlockCar),
            ]),
            const R1Section('电机'),
            _btnCard(const [
              ('关闭前电机', VehicleCmd.offFrontMotor),
              ('关闭后电机', VehicleCmd.offRearMotor),
            ], viaVehicle: true),
            const R1Section('漂移模式（需先挂 P 挡）'),
            _btnCard(const [
              ('开启漂移', VehicleCmd.driftOn),
              ('关闭漂移', VehicleCmd.driftOff),
            ], viaVehicle: true),
            const R1Section('模拟滚轮'),
            _wheelCard(),
            const R1Section('座舱便利'),
            _cabinCard(),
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
                        style:  TextStyle(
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
                          style:  TextStyle(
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
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('保存到$label'),
        content: const Text('确定把当前座椅位置保存到该记忆位吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _sendVehicle(cmd + 1, '保存$label');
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
                          style:  TextStyle(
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
                Text(name,
                    style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: R1Theme.main)),
                const SizedBox(width: 6),
                R1Pressable(
                  onTap: () => _renameSeat(driver),
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                        color: R1Theme.cardSoft,
                        borderRadius: BorderRadius.circular(8)),
                    child: Icon(Icons.edit_outlined,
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
                    child: R1Pressable(
                      onTap: () => _restoreMemory(mems[i].$1, mems[i].$2),
                      onLongPress: () => _saveMemory(mems[i].$1, mems[i].$2),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        decoration: BoxDecoration(
                          color: R1Theme.cardSoft,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(color: R1Theme.line2),
                        ),
                        child: Center(
                          child: Text(mems[i].$2,
                              style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: R1Theme.main)),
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

  Future<void> _restoreMemory(int cmd, String label) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('恢复$label'),
        content: Text('确定把座椅恢复到「$label」的位置吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('恢复')),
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
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (val, name) in f.options)
                  R1Pressable(
                    onTap: () => _setParam(f, val),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 11, vertical: 5),
                      decoration: BoxDecoration(
                        color: v == val
                            ? R1Theme.pri.withValues(alpha: .14)
                            : Colors.transparent,
                        border: Border.all(
                            color: v == val ? R1Theme.pri : R1Theme.line),
                        borderRadius: BorderRadius.circular(15),
                      ),
                      child: Text(name,
                          style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: v == val
                                  ? FontWeight.w700
                                  : FontWeight.w400,
                              color: v == val ? R1Theme.pri : R1Theme.main)),
                    ),
                  ),
              ],
            ),
          ],
        ),
      );
    }

    final fields = A3Settings.fields
        .where((f) => f.section == '座舱便利')
        .toList();
    return Card(
      child: Column(
        children: [
          for (var i = 0; i < fields.length; i++) ...[
            if (i > 0)
              Divider(height: 1, indent: 14, endIndent: 14, color: R1Theme.line),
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
                        style:
                            TextStyle(fontSize: 12, color: R1Theme.sub)),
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
                decoration: const BoxDecoration(
                  color: Color(0xFFEAF4FB),
                  shape: BoxShape.circle,
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Align(alignment: const Alignment(0, -0.66),
                        child: key(keys[1].$2, keys[1].$1)),
                    Align(alignment: const Alignment(0, 0.66),
                        child: key(keys[2].$2, keys[2].$1)),
                    Align(alignment: const Alignment(-0.66, 0),
                        child: key(keys[3].$2, keys[3].$1, center: false)),
                    Align(alignment: const Alignment(0.66, 0),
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
          decoration: BoxDecoration(
            color: _holding ? R1Theme.pri.withValues(alpha: 0.12) : R1Theme.cardSoft,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
                color: _holding ? R1Theme.pri : R1Theme.line2),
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
