import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show FontFeature;

import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/diag_log.dart';
import '../core/proto/adv_volume.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/settings.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// 高级功能 · 音量开关面板（R1al 与 Tsl 共用）
///
/// - 顶部“当前提示音音量”胶囊，点数字原位弹出窄轮；
/// - 4 路开关照搬指令开关的 1–4；
/// - 音量写入 beep，D9 只读 S1–S4；
/// - 只在用户操作时写 beep，进入页面不主动写。
class AdvVolumePanel extends StatefulWidget {
  final bool showHeading;
  final EdgeInsets padding;

  const AdvVolumePanel({
    super.key,
    this.showHeading = false,
    this.padding = const EdgeInsets.fromLTRB(16, 14, 16, 18),
  });

  @override
  State<AdvVolumePanel> createState() => _AdvVolumePanelState();
}

class _AdvVolumePanelState extends State<AdvVolumePanel> {
  final GlobalKey _stackKey = GlobalKey();
  final GlobalKey _chipKey = GlobalKey();

  int _volume = 25;
  bool _d9Ok = false;

  /// 最近一次 D9 查询是否已明确失败（超时/无应答/异常）。
  /// 与「读取中」区分：失败时展示「点击重试」，而不是一直转圈文案。
  bool _d9Failed = false;
  final AdvD9StreamParser _d9Stream = AdvD9StreamParser();
  bool _wheelOpen = false;
  double _wheelTop = 240;
  double _wheelRight = 16;

  /// 本次进入页面是否已经自动查过一次 D9。
  /// 进入即认证通过 → initState 查；进入时未认证 → 认证回调补一次。
  bool _autoQueried = false;

  /// 拨动代次：每次用户改开关/滚轮都 +1。
  /// 查询发出时记录快照，回包到达时若代次已变，说明这是上一次操作的旧回包，
  /// 直接丢弃，避免把用户刚拨的状态又改回去。
  int _opGen = 0;
  int _queryGen = 0;

  /// 查询会话编号：手动重取、离页或用户写入时使旧会话失效。
  int _querySession = 0;
  bool _d9QueryActive = false;

  final List<bool> _states = [false, false, false, false];

  StreamSubscription? _rxSub;
  StreamSubscription? _rawSub;
  Timer? _writeTimer;
  Timer? _d9Timeout;
  Timer? _closeTimer;

  late FixedExtentScrollController _wheelCtrl =
      FixedExtentScrollController(initialItem: _volume ~/ 5);

  static const _icons = [
    Icons.traffic,
    Icons.speed,
    Icons.autorenew,
    Icons.directions_car,
  ];

  @override
  void initState() {
    super.initState();
    DiagLog.instance.log('PAGE_VOLUME_OPEN');
    ble.ble.authenticated.addListener(_onAuthChanged);
    _rxSub = ble.ble.rxFrames.listen(_onFrame);
    // 裸 D9 3B 可能拆在任意 BLE notify 边界，直接监听原始流并拼包。
    _rawSub = ble.ble.rawFrames.listen(_onRawFrame);
    // 先用上次读到的状态渲染，避免每次进来开关都跳回全关；
    // 随后 _readConfig/_queryD9 读回真实值，不一样才覆盖（一样不动）。
    unawaited(_restoreCachedState().then((_) {
      _readConfig();
      _autoQueryOnce();
    }));
  }

  @override
  void dispose() {
    ble.ble.authenticated.removeListener(_onAuthChanged);
    _writeTimer?.cancel();
    _invalidateD9Query();
    _wheelCtrl.dispose();
    _rxSub?.cancel();
    _rawSub?.cancel();
    if (ble.ble.isConnected) {
      // 3.0.1：统一走重建序列（0xC0[0]×2 → 0xD0[1] → [2]），
      // 既把模块拉出「接收全部 CAN」态，又立刻重建电池快照订阅，
      // 不再只发 release 后干等首页节拍。
      unawaited(ble.ble
          .rebuildGaugeSession('volume-close', forceCloseC0: true)
          .catchError((Object _) {}));
    }
    super.dispose();
  }

  void _toast(String msg, {bool err = false}) {
    if (!mounted) return;
    R1Toast.show(context, msg, err: err);
  }

  static const _kVolState = 'adv_volume_states_v1';
  static const _kVolValue = 'adv_volume_value_v1';

