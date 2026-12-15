import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/flavor.dart';
import '../core/ble/ble_service.dart';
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

  /// 电池总览（0xD0）：首页顶部右侧 电压/电流/温度 + 电池预热实时状态
  BatteryOverview? _bms;
  Timer? _bmsTimer;

  /// 0xD0 最近一次收到总览帧的时间：超过 [_bmsStale] 说明模块侧快照订阅掉了
  DateTime? _lastBmsAt;

  /// 最近一帧 0xD0 的原始字节签名 + 它发生变化的时间。
  ///
  /// 只判「有没有收到帧」是不够的：模块快照停下来之后，仍然会按请求把
  /// **同一份缓存**回过来，帧一直在，值永远是旧的。收包时间戳被这种
  /// 「僵尸帧」一直刷新，断流自愈永远不触发 —— 这就是「进去一圈回来
  /// 电池卡着不动，但连接一切正常」的机制。所以必须判「值有没有变」。
  String? _bmsSig;
  DateTime _bmsSigAt = DateTime.now();

  /// 冷启抢跑窗口：还没收到任何 0xD0 帧时，在这个时间点之前每秒重建一次订阅。
  /// 冷启瞬间连接刚建立、模块还在初始化 BLE 服务，第一发 0xD0[1] 很容易被丢。
  /// 靠 5s 断流自愈要等太久，用户看到的就是「刚打开 App 电池不刷新」。
  /// 60 秒：冷启可能要先握手、认证、等模块初始化完，12 秒不够。
  DateTime _bmsColdKickUntil = DateTime.now().add(const Duration(seconds: 60));
  DateTime? _bmsColdKickAt;

  /// 0xA0 最近一次收到设备信息帧的时间：CAN1/2/3 位只在 0xA0 里更新
  DateTime? _lastA0At;

  /// 上次重发 0xD0[1] 维护快照订阅的时间（防止每 tick 都重发）
  DateTime? _bmsRebuildAt;

  /// 最近一次收到任意业务回包的时间：链路看门狗据此判定"真的没数据"
  DateTime? _lastAnyRxAt;

  /// 上次看门狗重连时间（60s 节流）
  DateTime? _lastReconnectAt;

  /// 多久没有 0xD0 回包就判定订阅失效并重建（10s，够两轮 3s 轮询）
  static const Duration _bmsStale = Duration(seconds: 5);

  /// 多久没有 0xA0 就主动查一次（CAN 状态刷新周期）。
  /// 2s：这帧不受认证闸门影响，既是 CAN 状态来源，也是认证掉线后的自愈探针。
  static const Duration _infoStale = Duration(seconds: 2);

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

  /// 上次发 0xD0[2] 的时间：官方是 **3 秒**轮询（`acquire("index", 2, 3e3)`），
  /// 不是 500ms。按 500ms 发等于把模块 GATT 写队列打爆，无响应写排满后
  /// 不回回调，写链挂死，之后所有订阅帧都发不出去。
  DateTime? _bmsPollAt;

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
    ble.ble.connected.addListener(_onConn);
    ble.ble.authenticated.addListener(_onAuthChanged);
    ble.ble.deviceInfoTick.addListener(_onInfoTick);
    rootTab.addListener(_onTabChanged);
    _rxSub = ble.ble.rxFrames.listen(_onFrame);

    // 首页常驻订阅 0xB0：供顶部电量公里数模块实时显示
    unawaited(ble.ble.acquireGauge());
    // 顶部右侧 电压/电流/温度 来自 0xD0 BMS 总览帧（官方 3s 轮询）
    _startBms();
  }

  @override
  void dispose() {
    ble.ble.connected.removeListener(_onConn);
    ble.ble.authenticated.removeListener(_onAuthChanged);
    ble.ble.deviceInfoTick.removeListener(_onInfoTick);
    rootTab.removeListener(_onTabChanged);
    routeObserver.unsubscribe(this);
    _rxSub?.cancel();
    _bmsTimer?.cancel();
    // 退出首页 **不发 0xD0[0]**：那是「关掉模块侧快照推送」，一旦关掉，
    // 回到首页只发 [2] 是救不回来的（[2] 取一帧，不等于重开订阅），
    // 表现就是「进别的页面再回来，电池信息卡住不动」。
    // 订阅保持开着，回首页立刻就有数据；真正关订阅只在断链时由模块自己复位。
    unawaited(ble.ble.releaseGauge());
    super.dispose();
  }

  void _onConn() {
    // 刷机后模块重启重连：断开时 refs 已清零，连接成功后重新订阅，
    // 否则电量/续航不自动恢复（认证成功后由 _maybeStartGauge 补启动 Timer）
    if (ble.ble.connected.value && ble.ble.gaugeRefs == 0) {
      unawaited(ble.ble.acquireGauge());
    }
    // 0xB0 订阅补启动由 ble_service 在认证成功时统一处理，
    // 这里只负责界面刷新（避免重复 acquire 破坏引用计数）
    if (ble.ble.connected.value) {
      _kickBms(); // 不看认证
      // 连接刚建立时握手帧正在发，紧跟的 0xD0[1] 容易和它抢队或被模块吞。
      // 800ms 后再补一次完整重建，覆盖「冷启第一发没生效」的情况。
      unawaited(Future<void>.delayed(const Duration(milliseconds: 800), () {
        if (!mounted || !ble.ble.connected.value) return;
        unawaited(ble.ble.rebuildBatterySub());
      }));
    }
    _startBms(); // 幂等：已在跑就不重建，未连接时 tick 内部自行跳过
    if (mounted) setState(() {});
  }

  void _onAuthChanged() {
    if (!mounted) return;
    if (ble.ble.isConnected && ble.ble.authenticated.value) {
      // 认证刚恢复：立刻重建 0xD0 订阅并补一次设备信息查询，
      // 不等 tick 的自愈窗口（否则最多要等 3s 才恢复）
      _kickBms();
      // 之前因未认证被 guard 挡掉的刷新在这里补一次
      unawaited(_silentRefresh());
    }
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
  void didPopNext() => unawaited(_silentRefresh());

  /// 底部 tab 切回首页同样补拉一次
  void _onTabChanged() {
    if (rootTab.value == 0 && mounted) unawaited(_silentRefresh());
  }

  /// 首页常驻订阅（幂等）：进页面起一次，离开首页才停。
  ///
  /// 以前是「先 cancel 再按连接/认证状态重建」，一旦认证抖动、模块重启，
  /// 定时器被 cancel 后就再没人重启，界面从此停在最后一帧——这就是
  /// 「电池信息卡住不动」和「CAN 状态偶尔才对」的来源。
  /// 现在定时器常驻，tick 内部自己判断能不能发，并带掉线自愈。
  void _startBms() {
    // 定时器被 cancel 过但字段非 null 时也要能重建，否则永久停摆
    if (_bmsTimer != null && _bmsTimer!.isActive) return;
    _bmsTimer?.cancel();
    if (ble.ble.isConnected) _kickBms(); // 不看认证
    _bmsTimer =
        Timer.periodic(const Duration(milliseconds: 500), (_) => _tick());
  }

  /// 强制重建一轮订阅：0xD0[1] 启动模块侧快照 + 立即取一帧 + 查一次设备信息。
  /// 对齐「我的 → 电池状态」的三段式（官方 batteryHub）：**孤立 [2] 会被忽略**。
  ///
  /// ⚠️ 这里的 [1] 绝不能删。2.6.9 曾判定「官方只有 [2]」把它删掉，
  /// 结果只剩 [2]，模块不进入快照推送态，页面拿到一帧之后就永久不动，
  /// 下拉刷新也救不回（[2] 无法重建订阅态）。[1] 就是「开订阅」那一帧。
  void _kickBms() {
    // 不看认证：0xB0/0xD0 都是只读帧，未认证也要发
    if (!ble.ble.isConnected) return;
    _bmsRebuildAt = DateTime.now();
    _bmsPollAt = DateTime.now();
    _bmsColdKickAt = DateTime.now();
    _bmsColdKickUntil = DateTime.now().add(const Duration(seconds: 60));
    // 一律走完整重建序列（0xC0[0] → 300ms → [1] → 120ms → [2]）。
    // 冷启时连接刚建立，模块可能停在接收态或还没准备好，
    // 直接发 [1] 有概率被吞；带前导 release 和间隔的成功率高得多。
    unawaited(ble.ble.rebuildBatterySub());
    unawaited(ble.ble.queryInfo().catchError((Object _) {}));
  }

  /// 首页心跳（500ms）。
  ///
  /// 设计口径（用户要求）：**只要在首页就持续订阅**，不再用「认证成功」当总开关。
  /// 之前 tick 第一步就 `!authenticated → return`，一旦认证没补上，0xB0/0xD0/0xA0
  /// 全部停发，界面永久冻结，只能靠手动下拉唤醒。
  ///
  /// 但也不能无脑全发：未认证时向模块发业务帧会诱发 0xA8=254，而 254 会把本轮
  /// 自动认证锁死（ble_service 0xA8 分支），反而更糟。所以按帧分级：
  ///   0xA0 设备信息查询 —— 不受认证影响，常发，既是 CAN 状态来源，也是认证自愈探针；
  ///   0xD0/0xB0 电量电池帧 —— 认证通过后由心跳立刻补发（_onAuthChanged → _kickBms）。
  /// 结果：CAN 一直在刷；电池最坏 2s 回来；都不用用户动手。
  void _tick() {
    if (!ble.ble.isConnected) return;
    final now = DateTime.now();
    // UI 心跳：每秒 setState 一次，让「数据过期 → 显示 --」能自动生效，
    // 也让用户看得出界面在跑（而不是停在最后一帧的假值上）
    if (_lastUiTickAt == null ||
        now.difference(_lastUiTickAt!) > const Duration(seconds: 1)) {
      _lastUiTickAt = now;
      if (mounted) setState(() {});
    }
    // ⓪ 子页面独占链路（读 256B 快捷指令 / 备份）时，首页不发任何帧。
    //    大帧要 14 个连续 notify 才收得全，掺进一个 0xD0[2] 就会把它切断，
    //    结果是「从快捷指令页回来电池卡住」。顺手清掉组包器残帧。
    ble.ble.pruneStaleFrames();
    if (ble.ble.pageBusy) return;
    // ① 电池信息：0xD0 [2] 取总览（官方 DEFAULT_INTERVAL_MS = 500）。
    //    **不看认证**——用户口径是「只要在首页就持续订阅」，认证没走完
    //    不能让电压/电流/温度停在最后一帧。
    //    1 秒一发：对齐「我的 → 电池状态」页那条实测可用的节奏（它 500ms），
    //    单帧 20B 一次，不会压死写队列。
    if (_bmsPollAt == null ||
        now.difference(_bmsPollAt!) > const Duration(seconds: 1)) {
      _bmsPollAt = now;
      _pollBms();
    }
    // ①' 冷启抢跑：一帧 0xD0 都还没收到时，前 12 秒每秒重开一次订阅。
    //    冷启那一发 [1] 经常被模块初始化吞掉，只靠后面的断流自愈要等 5 秒以上。
    if (_lastBmsAt == null &&
        now.isBefore(_bmsColdKickUntil) &&
        (_bmsColdKickAt == null ||
            now.difference(_bmsColdKickAt!) > const Duration(seconds: 2))) {
      _bmsColdKickAt = now;
      unawaited(ble.ble.rebuildBatterySub());
    }
    // ② 订阅自愈：两个判据取「或」——
    //    lost  = 5s 没收到 0xD0 帧（真断流）；
    //    frozen= 10s 收到帧但**值一个字节都没变**（僵尸帧，模块只回缓存）。
    //    后者是「进去一圈回来电池卡住」的真机制，光看收包时间永远发现不了。
    final bmsLost =
        _lastBmsAt == null || now.difference(_lastBmsAt!) > _bmsStale;
    final bmsFrozen =
        now.difference(_bmsSigAt) > const Duration(seconds: 10);
    if ((bmsLost || bmsFrozen) &&
        (_bmsRebuildAt == null ||
            now.difference(_bmsRebuildAt!) > const Duration(seconds: 3))) {
      _bmsRebuildAt = now;
      _bmsPollAt = now;
      _bmsSigAt = now;
      // 完整重建：先 0xC0[0] 退出调试接收态 → 隔 300ms → 0xD0[1] 重开订阅
      // → 0xD0[2] 取一帧。音量开关面板发过 0xC0 CAN 帧，若不先退出接收态，
      // 后面 [1] 会被模块忽略，订阅怎么重开都不生效。
      unawaited(ble.ble.rebuildBatterySub());
    }
    // ③ CAN 状态：2s 没有 0xA0 就主动查询（同样不看认证）。
    //    CAN1/2/3 位只在 0xA0 帧里；这帧回来还能顺带把认证补上。
    if (_lastA0At == null || now.difference(_lastA0At!) > _infoStale) {
      _lastA0At = now; // 先记时间：回包丢了也不会每 500ms 轰炸模块
      unawaited(ble.ble.queryInfo().catchError((Object _) {}));
    }
    // ④ 链路看门狗：12s 一个回包都没有 → 重置写队列并重连一次（60s 节流）。
    _linkWatchdog(now);
  }


  void _linkWatchdog(DateTime now) {
    if (BleService.otaBusy) return; // 刷写期间业务帧本来就被闸门丢，不能误判
    final base = _lastAnyRxAt ?? _bmsRebuildAt;
    if (base == null) return;
    if (now.difference(base) < _rxDead) return;
    if (_lastReconnectAt != null &&
        now.difference(_lastReconnectAt!) < _reconnectGap) {
      return;
    }
    _lastReconnectAt = now;
    _lastAnyRxAt = now; // 重置基准，避免反复触发
    // 只做软恢复：解锁写队列 + 补一次握手。绝不 disconnect——
    // 断链会清掉 configBytes / lastGauge，CAN 灯和 SOC 会瞬灭再亮。
    ble.ble.resetWriteChain();
    ble.ble.kickAuthIfNeeded();
  }

  /// 下拉刷新：重新拉一次设备状态（0xA0）+ 电量/续航（0xB0）+ BMS 总览（0xD0）。
  /// 常驻订阅在回首页时可能已经错过模块上报（刷机重连、模块省电停机），
  /// 所以这里按用户手势主动再取一次。
  Future<void> _pullRefresh() async {
    if (!ble.ble.isConnected) {
      _toast('未连接模块，请先在「设备」页连接');
      return;
    }
    // 先立刻重建订阅：refreshGauge/queryInfo 是串行 await，写链一卡就要等
    // 好几秒，用户会以为「下拉也没反应」。重建走独立锁，先发出去。
    _bmsColdKickAt = DateTime.now();
    _bmsColdKickUntil = DateTime.now().add(const Duration(seconds: 60));
    _startBms();
    _kickBms();
    unawaited(ble.ble.refreshGauge().catchError((Object _) {}));
    unawaited(ble.ble.queryInfo().catchError((Object _) {}));
    _lastAnyRxAt = DateTime.now();
    if (!mounted) return;
    _toast('状态已刷新');
    await Future<void>.delayed(const Duration(milliseconds: 600));
  }

  void _pollBms() {
    if (!ble.ble.isConnected) return; // 不看认证
    // 严格串行发送（不用可弃轮询）：[2] 是「取一帧」，每一帧都要真发出去。
    // 2.6.10 试过 TTL 作废，结果是作废帧被当成成功，失败计数被清零，
    // 自愈永远不触发 —— 电池反而更死。已经撤销。
    unawaited(
      ble.ble.send(Op.gaugeDisp, const [2]).catchError((Object _) {}),
    );
  }

  /// 设备信息帧刷新（0xA0 到达 / 启动时从缓存回填）
  void _onInfoTick() {
    if (mounted) setState(() {});
  }

  void _onFrame(({int type, Uint8List data}) f) {
    // 0xA0 设备信息帧带快捷项真实状态；0xB0 更新电量公里数模块
    // 收包时间戳：tick 据此判断订阅是否掉了
    _lastAnyRxAt = DateTime.now(); // 链路看门狗：任何回包都算活着
    if (f.type == Op.queryInfo) _lastA0At = DateTime.now();
    if (f.type == Op.gaugeDisp && f.data.length >= 4) {
      _lastBmsAt = DateTime.now();
    }
    if (f.type == Op.queryInfo && f.data.length >= 19) {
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
      // 值指纹：字节完全一致说明模块回的是同一份缓存（僵尸帧），
      // 只有真刷新才会改变至少一个字节。_bmsSigAt 供自愈判定用。
      final sig = String.fromCharCodes(f.data);
      if (sig != _bmsSig) {
        _bmsSig = sig;
        _bmsSigAt = DateTime.now();
      }
      final o = BatteryCodec.parse(f.data);
      if (o != null) {
        _bms = o;
        if (mounted) setState(() {});
      }
    }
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
            child: RefreshIndicator(
              color: R1Theme.pri,
              onRefresh: _pullRefresh,
              child: ble.ble.isConnected ? _connected() : _disconnected(),
            ),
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

  Widget _disconnected() {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      children: [
        // 未连接横幅：提示并可一键跳蓝牙页；下方宫格全部照常显示，
        // 依赖蓝牙的功能点击时统一提示先连接
        R1FadeIn(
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
        ),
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

  Widget _connected() {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      children: [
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
  String get _modelName {
    final cfg = ble.ble.configBytes;
    if (cfg == null || cfg.length < 3) return '';
    final byVin = _vinModel(_parseVin(cfg));
    if (byVin != null) return byVin;
    final t = _vehicleType(
        cfg[0], cfg.length > 22 ? cfg[22] : 0, cfg.length > 3 ? cfg[3] : 0);
    return t == '未识别' ? '' : t;
  }

  /// CAN 总线状态位（官方 byte23：bit0 CAN1、bit1 CAN2、bit2 CAN3、bit3 新车型）
  int get _canBits {
    // 读独立缓存：短帧/断链清 configBytes 都不会把三个点清零，
    // 这样 CAN 灯只会随真实状态变，不会来回跳。
    if (ble.ble.canBitsValid) return ble.ble.canBits;
    final cfg = ble.ble.configBytes;
    if (cfg == null || cfg.length < 24) return 0;
    return cfg[23];
  }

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
                child: Text(
                  ble.ble.isConnected
                      ? (model.isEmpty ? '车型未识别' : model)
                      : '未连接模块',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: R1Theme.main),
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
    final t = _lastBmsAt;
    return t != null && DateTime.now().difference(t) < _bmsCold;
  }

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

  /// 剩余续航双源：0xB0 的 remainRange 与 0xD0 的 rangeKm 是同一值
  String get _rangeText {
    if (_gaugeLive) {
      final r = ble.ble.lastGauge?.remainRange;
      if (r != null && r != '--' && r.trim().isNotEmpty) return r;
    }
    if (_bmsLive) {
      final r = _bms?.rangeKm;
      if (r != null && r != '--') return r;
    }
    return '-';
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
                      Text(_rangeText,
                          style: TextStyle(
                              fontSize: 28,
                              fontWeight: FontWeight.w800,
                              color: R1Theme.main)),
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

  /// 首页重新可见时的后台补拉：设备状态 + 电量续航快照 + 一帧 BMS。
  /// 完全静默（不像下拉刷新那样弹「状态已刷新」）。
  /// 常驻订阅（0xB0 / 0xD0 轮询）不在这里停订重订——重订的空窗就是
  /// 「从音量开关回首页电池信息中断」的根因；这里只补拉快照。
  DateTime? _lastSilentRefresh;

  Future<void> _silentRefresh() async {
    if (!mounted) return;
    // 只看连接，不看认证：0xD0/0xB0/0xA0 都是只读帧，
    // 模块不校验认证，App 也不该拿认证当开关（否则返回首页一个字节都不发）。
    if (!ble.ble.isConnected) return;
    // 1.5s 节流：路由返回 + tab 切换 + 认证恢复可能同时触发
    final now = DateTime.now();
    if (_lastSilentRefresh != null &&
        now.difference(_lastSilentRefresh!) <
            const Duration(milliseconds: 1500)) {
      return;
    }
    _lastSilentRefresh = now;
    try {
      await ble.ble.refreshGauge();
    } catch (_) {}
    unawaited(ble.ble.queryInfo().catchError((Object _) {}));
    if (!mounted) return;
    // 从任何页面回来都做一次完整重建（0xC0[0] → 0xD0[1] → 0xD0[2]）。
    // 音量开关面板退出会发 0xC0[0]，但那次是无响应写、可能丢；
    // 这里补一次带间隔的完整序列，订阅态一定被重新打开。
    unawaited(ble.ble.rebuildBatterySub());
    if (_bmsTimer == null || !_bmsTimer!.isActive) _startBms();
    _bmsSigAt = DateTime.now();
    _lastAnyRxAt = DateTime.now();
    if (mounted) setState(() {});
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
