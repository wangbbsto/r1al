import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/flavor.dart';
import '../core/ble/ble_service.dart';
import '../core/diag_log.dart';
import '../core/proto/battery.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';
import 'ap_settings_page.dart';
import 'd933_page.dart';
import 'parameter_page.dart';
import 'vehicle_state_page.dart';
import 'gauge_page.dart';
import 'shortcut_page.dart';
import 'vehicle_control_page.dart';

/// 首页（对齐官方 `pages/index`）：
/// 快捷 5 项（前爆闪/后爆闪/脉冲喇叭/领航模式/电池预热）+
/// 常用功能宫格（车辆控制/辅助驾驶/模块设置 → 快捷指令/高级功能 → 仪表盘）。
///
/// 快捷项状态不再只靠本地记忆：优先读 0xA0 设备信息帧的 on/fxp 位
/// （官方 `applyDeviceState`），读不到才退回本地乐观状态。
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with RouteAware {
  StreamSubscription? _rxSub;

  /// 本地乐观状态（发指令后立刻翻转；设备帧到了以设备为准）
  final Map<String, bool> _optimistic = {};

  /// 防连点：上一条快捷指令未发完时忽略新点击（官方 quickBusyId）
  bool _busy = false;

  /// 首页只负责「看」：电池数据统一由 BleService.telemetryLoop 拉，全局一份。
  /// 3.0.0 起首页不再发任何 0xD0 / 0xA0，只读 ble.bms / ble.cellState。
  Timer? _bmsTimer;

  /// 上次看门狗重连时间（60s 节流）
  DateTime? _lastReconnectAt;

  /// 软恢复阈值：这么久没有任何回包，只重置写队列 + 补握手，**不断链**。
  ///
  /// 2.6.7 曾经在这里做「12s 断链重连」，那是错的：disconnect 会清
  /// configBytes 和 lastGauge，CAN 三点与 SOC 瞬灭、重连后又亮，
  /// 表现就是「CAN 状态变来变去」。断链只在真的写不出去时才做
  /// （ble_service._requestGattRecover）。
  static const Duration _rxDead = Duration(seconds: 60);

  /// 软恢复最小间隔，避免反复重置写队列
  static const Duration _reconnectGap = Duration(seconds: 120);

  /// 电池/电量字段多久没更新就显示 --（不留冻结的假数据）
  static const Duration _bmsCold = Duration(seconds: 8);

  /// UI 心跳：每秒重绘一次，让「数据过期 → --」这种状态变化能被看见
  DateTime? _lastUiTickAt;

  /// 诊断：上一次首页电池区实际渲染文本签名，变化时记 HOME_UI。
  String? _lastHomeSig;

  // ---------- 车型 / CAN 锁定（3.0.0） ----------
  //
  // 用户口径：冷启拿到一次之后就**锁住**，进任何页面再退出都不许改。
  // 需要刷新时由用户长按车型文字 1 秒主动触发。
  //
  // 为什么不能「第一帧就锁」：冷启首帧 0xA0 可能是 18~23B 短帧（无 byte23），
  // 也可能是未就绪态误报 CAN1；实车 byte23 还会在 1/5/7 间周期抖动。3.0.10 起
  // CAN 以 BLE 迟滞输出为准并要求短稳定窗与足够完整帧，无车连续 0 经灭确认后
  // 锁成全灰；设备始终不回 byte23 时车型优先锁；超过 [_lockFallback] 再兜底。
  String? _lockModel;
  int? _lockCanBits;
  int _infoFrames = 0;
  DateTime? _connAt;
  // 3.0.10：CAN 首锁改信 BLE 层迟滞输出 canBits（亮立即/灭 3 连），首页只统计
  // 完整帧数量与首帧时刻，不再要求原始低 4 位三连相等——实车 byte23 会在
  // 1/5/7 间周期抖动，旧条件几乎只能等 8s 兜底，车型也被一起拖慢。
  final List<int> _canStable = <int>[]; // 最近原始字节，仅诊断采样/长按清空用
  int _canFrameCount = 0;
  DateTime? _firstCanAt;
  // 快速锁：≥3 个完整 CAN 帧、首帧后 ≥500ms、BLE 迟滞输出 ≥300ms 未变。
  static const int _canMinFrames = 3;
  static const Duration _canMinAge = Duration(milliseconds: 500);
  static const Duration _canStableFor = Duration(milliseconds: 300);
  // 设备不回 byte23（短帧）时，配置就绪 1.2s 先锁车型；异常总兜底 3.5s。
  static const Duration _modelFirstDelay = Duration(milliseconds: 1200);
  static const Duration _lockFallback = Duration(milliseconds: 3500);
  // 长按主动刷新期间阻止 tick 用旧帧抢锁，等 queryInfo 回包后强制锁定。
  bool _manualLocking = false;

  /// 刷新提示（长按触发后短暂显示）
  bool _lockFlashing = false;

  /// 长按计时器：满 1 秒才刷新（默认 onLongPress 是 500ms，太容易误触）
  Timer? _pressTimer;

  /// 官方 index 页快捷项：id → 标签、toggle 功能码
  static const _quick = <(String, String, int)>[
    ('frontStrobe', '前爆闪', FunCmd.highBeamStrobeToggle),
    ('rearStrobe', '后爆闪', FunCmd.rearFogStrobeToggle),
    ('pulseHorn', '脉冲喇叭', FunCmd.pulseHornToggle),
    ('rearFog', '领航模式', FunCmd.rearFogLeadToggle),
    ('batteryHeat', '电池预热', FunCmd.battHeatOn),
  ];

  /// 展示的快捷项（Tlssc 已移除，不再随包体差异）
  List<(String, String, int)> get _quicks => _quick;

  @override
  void initState() {
    super.initState();
    DiagLog.instance.log('HOME_INIT');
    ble.ble.connected.addListener(_onConn);
    ble.ble.authenticated.addListener(_onAuthChanged);
    ble.ble.deviceInfoTick.addListener(_onInfoTick);
    rootTab.addListener(_onTabChanged);
    _rxSub = ble.ble.rxFrames.listen(_onFrame);

    // 首页常驻订阅 0xB0：供顶部电量公里数模块实时显示
    unawaited(ble.ble.acquireGauge());
    // 0xD0 总览（电压/电流/温度/续航）：诊断版用 1s 节拍验证「高频请求才能让
    // 该固件持续刷新总览」（电池页 500ms 实测连续，3s 易停在缓存）。
    unawaited(ble.ble.acquireD0('index', intervalMs: 1000));
    // 顶部右侧 电压/电流/温度 来自 0xD0 BMS 总览帧（官方 3s 轮询）
    _startBms();
  }

  @override
  void dispose() {
    DiagLog.instance.log('HOME_DISPOSE');
    ble.ble.connected.removeListener(_onConn);
    ble.ble.authenticated.removeListener(_onAuthChanged);
    ble.ble.deviceInfoTick.removeListener(_onInfoTick);
    rootTab.removeListener(_onTabChanged);
    routeObserver.unsubscribe(this);
    _rxSub?.cancel();
    _bmsTimer?.cancel();
    _pressTimer?.cancel();
    // 退出首页 **不发 0xD0[0]**：那是「关掉模块侧快照推送」，一旦关掉，
    // 回到首页只发 [2] 是救不回来的（[2] 取一帧，不等于重开订阅），
    // 表现就是「进别的页面再回来，电池信息卡住不动」。
    // 订阅保持开着，回首页立刻就有数据；真正关订阅只在断链时由模块自己复位。
    unawaited(ble.ble.releaseGauge());
    unawaited(ble.ble.releaseD0('index'));
    super.dispose();
  }

  void _onConn() {
    // 刷机后模块重启重连：断开时 refs 已清零，连接成功后重新订阅，
    // 否则电量/续航不自动恢复（认证成功后由 _maybeStartGauge 补启动 Timer）
    if (ble.ble.connected.value && ble.ble.gaugeRefs == 0) {
      unawaited(ble.ble.acquireGauge());
    }
    // 订阅帧由 ble_service 的连接事件统一启动（_startTelemetry），
    // 首页只负责界面刷新，绝不再发帧。
    _startBms();
    if (mounted) setState(() {});
  }

  void _onAuthChanged() {
    if (!mounted) return;
    // 认证状态变化只影响重绘：订阅由全局调度器持续维持，与认证无关
    _startBms();
    setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route != null) routeObserver.subscribe(this, route);
  }

  /// 从任何页面返回首页（含系统返回手势）都会触发，不再只依赖首页按钮的 push
  @override
  void didPopNext() {
    DiagLog.instance.log('HOME_POP_NEXT');
    unawaited(_silentRefresh());
    // 从快捷指令/音量等子页返回：后台补一次 D0 起始，避免总览停在旧缓存。
    ble.ble.resumeOverviewAfterInterruption('pop-next');
  }

  /// 底部 tab 切回首页同样补拉一次
  void _onTabChanged() {
    if (rootTab.value == 0 && mounted) {
      unawaited(_silentRefresh());
      ble.ble.resumeOverviewAfterInterruption('tab-home');
    }
  }

  /// 首页只留一个 UI 心跳（500ms）。**不再发任何帧**。
  ///
  /// 3.0.0 起所有轮询帧由 `BleService.telemetryLoop` 统一发：
  /// 0xD0[2] 500ms、0xD0[3] 2s、0xD0[4] 4s、0xA0 2s，单拍最多一帧，
  /// 帧间静默 220ms。首页、电池页都只是读缓存。
  /// 之前首页自己也发一份，和电池页叠在一起把写链打爆 → GATT 重连 → 卡住。
  void _startBms() {
    if (_bmsTimer != null && _bmsTimer!.isActive) return;
    _bmsTimer?.cancel();
    _bmsTimer =
        Timer.periodic(const Duration(milliseconds: 500), (_) => _tick());
  }

  void _tick() {
    if (!mounted) return;
    final now = DateTime.now();
    // UI 心跳：让「数据过期 → 显示 -」这种状态变化能被看见
    if (_lastUiTickAt == null ||
        now.difference(_lastUiTickAt!) > const Duration(seconds: 1)) {
      _lastUiTickAt = now;
      // 诊断：首页电池区「实际渲染文本」变化轨迹。BLE 有 B0_VAL/D0_VAL
      // 而这里不变 = UI 层问题；两边都不变 = 模块推值本身没变。
      final g = _gaugeLive ? ble.ble.lastGauge : null;
      final sig = 'b0=${_gaugeLive ? 1 : 0} d0=${_bmsLive ? 1 : 0} '
          'soc=${g?.batteryPercent ?? "--"} '
          'v=${_bmsLive ? (_bms?.voltage ?? "--") : "--"} '
          'a=${_bmsLive ? (_bms?.current ?? "--") : "--"} '
          't=$_tempText r=$_rangeText';
      if (sig != _lastHomeSig) {
        DiagLog.instance.log('HOME_UI', sig);
        _lastHomeSig = sig;
      }
      setState(() {});
    }
    _tryLockModel(now);
    _linkWatchdog(now);
  }

  /// 车型 / CAN 位首次锁定。
  ///
  /// 锁定条件（满足其一）：
  /// 1. CAN 快速锁：BLE 迟滞位有效、≥3 个完整帧且迟滞输出短暂稳定（无车 0 也可）；
  /// 2. 车型优先：设备不提供 byte23 时，配置就绪 [_modelFirstDelay] 后先锁车型；
  /// 3. 放行后超过 [_lockFallback]（3.5s）仍未收敛 —— 兜底硬锁。
  /// 锁定后 `_lockModel`/`_lockCanBits` 不再被 0xA0 帧改写，
  /// 进任何页面再退出都不会变，只有长按车型才会重算。
  void _tryLockModel(DateTime now) {
    if (_manualLocking) return; // 长按主动刷新进行中，等 queryInfo 回包后强制锁
    if (_lockModel != null && _lockCanBits != null) {
      // 已锁定：只允许「车型补全」，CAN 位不动。
      _maybeUpgradeModel(ble.ble.configBytes);
      return;
    }
    if (!ble.ble.isConnected) return;
    _connAt ??= now;

    final bits = ble.ble.canBits;
    final valid = ble.ble.canBitsValid;
    final cfg = ble.ble.configBytes;
    final hasCfg = cfg != null && cfg.length >= 18;
    final model = _parseModel(cfg);

    // 以遥测放行（认证通过 / 3s 兜底）为业务就绪基准；arm 时刻缺失再退回连接时刻。
    final base = ble.ble.telemetryArmedAt ?? _connAt!;
    final sinceReadyMs = now.difference(base).inMilliseconds;
    final canAgeMs = _firstCanAt == null
        ? null
        : now.difference(_firstCanAt!).inMilliseconds;
    final stableForMs = ble.ble.canBitsChangedAt == null
        ? null
        : now.difference(ble.ble.canBitsChangedAt!).inMilliseconds;

    // CAN 可信：BLE 迟滞输出已稳定一小段且收到足够完整帧。不再要求原始帧三连
    // 相同，也不再要求 bits!=0——无车时连续 0 帧经「灭 3 连」确认后应锁成全灰。
    final canReady = valid &&
        hasCfg &&
        _canFrameCount >= _canMinFrames &&
        canAgeMs != null &&
        canAgeMs >= _canMinAge.inMilliseconds &&
        (stableForMs == null ||
            stableForMs >= _canStableFor.inMilliseconds);

    // 车型优先：仅当设备始终不提供完整 byte23（valid=false）时，配置到位并稳定
    // 一小段即先显示车型，CAN 按 0 处理。valid=true 时必须走 canReady/兜底，
    // 避免在「灭 3 连」清掉冷启误报 CAN1 之前把错误位锁住。
    final modelFirst = !valid &&
        hasCfg &&
        sinceReadyMs >= _modelFirstDelay.inMilliseconds;

    // 总兜底：放行后超过 [_lockFallback] 仍未满足快速条件（异常抖动/短帧），
    // 按当时已有值硬锁，避免一直锁不上导致车型/CAN 区域空白。
    final timeout = sinceReadyMs >= _lockFallback.inMilliseconds &&
        (hasCfg || valid);

    if (!canReady && !modelFirst && !timeout) return;
    _lockModel = model.isEmpty ? '车型未识别' : model;
    _lockCanBits = valid ? bits : 0;
    DiagLog.instance.log('CAN_LOCK',
        'bits=$_lockCanBits info=$_infoFrames canFrames=$_canFrameCount '
        'valid=$valid sinceReady=${sinceReadyMs}ms canAge=$canAgeMs '
        'stableFor=$stableForMs canReady=$canReady modelFirst=$modelFirst '
        'timeout=$timeout raw=$_canStable model="$_lockModel"');
    if (mounted) setState(() {});
  }

  /// 已锁定后的车型补全。
  /// 冷启动时 0xA0 的 VIN 段可能还没到（len<58 或 cfg[40]!=1），`_parseModel`
  /// 只能退到硬件表拿到裸品牌「特斯拉」；等 VIN 补齐后就地换成
  /// 「特斯拉 Model Y」，避免首页一直停在品牌名。
  void _maybeUpgradeModel(Uint8List? cfg) {
    final cur = _lockModel;
    if (cur == null || cur.isEmpty) return;
    final next = _parseModel(cfg);
    if (next.isEmpty || next == cur) return;
    // 只接受更具体的名字：要么是当前名的扩展（前缀相同），要么当前只是
    // 短品牌名（<=4 字，如「特斯拉」「小鹏」）而现在拿到了带型号的更长名字。
    final moreSpecific = next.startsWith(cur) ||
        (cur.length <= 4 && next.length > cur.length);
    if (!moreSpecific) return;
    _lockModel = next;
    DiagLog.instance.log('CAN_MODEL_UPGRADE', '"$cur" -> "$next"');
    if (mounted) setState(() {});
  }

  /// 长按车型 1 秒：解除锁定，用最近一帧 0xA0 重新算一次，再重新锁上。
  /// 这是整车唯一的「手动刷新车型/CAN」入口（下拉刷新已取消）。
  void _refreshModelLock() {
    if (!ble.ble.isConnected) {
      DiagLog.instance.log('UI_LONGPRESS_MODEL', '未连接');
      _toast('未连接模块，请先在「设备」页连接');
      return;
    }
    DiagLog.instance.log('UI_LONGPRESS_MODEL',
        '长按刷新前 can=${ble.ble.canBits} valid=${ble.ble.canBitsValid} '
        'info=$_infoFrames');
    _canStable.clear();
    _canFrameCount = 0;
    _firstCanAt = null;
    _manualLocking = true;
    setState(() {
      _lockModel = null;
      _lockCanBits = null;
      _lockFlashing = true;
    });
    _toast('正在刷新车型 / CAN…');
    unawaited(_doManualCanRefresh());
  }

  /// 长按后主动请求两次 A0，等模块把最新 CAN/车型帧回上来再强制锁定，
  /// 避免只读本地缓存导致「长按了但值还是旧的」。
  Future<void> _doManualCanRefresh() async {
    try {
      await ble.ble.queryInfo();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      await ble.ble.queryInfo();
      await Future<void>.delayed(const Duration(milliseconds: 700));
    } catch (_) {
      // 写失败也继续用已有缓存兜底锁定。
    }
    if (!mounted) {
      _manualLocking = false;
      return;
    }
    if (!ble.ble.isConnected) {
      _manualLocking = false;
      setState(() => _lockFlashing = false);
      return;
    }
    final model = _parseModel(ble.ble.configBytes);
    final bits = ble.ble.canBitsValid ? ble.ble.canBits : 0;
    setState(() {
      _lockModel = model.isEmpty ? '车型未识别' : model;
      _lockCanBits = bits;
      _lockFlashing = false;
    });
    _manualLocking = false;
    DiagLog.instance.log('CAN_REFRESH',
        '长按重算 bits=$_lockCanBits model="$_lockModel"');
  }

  void _onInfoTick() {
    if (mounted) setState(() {});
  }

  void _onFrame(({int type, Uint8List data}) f) {
    if (f.type == Op.queryInfo && f.data.length >= 19) {
      _infoFrames++; // 车型/CAN 锁定的判据之一
      // 仅完整帧（含 byte23 CAN 位）进入稳定性采样，短帧不参与。
      if (f.data.length >= 24) {
        _canStable.add(f.data[23] & 0x0F);
        if (_canStable.length > 4) _canStable.removeAt(0);
        _canFrameCount++;
        _firstCanAt ??= DateTime.now();
      }
      // 设备帧到位：用设备位校准前 4 项乐观状态（设备为权威，
      // 避免模块已真实执行但乐观值不同，或模块未执行时假亮）
      for (final q in _quick.take(4)) {
        final id = q.$1;
        if (_optimistic.containsKey(id) && _optimistic[id] != _devState(id)) {
          _optimistic[id] = _devState(id);
        }
      }
      if (mounted) setState(() {});
    } else if (f.type == Op.gaugeSub && f.data.length >= 4) {
      if (mounted) setState(() {});
    } else if (f.type == Op.gaugeDisp && f.data.length >= 4) {
      // 0xD0 的解析已经统一在 BleService 做（全局 bms），这里只重绘
      if (mounted) setState(() {});
    }
  }

  void _linkWatchdog(DateTime now) {
    if (BleService.otaBusy) return;
    final base = ble.ble.lastAnyRxAt;
    if (base == null) return;
    if (now.difference(base) < _rxDead) return;
    if (_lastReconnectAt != null &&
        now.difference(_lastReconnectAt!) < _reconnectGap) {
      return;
    }
    _lastReconnectAt = now;
    // 只做软恢复：解锁写队列 + 补一次握手。绝不 disconnect——
    // 断链会清掉 configBytes / lastGauge，CAN 灯和 SOC 会瞬灭再亮。
    ble.ble.resetWriteChain();
    ble.ble.kickAuthIfNeeded();
  }

  /// 从任何页面返回 / 切回首页：**不补发任何帧**（全局调度器一直在跑），
  /// 只重绘一次。
  Future<void> _silentRefresh() async {
    if (mounted) setState(() {});
  }

  // ---- 设备状态解析（官方 pages/index applyDeviceState）----
  int get _hwVer {
    final f = ble.ble.deviceInfoFrame;
    return (f != null && f.isNotEmpty) ? f[0] : 0;
  }

  int get _onBits {
    final f = ble.ble.deviceInfoFrame;
    if (f == null || f.length <= 18) return 0;
    return (_hwVer == 4 || _hwVer == 10) ? f[18] : f[19];
  }

  int get _fxpBits {
    final f = ble.ble.deviceInfoFrame;
    if (f == null || f.length <= 18) return 0;
    return (_hwVer == 4 || _hwVer == 10) ? 0 : f[18];
  }

  bool get _harnessUnplugged => (_onBits & 0x80) != 0;

  /// 设备帧位状态（仅前 4 项，tlssc 走全局开关）
  bool _devState(String id) {
    final on = _onBits, fxp = _fxpBits;
    switch (id) {
      case 'frontStrobe':
        return (fxp & 0x80) != 0;
      case 'pulseHorn':
        return (fxp & 0x40) != 0;
      case 'rearStrobe':
        return (on & 0x08) != 0;
      case 'rearFog':
        return (on & 0x10) != 0;
    }
    return false;
  }

  bool _quickState(String id) {
    // 乐观优先：点击后立即点亮（模块可能不回传 0xA0 帧）；
    // 设备帧到位时由 _onFrame 用设备位校准
    if (_optimistic.containsKey(id)) return _optimistic[id]!;
    if (id == 'batteryHeat') return _bms?.heating ?? false;
    return _devState(id);
  }

  Future<void> _sendFun(int code) async {
    if (!ble.ble.isConnected) {
      _toast('先连接蓝牙');
      return;
    }
    try {
      await ble.ble.execFun(code);
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  void _toast(String msg) {
    R1Toast.show(context, msg);
  }

  Future<void> _tapQuick(int i) async {
    if (!ble.ble.isConnected) {
      _toast('先连接模块');
      return;
    }
    if (_busy) {
      _toast('上一条指令还在发送，请稍候');
      return;
    }
    _busy = true;
    final (id, label, code) = _quicks[i];
    final next = !_quickState(id);
    if (id == 'batteryHeat') {
      if (next) {
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('开启电池预热'),
            content: const Text('确定要开启电池预热吗？'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('取消')),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('开启')),
            ],
          ),
        );
        if (ok != true) {
          _busy = false;
          return;
        }
      }
      if (!mounted) return;
      setState(() => _optimistic[id] = next);
      // 官方非 toggle：开 29 / 关 28
      await _sendFun(next ? FunCmd.battHeatOn : FunCmd.battHeatOff);
      _busy = false;
      if (!mounted) return;
      _toast(next ? '电池预热已开启' : '电池预热已关闭');
      return;
    }
    setState(() => _optimistic[id] = next);
    await _sendFun(code); // 官方用 toggle 码，不区分开/关
    _busy = false;
    if (!mounted) return;
    _toast('$label ${next ? '开启' : '关闭'} 已发送');
  }

  // ---------- 布局 ----------
  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          _header(),
          Expanded(
            // 布局只有一套：未连接时数据位显示 `-`，不做「连接后才出现卡片」的
            // 跳变。下拉刷新已取消——刷新入口统一为长按车型 1 秒。
            child: _connected(),
          ),
        ],
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 4),
      child: Row(
        children: [
          Text(kAppName,
              style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  color: R1Theme.main)),
          const Spacer(),
          ValueListenableBuilder<bool>(
            valueListenable: ble.ble.connected,
            builder: (_, ok, __) => ValueListenableBuilder<bool>(
              valueListenable: ble.ble.authenticated,
              builder: (_, authed, __) => Row(
                children: [
                  _ConnDot(ok: ok),
                  const SizedBox(width: 6),
                  Text(
                    ok ? (authed ? '已连接' : '验证中…') : '未连接',
                    style: TextStyle(fontSize: 13, color: R1Theme.sub),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 未连接提示（替代原来整套 _disconnected 布局）
  Widget _offlineBanner() {
    return R1FadeIn(
      child: Card(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
          child: Row(
            children: [
              Icon(Icons.bluetooth_searching, size: 22, color: R1Theme.pri),
              const SizedBox(width: 10),
              Expanded(
                child: Text('尚未连接 TSL 模块',
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: R1Theme.main)),
              ),
              TextButton(
                onPressed: () => rootTab.value = 1,
                child: const Text('去连接'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _connected() {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      children: [
        // 未连接提示卡：只在没连上时出现，数据卡片本身不会因此消失
        if (!ble.ble.isConnected) _offlineBanner(),
        if (_harnessUnplugged) _harnessBanner(),
        _socCard(),
        const SizedBox(height: 10),
        const R1Section('快捷功能'),
        Row(
          children: [
            for (var i = 0; i < _quicks.length; i++)
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(left: i == 0 ? 0 : 6),
                  child: R1FadeIn(
                    delay: Duration(milliseconds: i * 60),
                    child: _quickBtn(
                      label: _quicks[i].$2,
                      tone: _quickTone(i),
                      on: _quickState(_quicks[i].$1),
                      onTap: () => _tapQuick(i),
                    ),
                  ),
                ),
              ),
          ],
        ),
        const R1Section('常用功能'),
        _featGrid(),
      ],
    );
  }

  /// 顶部电量公里数模块（复用仪表盘圆形 SOC 环，尺寸适中；0xB0 订阅驱动）

  // ---------- 车型 / CAN 总线（官方 pages/index 同款） ----------
  /// 官方 0xA0 VIN 解析：178B 帧 byte46..62；其余帧 byte40==1 时 byte41..57
  static String _parseVin(Uint8List cfg) {
    final len = cfg.length;
    if (len < 58) return '';
    List<int> slice;
    if (len == 178) {
      if (cfg[46] == 255) return '';
      slice = cfg.sublist(46, 63);
    } else {
      if (len <= 40 || cfg[40] != 1) return '';
      slice = cfg.sublist(41, 58);
    }
    final sb = StringBuffer();
    for (final b in slice) {
      if (b == 0 || b == 255) break;
      if (b < 32 || b > 126) return '';
      sb.writeCharCode(b);
    }
    return sb.toString();
  }

  /// VIN 第 4 位 → 车型（官方 VehicleIdentity 同款）
  static String? _vinModel(String vin) {
    if (vin.isEmpty || vin.length < 4) return null;
    switch (vin[3].toUpperCase()) {
      case '3':
        return '特斯拉 Model 3';
      case 'Y':
        return '特斯拉 Model Y';
      case 'S':
        return '特斯拉 Model S';
      case 'X':
        return '特斯拉 Model X';
    }
    return null;
  }

  /// 官方 getVehicleType：dat0 低 5 位查表 + 子型号 + 'P' 后缀
  static String _vehicleType(int hw, int dat0, int esp) {
    const subtypes = [
      '',
      '老款3',
      '老款Y',
      '普通3',
      '普通Y',
      '焕新3',
      '焕新Y',
      '新S',
      '新X',
      '焕新YL',
      '其它'
    ];
    const hw5Table = [
      '未识别',
      '特斯拉普通3Y',
      '特斯拉焕新3Y',
      '特斯拉老SX',
      '特斯拉新SX',
      '小鹏P7',
      '小鹏',
      '理想',
      '阿维塔',
      '奔驰',
      '小米SU7',
      '小米YU7',
      '智界R7/S7',
      '小鹏M03老款',
      '岚图-梦想家',
      '岚图-知音/FREE',
      '其它'
    ];
    const defTable = [
      '未识别',
      '特斯拉',
      '问界M5新款',
      '问界M7老款',
      '问界M7新款',
      '问界/享界/尊界/尚界',
      '问界M5-ADS4.0+',
      '其它'
    ];
    final i = dat0 & 31;
    final table = hw == 5 ? hw5Table : defTable;
    var l = i < table.length ? table[i] : '其它';
    if ((hw == 6 || hw == 8 || hw == 19) && i == 1) {
      final a = (esp >> 4) & 15;
      l += a < subtypes.length ? subtypes[a] : '其它';
      if (((dat0 >> 7) & 1) == 1) l += 'P';
    }
    return l;
  }

  /// 当前车型名（VIN 优先，回退 dat0 表；未连接/无帧为空）
  /// 从一帧 0xA0 解析车型名（VIN 优先，其次车型位域）
  static String _parseModel(Uint8List? cfg) {
    if (cfg == null || cfg.length < 3) return '';
    final byVin = _vinModel(_parseVin(cfg));
    if (byVin != null) return byVin;
    final t = _vehicleType(
        cfg[0], cfg.length > 22 ? cfg[22] : 0, cfg.length > 3 ? cfg[3] : 0);
    return t == '未识别' ? '' : t;
  }

  /// 车型：读锁定值（3.0.0 起不再实时跟随 0xA0，只有长按才刷新）
  String get _modelName => _lockModel ?? '';

  /// CAN 总线状态位（官方 byte23：bit0 CAN1、bit1 CAN2、bit2 CAN3、bit3 新车型）
  /// 同样读锁定值，锁定后不再随帧抖动。
  int get _canBits => _lockCanBits ?? 0;

  /// 首页底部一行：车型 + CAN1/2/3 连接点（D 稿；不显示 VIN）
  Widget _modelCanRow() {
    final model = _modelName;
    final bits = _canBits;
    Widget dot(int mask, String label) {
      final on = (bits & mask) != 0;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: on ? R1Theme.green : const Color(0xFFCBD5E1),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 4),
          Text(label,
              style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: on ? R1Theme.green : R1Theme.sub)),
        ],
      );
    }

    return Column(
      children: [
        Container(height: 1, color: R1Theme.line2),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 9, 14, 9),
          child: Row(
            children: [
              Expanded(
                // 长按 1 秒刷新车型 / CAN 状态（唯一的刷新入口，下拉已取消）。
                // 用 Listener 而不是 GestureDetector：Listener 不参与手势竞争，
                // 不会把 ListView 的纵向滚动吃掉。
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (_) {
                    _pressTimer?.cancel();
                    _pressTimer = Timer(
                        const Duration(seconds: 1), _refreshModelLock);
                  },
                  onPointerUp: (_) {
                    _pressTimer?.cancel();
                    _pressTimer = null;
                  },
                  onPointerCancel: (_) {
                    _pressTimer?.cancel();
                    _pressTimer = null;
                  },
                  child: Text(
                    model.isEmpty ? '-' : model,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: _lockFlashing ? R1Theme.pri : R1Theme.main),
                  ),
                ),
              ),
              dot(1, 'CAN1'),
              const SizedBox(width: 10),
              dot(2, 'CAN2'),
              const SizedBox(width: 10),
              dot(4, 'CAN3'),
            ],
          ),
        ),
      ],
    );
  }

  /// 0xD0 数据是否还新鲜（超过 [_bmsCold] 就当没有，不显示冻结的旧值）
  bool get _bmsLive {
    final t = ble.ble.bmsAt;
    return t != null && DateTime.now().difference(t) < _bmsCold;
  }

  /// 电池总览：统一读全局缓存
  BatteryOverview? get _bms => ble.ble.bms;

  /// 0xB0 电量数据是否还新鲜
  bool get _gaugeLive {
    final t = ble.ble.lastGaugeAt;
    return t != null && DateTime.now().difference(t) < _bmsCold;
  }

  /// 电池温度双源：0xD0 优先，断流时回退 0xB0。
  /// 0xB0 的 u32@28 bit22-31 就是同一个物理量（0.5×-40），
  /// 所以 0xD0 偶发断流时温度不必跳 --。
  String get _tempText {
    if (_bmsLive) {
      final t = _bms?.temp;
      if (t != null && t != '--') return t;
    }
    if (_gaugeLive) {
      final t = ble.ble.lastGauge?.batteryTemp;
      if (t != null && t != '--') return t;
    }
    return '--';
  }

  /// 剩余续航双源：0xB0 的 remainRange 是整数，0xD0 的 rangeKm 带两位小数和
  /// 单位（如 "404.11 KM"）。两路不归一时，冷启动先显示 5~6 个字符、B0 到了
  /// 又变 3 个字符，28pt 下宽度差异极大（旧版会折行成 "404.11 / KM" 两行巨字）。
  /// 这里统一抽数字取整后显示，两路结果一致，字号观感不再跳变。
  String get _rangeText {
    if (_gaugeLive) {
      final r = ble.ble.lastGauge?.remainRange;
      if (r != null && r != '--' && r.trim().isNotEmpty) return _rangeDigits(r);
    }
    if (_bmsLive) {
      final r = _bms?.rangeKm;
      if (r != null && r != '--') return _rangeDigits(r);
    }
    return '-';
  }

  /// 从 "404.11 KM" / "404 km" / "404" 抽出数值并取整；解析失败保留原串。
  static String _rangeDigits(String raw) {
    final m = RegExp(r'-?\d+(?:\.\d+)?')
        .firstMatch(raw.replaceAll(',', '').trim());
    if (m == null) return raw;
    final v = double.tryParse(m.group(0)!);
    if (v == null) return raw;
    return v.round().toString();
  }

  Widget _socCard() {
    // 断流就显示 --，而不是把最后一帧冻在界面上假装还在更新
    final g = _gaugeLive ? ble.ble.lastGauge : null;
    final pctStr = g?.batteryPercent ?? '--';
    final pct = int.tryParse(pctStr.replaceAll('%', ''));
    final v = (pct == null || pct < 0) ? 0.0 : (pct.clamp(0, 100) / 100.0);
    final speed = g?.speed ?? '- -';
    final gear = g?.gearLabel ?? '-';
    final unit = g?.unit ?? 'KM/H';
    return Card(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                SizedBox(
                  width: 92,
                  height: 92,
                  child: CustomPaint(
                    painter: SocRingPainter(value: v),
                    child: Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(pctStr,
                              style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w800,
                                  color: R1Theme.main)),
                          Text('SOC %',
                              style:
                                  TextStyle(fontSize: 9, color: R1Theme.sub)),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('剩余续航',
                          style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                      const SizedBox(height: 4),
                      SizedBox(
                        width: double.infinity,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          // 单位用小字号跟在数字后（早期把 "404.11 KM" 整串按
                          // 28pt 渲染会在窄列里折成两行巨字），并禁止换行。
                          child: Text.rich(
                            TextSpan(children: [
                              TextSpan(
                                  text: _rangeText,
                                  style: TextStyle(
                                      fontSize: 28,
                                      fontWeight: FontWeight.w800,
                                      color: R1Theme.main)),
                              if (_rangeText != '-')
                                TextSpan(
                                    text: ' KM',
                                    style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                        color: R1Theme.main.withAlpha(150))),
                            ]),
                            maxLines: 1,
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text('时速 $speed $unit · 挡位 $gear',
                            style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                      ),
                    ],
                  ),
                ),
                // 右侧：0xD0 BMS 总览（电压/电流/电池温度），无帧显示 --
                const SizedBox(width: 6),
                Container(width: 1, height: 74, color: R1Theme.line2),
                const SizedBox(width: 10),
                SizedBox(
                  width: 72,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _bmsCell('电压', _bmsLive ? (_bms?.voltage ?? '--') : '--'),
                      const SizedBox(height: 7),
                      _bmsCell('电流', _bmsLive ? (_bms?.current ?? '--') : '--'),
                      const SizedBox(height: 7),
                      _bmsCell('电池温度', _tempText),
                    ],
                  ),
                ),
              ],
            ),
          ),
          _modelCanRow(),
        ],
      ),
    );
  }

  Widget _bmsCell(String label, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 10, color: R1Theme.sub)),
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
              fontSize: 13, fontWeight: FontWeight.w800, color: R1Theme.main),
        ),
      ],
    );
  }

  Widget _featRow(List<(String, String, IconData)> defs, int start, int count) {
    final items = defs.sublist(start, start + count);
    return Row(
      children: [
        for (var i = 0; i < items.length; i++)
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(left: i == 0 ? 0 : 10),
              child: R1FadeIn(
                delay: Duration(milliseconds: 240 + i * 40),
                child: _featTile(items[i]),
              ),
            ),
          ),
      ],
    );
  }

  /// 宫格：正式版 3+2+3（8 格）；精简版 3+2+2（7 格，无「高级功能」）
  Widget _featGrid() {
    final defs = _featDefs;
    // 正式版 6 格 3+3；精简版 5 格 3+2（无「高级功能」）
    final groups = kLite ? const [(0, 3), (3, 2)] : const [(0, 3), (3, 3)];
    return Column(
      children: [
        for (var g = 0; g < groups.length; g++) ...[
          if (g > 0) const SizedBox(height: 10),
          _featRow(defs, groups[g].$1, groups[g].$2),
        ],
      ],
    );
  }

  Widget _harnessBanner() {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: R1Theme.warn.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: R1Theme.warn.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Icon(Icons.cable, size: 16, color: R1Theme.warn),
          const SizedBox(width: 8),
          Expanded(
            child: Text('检测到模块线束已拔（harness），部分快捷功能不可用',
                style: TextStyle(fontSize: 12, color: R1Theme.warn)),
          ),
        ],
      ),
    );
  }

  Color _quickTone(int i) => [
        const Color(0xFF6366F1), // indigo
        const Color(0xFFF43F5E), // rose
        const Color(0xFFF59E0B), // amber
        const Color(0xFFD946EF), // fuchsia
        const Color(0xFFF97316), // orange（电池预热）
      ][i];

  /// 快捷按钮（5 个统一风格）：常态浅底彩字彩框，**按钮本身不随开关变色**，
  /// 状态一律由按钮下方指示灯显示——开启 = 主题色亮灯 + 光晕，关闭 = 灰点。
  Widget _quickBtn({
    required String label,
    required Color tone,
    required bool on,
    required VoidCallback onTap,
  }) {
    return R1Pressable(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 2),
        decoration: BoxDecoration(
          // 开启态：整块淡主题色底 + 主题色描边；关闭态：白底 + 浅灰描边
          color: on ? tone.withValues(alpha: 0.10) : R1Theme.card,
          borderRadius: BorderRadius.circular(R1Theme.radius),
          border: Border.all(
              color: on ? tone.withValues(alpha: 0.55) : R1Theme.line2),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: on ? tone : R1Theme.sub,
              ),
            ),
            const SizedBox(height: 6),
            // 底部指示灯（状态唯一指示）：开 = 主题色亮灯 + 光晕，关 = 灰色小点
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: on ? tone : R1Theme.line2,
                boxShadow: on
                    ? [
                        BoxShadow(
                          color: tone.withValues(alpha: 0.85),
                          blurRadius: 7,
                        ),
                      ]
                    : null,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 常用功能宫格定义（精简版剔除「高级功能」）
  List<(String, String, IconData)> get _featDefs {
    const all = <(String, String, IconData)>[
      ('车辆控制', '控制车辆功能', Icons.directions_car_outlined),
      ('辅助驾驶', 'AP/ESP/FSD', Icons.autorenew),
      ('模块设置', '模块功能设置', Icons.tune),
      ('快捷指令', '绑定按键和功能', Icons.keyboard_alt_outlined),
      ('高级功能', '模块高级功能', Icons.bolt_outlined),
      ('仪表盘', '实时数据监控', Icons.speed),
    ];
    return kLite ? all.where((d) => d.$1 != '高级功能').toList() : all;
  }

  Widget _featTile((String, String, IconData) def) {
    final (title, sub, icon) = def;
    return R1FeatTile(
      icon: icon,
      title: title,
      subtitle: sub,
      onTap: () => _onFeatTap(title),
    );
  }

  /// 包一层 push：返回首页自动触发一次后台刷新
  Future<void> _pushAndRefresh(Widget page) async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
    unawaited(_silentRefresh());
  }

  void _onFeatTap(String title) {
    switch (title) {
      case '车辆控制':
        _pushAndRefresh(const VehicleControlPage());
      case '辅助驾驶':
        _pushAndRefresh(const ApSettingsPage());
      case '模块设置':
        // 模块设置 → 控制页的参数设置（ParameterPage，带返回栏）
        _pushAndRefresh(Scaffold(
          backgroundColor: R1Theme.bg,
          appBar: AppBar(title: const Text('模块设置')),
          body: const ParameterPage(),
        ));
      case '快捷指令':
        _pushAndRefresh(const ShortcutPage());
      case '高级功能':
        // 高级功能 → D933 开关（6 拨动 + 全部打开/全部关闭）；精简版不提供
        if (kLite) return;
        _pushAndRefresh(Scaffold(
          backgroundColor: R1Theme.bg,
          appBar: AppBar(
            backgroundColor: R1Theme.bg,
            foregroundColor: R1Theme.main,
            elevation: 0,
            title: const Text(''),
          ),
          body: const D933Page(),
        ));
      case '仪表盘':
        // 仪表盘 → 官方 gauge 仪表盘显示页（横屏实时数据）
        _pushAndRefresh(const GaugePage());
    }
  }
}

/// 连接状态呼吸点
class _ConnDot extends StatefulWidget {
  final bool ok;
  const _ConnDot({required this.ok});

  @override
  State<_ConnDot> createState() => _ConnDotState();
}

class _ConnDotState extends State<_ConnDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1600))
    ..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.ok
        ? (ble.ble.authenticated.value ? R1Theme.greenBright : R1Theme.warn)
        : R1Theme.danger;
    return FadeTransition(
      opacity: Tween(begin: 0.55, end: 1.0)
          .animate(CurvedAnimation(parent: _c, curve: Curves.easeInOut)),
      child: Container(
        width: 9,
        height: 9,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color,
          boxShadow: [
            BoxShadow(color: color.withValues(alpha: 0.5), blurRadius: 8),
          ],
        ),
      ),
    );
  }
}