  Future<void> _restoreCachedState() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_kVolState);
      final vol = p.getInt(_kVolValue);
      if (!mounted) return;
      setState(() {
        if (raw != null && raw.length == 4) {
          for (var i = 0; i < 4; i++) {
            _states[i] = raw[i] == '1';
          }
        }
        if (vol != null) _volume = vol;
      });
    } catch (_) {}
  }

  /// 读取/拨动后落盘：下次进页先展示这份，读到不同再改。
  Future<void> _cacheState() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_kVolState, _states.map((b) => b ? '1' : '0').join());
      await p.setInt(_kVolValue, _volume);
    } catch (_) {}
  }

  void _onAuthChanged() {
    if (!mounted) return;
    if (ble.ble.isConnected && ble.ble.authenticated.value) {
      // 页面可能在连接/认证完成前就打开；认证通过后补读一次配置，
      // D9 只在「本次进入还没查过」时补一次，避免重复下发查询。
      _readConfig();
      _autoQueryOnce();
    }
  }

  /// 本次进入页面的唯一一次自动状态查询。
  void _autoQueryOnce() {
    if (_autoQueried) return;
    if (!ble.ble.isConnected || !ble.ble.authenticated.value) return;
    _autoQueried = true;
    _queryD9();
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo) {
      _applyConfig(f.data);
      return;
    }
    if (f.type != Op.custom) return;
    final status = AdvD9Status.parse(f.data);
    if (status != null) _applyD9Status(status);
  }

  void _onRawFrame(Uint8List bytes) {
    final status = _d9Stream.push(bytes);
    if (status != null) _applyD9Status(status);
  }

  void _applyD9Status(AdvD9Status status) {
    // 发出查询后用户又拨了开关：这条是旧回包，丢弃，不覆盖新状态。
    if (_opGen != _queryGen) return;
    // 任一有效回包立即结束本次会话，后续补发不再执行。
    _d9QueryActive = false;
    _d9Failed = false;
    _d9Timeout?.cancel();
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 80),
        () => _closeChannel('d9-ok'));
    if (!mounted) return;
    var changed = !_d9Ok;
    for (var i = 0; i < 4; i++) {
      if (_states[i] != status.values[i]) changed = true;
    }
    if (!changed) return; // 与本地一致：不改状态、不刷新
    setState(() {
      _d9Ok = true;
      for (var i = 0; i < 4; i++) {
        _states[i] = status.values[i];
      }
    });
    unawaited(_cacheState());
  }

  void _applyConfig(Uint8List cfg) {
    if (cfg.length <= 26) return;
    SettingsField? beep;
    for (final f in A3Settings.fields) {
      if (f.id == 'beep') {
        beep = f;
        break;
      }
    }
    if (beep == null) return;
    final raw = A3Settings.decodeField(cfg, beep);
    final pct = advBeepPercent(raw);
    if (pct == null || pct == _volume) return;
    if (!mounted) return;
    setState(() => _volume = pct);
    unawaited(_cacheState());
    if (_wheelOpen) {
      _wheelCtrl.dispose();
      _wheelCtrl = FixedExtentScrollController(initialItem: pct ~/ 5);
    }
  }

  Future<void> _readConfig() async {
    final cfg = ble.ble.configBytes;
    if (cfg != null && cfg.length > 26) {
      _applyConfig(cfg);
      return;
    }
    if (!ble.ble.isConnected) return;
    try {
      await ble.ble.queryInfo();
    } catch (_) {}
  }

  void _invalidateD9Query() {
    _querySession++;
    _d9Stream.reset();
    _d9QueryActive = false;
    _d9Timeout?.cancel();
    _closeTimer?.cancel();
    // 写操作接管/离开：立即关闭 C0 调试接收态。通道常开可能导致车机/CAN
    // 侧异常重启；dispose 还会再走一次带 D0 重建的强制关闭，多发 C0[0] 幂等。
    _closeChannel('invalidate');
  }

  bool _canContinueD9Query(int session) {
    return mounted &&
        session == _querySession &&
        _d9QueryActive &&
        _queryGen == _opGen &&
        ble.ble.isConnected &&
        ble.ble.authenticated.value;
  }

  Future<void> _queryD9() async {
    if (!ble.ble.isConnected || !ble.ble.authenticated.value) return;
    final session = ++_querySession;
    DiagLog.instance.log('VOL_D9_QUERY session=$session');
    _d9Timeout?.cancel();
    _closeTimer?.cancel();
    _d9Stream.reset();
    _queryGen = _opGen;
    _d9QueryActive = true;
    if (mounted) {
      setState(() {
        _d9Ok = false;
        _d9Failed = false;
      });
    }
    _d9Timeout = Timer(const Duration(milliseconds: 3000), () {
      if (session != _querySession) return;
      _finishD9Query(false);
    });
    try {
      // 恢复 2.3.3 的 C0 [1] 接收态；一次查询会话只开一次通道。
      // 300ms 后首发，之后每 800ms 无有效 D9 3B 就补发，最多 3 条。
      await runAdvD9Query(
        openChannel: () => ble.ble.custom(const [1]),
        sendQuery: () => ble.ble.sendDebugCan(advD9QueryId, advD9QueryData),
        shouldContinue: () => _canContinueD9Query(session),
      );
    } catch (_) {
      if (session != _querySession) return;
      _finishD9Query(false);
      return;
    }
    if (session != _querySession) return;
    // 查询帧已全部发完仍无有效回包：成功回调会把 _d9QueryActive 置 false；
    // 仍为 true 即视为失败，立即展示「点击重试」并关闭 C0，不必等满 3s。
    if (_d9QueryActive) _finishD9Query(false);
  }

  /// 统一收尾一次 D9 查询。失败立即关闭 C0 调试接收态；成功由
  /// [_applyD9Status] 延迟 80ms 关闭（等最后一帧取走），不走这里。
  void _finishD9Query(bool ok) {
    _d9QueryActive = false;
    _d9Timeout?.cancel();
    _closeTimer?.cancel();
    if (mounted) {
      setState(() {
        _d9Ok = ok;
        _d9Failed = !ok;
      });
    }
    _closeChannel(ok ? 'finish-ok' : 'finish-fail');
  }

  void _closeChannel([String why = '']) {
    final connected = ble.ble.isConnected;
    DiagLog.instance
        .log('VOL_C0_CLOSE ${why.isEmpty ? 'manual' : why} conn=$connected');
    if (!connected) return;
    unawaited(ble.ble.closeDebugChannel().catchError((Object _) {}));
  }

  Future<bool> _writeBeep(int percent) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙', err: true);
      return false;
    }
    final base = ble.ble.configBytes;
    if (base == null || base.length <= 26) {
      _toast('正在等待模块同步设置');
      try {
        await ble.ble.queryInfo();
      } catch (_) {}
      return false;
    }
    final out = A3Settings.merge(base, {'beep': advBeepRaw(percent)});
    try {
      await ble.ble.writeParams(out);
      return true;
    } catch (e) {
      _toast('设置失败：$e', err: true);
      return false;
    }
  }

  Future<void> _applyPercent(int percent, {bool mapSwitch = true}) async {
    final old = _volume;
    final oldStates = List<bool>.from(_states);
    setState(() {
      _volume = percent;
      if (mapSwitch) _mapVolume(percent);
    });
    // 写入期间仍允许继续操作；只有最新一次操作失败时才回滚界面。
    final gen = ++_opGen;
    _invalidateD9Query();
    final ok = await _writeBeep(percent);
    if (!ok && mounted && gen == _opGen) {
      setState(() {
        _volume = old;
        for (var i = 0; i < 4; i++) {
          _states[i] = oldStates[i];
        }
      });
    }
    unawaited(_cacheState());
    // 动作与查询分开：写 beep 成功后不再自动发 D9，状态以本次动作为准。
  }

  void _mapVolume(int percent) {
    for (var i = 0; i < advVolumePresets.length; i++) {
      final p = advVolumePresets[i];
      if (percent == p.on) _states[i] = true;
      if (percent == p.off) _states[i] = false;
    }
  }

  Future<void> _toggle(int i, bool value) async {
    final p = advVolumePresets[i];
    final target = value ? p.on : p.off;
    final old = _volume;
    setState(() {
      _states[i] = value;
      _volume = target;
    });
    // 不锁开关：连续拨动立即更新界面，BLE 写队列保证发送顺序。
    final gen = ++_opGen;
    _invalidateD9Query();
    final ok = await _writeBeep(target);
    if (!ok && mounted && gen == _opGen) {
      setState(() {
        _states[i] = !value;
        _volume = old;
      });
    }
    unawaited(_cacheState());
    // 动作与查询分开：拨动后不再自动查 D9，避免多一条下行查询；
    // 状态以本次拨动为准，需要校准时由用户点「重新获取」。
  }

  Future<void> _reread() async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙', err: true);
      return;
    }
    if (!ble.ble.authenticated.value) {
      _toast('认证未完成，稍后自动读取', err: true);
      return;
    }
    DiagLog.instance.log('VOL_REREAD');
    if (mounted) {
      setState(() {
        _d9Ok = false;
        _d9Failed = false;
      });
    }
    await _readConfig();
    await _queryD9();
    if (mounted) _toast('正在重新读取');
  }

  void _toggleWheel() {
    setState(() {
      _wheelOpen = !_wheelOpen;
      if (_wheelOpen) {
        _wheelCtrl.dispose();
        _wheelCtrl = FixedExtentScrollController(initialItem: _volume ~/ 5);
      }
    });
    if (_wheelOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _positionWheel());
    }
  }

  void _positionWheel() {
    final chip = _chipKey.currentContext?.findRenderObject() as RenderBox?;
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (chip == null || stack == null || !mounted) return;
    final offset = chip.localToGlobal(Offset.zero, ancestor: stack);
    setState(() {
      _wheelTop = offset.dy + chip.size.height + 6;
      _wheelRight =
          math.max(4, stack.size.width - (offset.dx + chip.size.width) - 8);
    });
  }

  void _onWheelChanged(int percent) {
    if (mounted) setState(() => _volume = percent);
    _writeTimer?.cancel();
    _writeTimer = Timer(const Duration(milliseconds: 300), () {
      if (mounted) _applyPercent(percent);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      key: _stackKey,
      clipBehavior: Clip.none,
      children: [
        SingleChildScrollView(
          padding: widget.padding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.showHeading) ...[
                _heading(),
                const SizedBox(height: 10),
              ],
              _syncLine(),
              const SizedBox(height: 9),
              _volumeCard(),
              const SizedBox(height: 12),
              _switchCard(),
              const SizedBox(height: 12),
              _rereadButton(),
            ],
          ),
        ),
        if (_wheelOpen)
          Positioned(
            top: _wheelTop,
            right: _wheelRight,
            child: _MiniWheel(
              controller: _wheelCtrl,
              volume: _volume,
              onChanged: _onWheelChanged,
            ),
          ),
      ],
    );
  }

  Widget _heading() {
    return Row(
      children: [
        Text(
          '音量开关',
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w800,
            color: R1Theme.main,
            letterSpacing: -0.2,
          ),
        ),
        const Spacer(),
        Container(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
          decoration: BoxDecoration(
            color: R1Theme.pri.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: R1Theme.pri.withValues(alpha: 0.28)),
          ),
          child: Text(
            '4 路',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: R1Theme.pri,
            ),
          ),
        ),
      ],
    );
  }

  Widget _syncLine() {
    final connected = ble.ble.isConnected;
    final Color color = !connected
        ? R1Theme.sub
        : (_d9Ok
            ? R1Theme.green
            : (_d9Failed ? R1Theme.danger : R1Theme.sub));
    final String text = !connected
        ? '未连接'
        : _d9Ok
            ? '已获取开关状态'
            : (_d9Failed ? '读取失败，点击重试' : '读取中…');
    final line = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 7),
        Text(
          text,
          style: TextStyle(
            fontSize: 11,
            color: _d9Failed && connected ? R1Theme.danger : R1Theme.sub,
            height: 1.2,
          ),
        ),
      ],
    );
    // 失败时点整行即可重新获取；读取中/已获取不响应。
    if (_d9Failed && connected) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _reread,
        child: line,
      );
    }
    return line;
  }

  Widget _volumeCard() {
    return Container(
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: R1Theme.card,
        borderRadius: BorderRadius.circular(R1Theme.radius),
      ),
      child: Row(
        children: [
          Text(
            '当前提示音音量',
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: R1Theme.main,
            ),
          ),
          const Spacer(),
          GestureDetector(
            key: _chipKey,
            behavior: HitTestBehavior.opaque,
            onTap: _toggleWheel,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              padding: const EdgeInsets.fromLTRB(10, 6, 7, 6),
              decoration: BoxDecoration(
                color: _wheelOpen
                    ? R1Theme.pri.withValues(alpha: 0.16)
                    : R1Theme.pri.withValues(alpha: 0.09),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color:
                      R1Theme.pri.withValues(alpha: _wheelOpen ? 0.48 : 0.26),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '$_volume%',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: R1Theme.pri,
                      height: 1.1,
                    ),
                  ),
                  const SizedBox(width: 3),
                  Icon(
                    _wheelOpen
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 14,
                    color: R1Theme.pri,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _switchCard() {
    return Container(
      decoration: BoxDecoration(
        color: R1Theme.card,
        borderRadius: BorderRadius.circular(R1Theme.radius),
      ),
      child: Column(
        children: [
          for (var i = 0; i < advVolumePresets.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                thickness: 1,
                color: R1Theme.line2,
                indent: 54,
                endIndent: 14,
              ),
            _row(i),
          ],
        ],
      ),
    );
  }

  Widget _row(int i) {
    final p = advVolumePresets[i];
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      child: Row(
        children: [
          SizedBox(
            width: 26,
            child: Icon(_icons[i], size: 22, color: R1Theme.pri),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  p.name,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: R1Theme.main,
                    height: 1.2,
                  ),
                ),
                if (p.desc.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    p.desc,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: R1Theme.sub,
                      height: 1.25,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 10),
          Transform.scale(
            scale: 0.9,
            child: CupertinoSwitch(
              value: _states[i],
              activeTrackColor: R1Theme.pri,
              onChanged: (v) => _toggle(i, v),
            ),
          ),
        ],
      ),
    );
  }

  Widget _rereadButton() {
    return SizedBox(
      width: double.infinity,
      height: 42,
      child: OutlinedButton.icon(
        onPressed: _reread,
        icon: Icon(Icons.refresh_rounded, size: 16, color: R1Theme.pri),
        label: Text(
          '重新读取状态',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: R1Theme.pri,
          ),
        ),
        style: OutlinedButton.styleFrom(
          backgroundColor: R1Theme.card,
          side: BorderSide(color: R1Theme.line2),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      ),
    );
  }
}

class _MiniWheel extends StatelessWidget {
  final FixedExtentScrollController controller;
  final int volume;
  final ValueChanged<int> onChanged;

  const _MiniWheel({
    required this.controller,
    required this.volume,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final selected = volume ~/ 5;
    return SizedBox(
      width: 88,
      height: 132,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            top: -4,
            right: 30,
            child: Transform.rotate(
              angle: math.pi / 4,
              child: Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(color: R1Theme.card),
              ),
            ),
          ),
          Positioned(
            top: 0,
            left: 4,
            child: Container(
              width: 80,
              height: 116,
              decoration: BoxDecoration(
                color: R1Theme.card,
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: R1Theme.line2),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF0F172A).withValues(alpha: 0.20),
                    blurRadius: 22,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              child: Stack(
                children: [
                  Positioned(
                    top: 46.4,
                    left: 6,
                    right: 6,
                    height: 23.2,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: R1Theme.pri.withValues(alpha: 0.13),
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                  ),
                  Positioned.fill(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(11),
                      child: ScrollConfiguration(
                        behavior: const _ProtoScrollBehavior(),
                        child: ListWheelScrollView.useDelegate(
                          controller: controller,
                          itemExtent: 23.2,
                          diameterRatio: 1.7,
                          perspective: 0.0015,
                          squeeze: 1.0,
                          physics: const FixedExtentScrollPhysics(),
                          overAndUnderCenterOpacity: 1.0,
                          onSelectedItemChanged: (i) => onChanged(i * 5),
                          childDelegate: ListWheelChildBuilderDelegate(
                            childCount: 21,
                            builder: (context, i) {
                              final dist = (i - selected).abs();
                              final active = dist == 0;
                              final color = active
                                  ? R1Theme.pri
                                  : (dist == 1
                                      ? R1Theme.sub
                                      : R1Theme.sub.withValues(alpha: 0.62));
                              return Center(
                                child: Text(
                                  '${i * 5}%',
                                  style: TextStyle(
                                    fontSize: active ? 12.0 : 11.0,
                                    fontWeight: active
                                        ? FontWeight.w700
                                        : FontWeight.w400,
                                    color: color,
                                    height: 1.0,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures()
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProtoScrollBehavior extends MaterialScrollBehavior {
  const _ProtoScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.stylus,
        PointerDeviceKind.trackpad,
      };
}
