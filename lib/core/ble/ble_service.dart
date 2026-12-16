/// BLE 连接层：扫描/连接 FFF0-FFF1、MTU、写无响应、帧收发
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../diag_log.dart';
import '../proto/adv_volume.dart';
import '../proto/battery.dart';
import '../proto/battery_cell.dart';
import '../proto/d933.dart';
import '../proto/frame.dart';
import '../proto/gauge_state.dart';
import '../proto/opcodes.dart';

class BleDeviceInfo {
  final String name;
  final String address;
  BleDeviceInfo(this.name, this.address);
}

enum BleState { idle, scanning, connecting, connected, disconnected }

/// 已缓存模块（握手成功过的设备）
class CachedDevice {
  final String address;
  final String name;
  final int lastUsed;
  const CachedDevice(this.address, this.name, this.lastUsed);

  Map<String, dynamic> toJson() =>
      {'address': address, 'name': name, 'lastUsed': lastUsed};
}

/// 模块默认蓝牙密码（官方小程序正式版 y()[0] = "1234"）。
/// 只在「本设备没有缓存密码」时静默试一次，不重复、不轮询。
const String kDefaultBleKey = '1234';

class BleService {
  static const String serviceUuid = '0000fff0-0000-1000-8000-00805f9b34fb';
  static const String charUuid = '0000fff1-0000-1000-8000-00805f9b34fb';

  /// 期望协商的 MTU（官方上限 247 → 单包 244B）
  static const int requestMtu = 247;

  /// 实际使用的分包字节数 = 协商 MTU - 3（官方 2F5BDAB4: chunkSize = mtu-3）
  int _chunkSize = 20;
  /// 协商 MTU-3 的原始值：BOOT 刷写照 2.2.16 口径用它（iOS 不强制 20B）
  int _chunkNegotiated = 20;
  int get chunkSize => _chunkSize;

  /// 全局写队列：同一时刻只允许一条业务帧占用 BLE 写特征。
  /// 小王源码 `writeChain` 同口径，避免 0xA0/0xA8/0x57 写链互相插入。
  Future<void> _writeChain = Future<void>.value();

  /// 写队列健康度：入队序号 / 已完成序号 / 连续失败次数。
  /// 无响应写在部分机型上会「不回回调」，`await ch.write()` 永远不返回，
  /// 整条 `_writeChain` 就此挂死——之后所有 0xD0/0xB0/0xA0 只是排队，
  /// 一帧都发不出去。收包路径是独立的，所以表现成「模块还在推 CAN、
  /// 但电池电压电流彻底冻住」，一冻就是几十分钟。
  int _txSeq = 0;
  int _txDone = 0;
  int _txFailStreak = 0;
  DateTime? _lastGattRecoverAt;

  /// UUID 归一化比较：兼容 16/32/128-bit 短格式与完整格式。
  /// 例如 'fff0' 与 '0000FFF0-0000-1000-8000-00805F9B34FB' 视为相等。
  static bool uuidEq(String a, String b) {
    String full(String s) {
      var v = s.replaceAll('-', '').toLowerCase();
      if (v.length == 4) {
        return '0000$v-0000-1000-8000-00805f9b34fb';
      }
      if (v.length == 8) {
        return '$v-0000-1000-8000-00805f9b34fb';
      }
      if (v.length == 32) {
        return '${v.substring(0, 8)}-${v.substring(8, 12)}-${v.substring(12, 16)}'
            '-${v.substring(16, 20)}-${v.substring(20)}';
      }
      return s;
    }

    return full(a) == full(b);
  }

  final ValueNotifier<BleState> state = ValueNotifier(BleState.idle);
  final ValueNotifier<String> deviceName = ValueNotifier('');
  final ValueNotifier<String> deviceAddress = ValueNotifier('');
  final ValueNotifier<bool> connected = ValueNotifier(false);

  /// 蓝牙密码认证是否通过（模块 0xA8 返回 1）。
  /// 认证未通过前模块不响应业务命令；UI 应显示「验证中」而非「已连接」。
  final ValueNotifier<bool> authenticated = ValueNotifier(false);

  /// D933 tlssc 开关全局状态：首页快捷项与「高级功能」页共用同一份
  /// （持久化 key `adv_sw_2`，任一侧切换两端同时刷新）
  static final ValueNotifier<bool> tlsscSwitch = ValueNotifier(false);
  final ValueNotifier<List<BleDeviceInfo>> scanResults =
      ValueNotifier(const []);
  final StreamController<({int type, Uint8List data})> _rxFrames =
      StreamController.broadcast();

  /// 原始 notify 字节流（含非 0x55 0x7F 帧，如 D933 裸返回；调试页/自动发送用）
  final StreamController<Uint8List> _rawFrames = StreamController.broadcast();

  /// 仅「没能解析成业务帧」的原始 notify 字节（调试页兜底显示用）。
  /// 已经进入 [_rxFrames] 的 chunk 不会再从这里重复发一次。
  final StreamController<Uint8List> _rawOnlyFrames =
      StreamController.broadcast();

  /// 0xA8 密码校验响应状态流：1=正确 0=错误 254/255=需要密码
  final StreamController<int> _authEvents = StreamController.broadcast();
  Stream<int> get authEvents => _authEvents.stream;

  /// 最近收到的原始 notify 帧 hex（调试定位用，最多留 8 条）
  final List<String> _recentRawHex = [];
  String get recentRawLog => _recentRawHex.join('  |  ');

  /// 带方向的收发调试日志（TX=发送 RX=接收，最多留 16 条，定位密码验证用）
  final List<String> _debugLog = [];
  String get debugLog => _debugLog.take(16).join('\n');
  void _logTx(List<int> bytes) {
    _debugLog.add('TX ${_hex(bytes)}');
    if (_debugLog.length > 16) _debugLog.removeAt(0);
  }

  void _logRx(List<int> bytes) {
    _debugLog.add('RX ${_hex(bytes)}');
    if (_debugLog.length > 16) _debugLog.removeAt(0);
  }

  // ===================== 遥测诊断（3.0.1/3.0.2） =====================
  //
  // 事件时间线统一走全局 [DiagLog]（内存 + 文件，杀进程不丢）；
  // 本类只保留按「方向:帧类型[:子命令]」的计数与状态头。

  /// 按「方向:帧类型[:子命令]」计数，如 TX:D0:2 / RX:D0 / TX:A8
  final Map<String, int> frameCounters = {};

  void diag(String event, [String? detail]) =>
      DiagLog.instance.log(event, detail);

  void _countFrame(String dir, int type, List<int> data) {
    String name;
    String? sub;
    switch (type) {
      case Op.gaugeDisp:
        name = 'D0';
        if (data.isNotEmpty) sub = data[0].toRadixString(16).toUpperCase();
        break;
      case Op.gaugeCell:
        name = 'D1';
        break;
      case Op.gaugeDcdc:
        name = 'D2';
        break;
      case Op.gaugeSub:
        name = 'B0';
        if (data.isNotEmpty) sub = data[0].toString();
        break;
      case Op.queryInfo:
        name = 'A0';
        break;
      case Op.bleKey:
        name = 'A8';
        break;
      case Op.custom:
        name = 'C0';
        if (data.length == 1) sub = data[0].toString();
        break;
      default:
        name = type.toRadixString(16).toUpperCase();
    }
    final key = '$dir:$name${sub == null ? '' : ':$sub'}';
    frameCounters[key] = (frameCounters[key] ?? 0) + 1;
  }

  /// 诊断页复制用的完整文本（环境 + 计数 + 事件日志）
  String diagReport({String? appVersion, String? buildNumber}) {
    final bmsAge = bmsAt == null
        ? '无'
        : '${DateTime.now().difference(bmsAt!).inMilliseconds}ms前';
    final rxAge = lastAnyRxAt == null
        ? '无'
        : '${DateTime.now().difference(lastAnyRxAt!).inMilliseconds}ms前';
    final buf = StringBuffer()
      ..writeln('==== R1al 遥测诊断 ${appVersion ?? ""}(${buildNumber ?? ""}) ====')
      ..writeln('生成: ${DateTime.now()}')
      ..writeln('连接=$connected 认证=$authenticated '
          'armed=$_telemetryArmed rebuilding=$_rebuilding '
          'exclusive=$_exclusive pageBusy=$pageBusy ota=$otaBusy '
          'boot=$isBootDevice')
      ..writeln('调试通道=$_debugChannelOpen gaugeRefs=$_gaugeRefs '
          '写失败连=$_txFailStreak bmsAt=$bmsAge 任意RX=$rxAge')
      ..writeln('---- 帧计数 ----');
    final keys = frameCounters.keys.toList()..sort();
    for (final k in keys) {
      buf.writeln('$k=${frameCounters[k]}');
    }
    buf.writeln('---- 事件日志（本次进程） ----');
    buf.write(DiagLog.instance.text);
    return buf.toString();
  }

  String _hex(List<int> bytes) => bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join(' ');

  /// 诊断用：提取主动断开（disconnect）的业务调用链。
  /// 冷启动「首次连接被拆」时，靠它区分是 verifyPassword 重连还是某个页面。
  String _callerTag() {
    try {
      final frames = <String>[];
      for (final l in StackTrace.current.toString().split('\n')) {
        final m =
            RegExp(r'([A-Za-z0-9_]+\.dart):(\d+)(?::\d+)?').firstMatch(l);
        if (m == null) continue;
        final fn =
            RegExp(r'\s([A-Za-z_$<>][A-Za-z0-9_$<>]*)\s*\(').firstMatch(l)?.group(1);
        frames.add(
            '${m.group(1)}:${m.group(2)}${fn == null ? "" : " $fn"}');
        if (frames.length >= 7) break;
      }
      return frames.isEmpty ? 'unknown' : frames.join(' <- ');
    } catch (_) {
      return 'stack-parse-fail';
    }
  }

  /// B0/D0 数值限频日志的上一条签名与时间（值不变时每 3s 也留一条心跳）。
  String? _lastB0ValSig;
  DateTime? _lastB0ValAt;
  String? _lastD0ValSig;
  DateTime? _lastD0ValAt;

  void _logB0Val(int sub, GaugeState g) {
    final now = DateTime.now();
    final sig = 'sub=$sub full=${g.hasFullFrame} soc=${g.batteryPercent} '
        'v=${g.cellVoltage} range=${g.remainRange} t=${g.batteryTemp} '
        'spd=${g.speed} gear=${g.gearLabel}';
    final changed = sig != _lastB0ValSig;
    if (changed ||
        _lastB0ValAt == null ||
        now.difference(_lastB0ValAt!) > const Duration(seconds: 3)) {
      diag('B0_VAL', '${changed ? "CHG" : "keep"} $sig');
      _lastB0ValSig = sig;
      _lastB0ValAt = now;
    }
  }

  void _logD0Val(int sub, BatteryOverview o) {
    final now = DateTime.now();
    final sig = 'sub=$sub soc=${o.soc} v=${o.voltage} a=${o.current} '
        't=${o.temp} range=${o.rangeKm}';
    final changed = sig != _lastD0ValSig;
    if (changed ||
        _lastD0ValAt == null ||
        now.difference(_lastD0ValAt!) > const Duration(seconds: 3)) {
      diag('D0_VAL', '${changed ? "CHG" : "keep"} $sig');
      _lastD0ValSig = sig;
      _lastD0ValAt = now;
    }
  }

  BluetoothDevice? _device;
  BluetoothCharacteristic? _txChar;
  StreamSubscription? _scanSub;

  /// 0xFFF1 特征 notify 订阅句柄。
  /// connect() 可能被 verifyPassword 重连 / OTA autoReconnect / 手动重连多次调用，
  /// 每次都对同一特征新 listen 而旧订阅不取消，会让 [_onNotify] 叠加执行：
  /// 同一帧被重复解析，_acc/_authEvents/_rxFrames/_a0ConfigCount 全部翻倍，
  /// 认证状态机抖动、跨设备串台。连接前必须取消旧订阅（P0 修复）。
  StreamSubscription<List<int>>? _notifySub;

  /// 远端断连监听：模块掉线/断电/重启时同步 connected=false
  StreamSubscription<BluetoothConnectionState>? _connSub;

  final FrameAccumulator _acc = FrameAccumulator();
  bool _handshakeRetried = false;

  /// 认证期间收到的 0xA0 配置帧计数（官方「160x2」认证成功判定）
  int _a0ConfigCount = 0;

  /// 认证窗口：连接后 20s 未完成 2×0xA0（或 0xA8=1）则判超时。
  /// 超时只置位给 UI 提示「可手动输入密码」，不自动弹密码框。
  final ValueNotifier<bool> authTimedOut = ValueNotifier<bool>(false);
  Timer? _authWindowTimer;

  /// 官方 readinessProbe：收到第 1 帧 0xA0 后 120ms 补发一次查询。
  Timer? _authProbeTimer;

  /// 0xA8=1 迟迟不来时（TSL9 静默接受）的兜底判定定时器
  Timer? _silentAcceptTimer;
  bool _authProbeSent = false;

  /// 最近一次收到的 0xA0 配置帧 payload（TSL9 76B 参数表），供首页开关/参数页读取
  Uint8List? configBytes;

  /// CAN1/2/3 连接位（0xA0 byte23）。
  ///
  /// 单独缓存而不是每次读 configBytes[23]：主动查询回包常常是 18~23B 的短帧，
  /// 根本没有 byte23；断链时 configBytes 还会被清空。两者都会让首页三个点
  /// 一会儿亮一会儿灭。这里只接受 >23B 的有效帧，断开也不清零。
  int canBits = 0;

  /// [canBits] 是否已由有效帧写入过（区分「从未收到」和「收到但三位都是 0」）
  bool canBitsValid = false;

  /// 迟滞输出 [canBits] 最近一次**实际变化**时刻（3.0.10 首页首锁判稳用）。
  /// 原始 byte23 会周期抖动，但只要迟滞输出没变就不刷新该时间。
  DateTime? canBitsChangedAt;

  /// CAN 位迟滞：变亮立即生效，变灭要连续 [kCanDownConfirm] 帧一致才认。
  ///
  /// 之前是整块覆盖，模块偶尔推一帧「部分位为 0」的未就绪配置帧，
  /// 三点就会瞬间灭一两个再亮回来，看起来就是「CAN 状态变来变去」。
  static const int kCanDownConfirm = 3;
  int _canBitsDownSeen = 0;
  int _canBitsDownStreak = 0;

  void _applyCanBits(int raw) {
    final bits = raw & 0x0F;
    if (!canBitsValid) {
      canBits = bits;
      canBitsValid = true;
      _canBitsDownSeen = 0;
      _canBitsDownStreak = 0;
      canBitsChangedAt = DateTime.now();
      return;
    }
    final before = canBits;
    // 新亮的位立即并入：车一通电就该亮，不能等确认
    canBits |= bits;
    final down = canBits & ~bits;
    if (down == 0) {
      _canBitsDownSeen = 0;
      _canBitsDownStreak = 0;
    } else {
      _canBitsDownSeen |= down;
      if (++_canBitsDownStreak >= kCanDownConfirm) {
        canBits &= ~_canBitsDownSeen;
        _canBitsDownSeen = 0;
        _canBitsDownStreak = 0;
      }
    }
    // 仅在迟滞输出真正改变（新亮并入 / 灭确认清除）时打点；
    // 偶发缺帧但未达灭确认时 canBits 不变，时间也不变。
    if (canBits != before) canBitsChangedAt = DateTime.now();
  }

  /// 最近一次 0xB0 车辆状态帧解析结果（首页电量模块/仪表盘共用缓存）
  GaugeState? lastGauge;

  /// 最近一次收到 0xB0 的时间（首页据此判断电量/续航是否已经断流）
  DateTime? lastGaugeAt;

  /// 模块 UID（0xA0 设备信息帧的 byte4..17，共 14B）。
  /// 官方 `51A3F9B0.getUid()` 同源；0xA4/0xA5/0xAD/0xAF/0xF0 都需要它。
  Uint8List? uid;

  /// 设备信息帧（0xA0）原样缓存，供离线状态展示
  Uint8List? deviceInfoFrame;

  /// 设备信息帧变化通知：收到新帧 / 从本地缓存回填时 +1。
  /// 页面靠它刷新「设备信息」区块（Tsl控制 连上不发命令，只能走缓存回填）。
  final ValueNotifier<int> deviceInfoTick = ValueNotifier<int>(0);

  /// 最近一次认证成功的设备信息（自动连接用）

  /// 最近一次 0xA8 响应的状态（verifyPassword 重连后等待认证结果用）
  int? _lastBleKeyStatus;

  /// 本次连接是否已经发过 0xA8；255 时避免和握手重复发送
  bool _authKeySentThisConnection = false;

  /// 本次连接是否已经被模块明确拒绝（0xA8=0）。
  /// 被拒绝后禁止再用 0xA0 配置帧误判为认证成功。
  bool _authRejected = false;

  /// 本次连接已经发出去过的密码（用于「缓存 → 1234」只各试一次）
  final Set<String> _triedKeys = <String>{};

  /// 本次连接最后发出的密码（0xA8=1 时入库）
  String _lastSubmittedKey = '';

  /// 本次连接被模块拒绝（0xA8=0）的那个密码值。
  /// 用于防止「同一串错密码」在静默接受兜底里被当成通过。
  String _rejectedKey = '';

  /// 用户在密码框确认后，待本次重连发送的密码。
  /// 只用于显式 verify，不参与自动连接，避免把旧密码发给另一台设备。
  String? _pendingPassword;

  /// 0xAF 激活指令的回包等待（null = 无人等）
  Completer<int>? _actWait;

  /// 最近一次 0xAF 激活状态（1 成功 / 0 校验失败 / 2 未激活）。
  /// 模块会主动上报 0xAF=02 告知未激活（官方小程序据此弹窗），
  /// 因此不能只在有人等待回包时才处理。
  final ValueNotifier<int?> activateStatus = ValueNotifier<int?>(null);

  /// 每次收到 0xAF 都发一个事件；ValueNotifier 对重复同值不通知，
  /// 激活结果必须用流，否则连续 02 无法驱动 UI。
  final StreamController<int> _activationEvents =
      StreamController<int>.broadcast();
  Stream<int> get activationEvents => _activationEvents.stream;

  /// verifyPassword 互斥锁：认证重连期间拒绝再次进入，
  /// 防「254/255 → 自动验证 → 断开重连 → 再 254/255」并发/递归死循环（iOS 实测）。
  bool _verifying = false;

  /// 最近一次连接握手（0xA0+0xA8）是否成功发出（认证判定辅助）
  bool handshakeOk = false;

  Stream<({int type, Uint8List data})> get rxFrames => _rxFrames.stream;
  Stream<Uint8List> get rawFrames => _rawFrames.stream;

  /// 只发「解析不出业务帧」的原始字节，供调试页兜底显示
  Stream<Uint8List> get rawOnlyFrames => _rawOnlyFrames.stream;

  bool get isConnected => connected.value;

  void dispose() {
    _scanSub?.cancel();
    _rxFrames.close();
    _rawFrames.close();
    _rawOnlyFrames.close();
    _flashReconnectTimer?.cancel();
    _authEvents.close();
  }

  /// 扫描前置检查：运行时权限 / BLE 支持 / 蓝牙开关
  /// 不满足时抛出可直接展示的中文原因（页面用 SnackBar 或文字提示）
  Future<void> ensureReady() async {
    // 就绪检查缓存（15s）：启动自动连接 / 蓝牙页进页 / 手动扫描都会调用，
    // 每次 adapterState 最多等 3s，是冷启动最容易被忽略的耗时点。
    final now = DateTime.now();
    final last = _readyAt;
    if (last != null && now.difference(last).inMilliseconds < 15000) return;
    if (Platform.isAndroid) {
      final scan = await Permission.bluetoothScan.status;
      final conn = await Permission.bluetoothConnect.status;
      // 广播权限（Android 12+ 独立运行时权限）：强制升级模式要用
      // BluetoothLeAdvertiser 模拟 FFKJ-BOOT，不申请的话原生侧只会回
      // 'location' 错误，永远开不起来（v1.78 补）。
      final adv = await Permission.bluetoothAdvertise.status;
      if (!scan.isGranted || !conn.isGranted || !adv.isGranted) {
        final res = await [
          Permission.bluetoothScan,
          Permission.bluetoothConnect,
          Permission.bluetoothAdvertise,
          Permission.locationWhenInUse,
        ].request();
        if (res[Permission.bluetoothScan] != PermissionStatus.granted) {
          throw '没有蓝牙扫描权限，请在系统设置里允许「附近的设备」';
        }
      }
    }
    if (!await FlutterBluePlus.isSupported) {
      throw '这台设备不支持低功耗蓝牙（BLE）';
    }
    final st = await FlutterBluePlus.adapterState
        .where((s) => s != BluetoothAdapterState.unknown)
        .first
        .timeout(const Duration(seconds: 3),
            onTimeout: () => BluetoothAdapterState.unknown);
    if (st == BluetoothAdapterState.off) throw '手机蓝牙没打开，请先在系统里打开蓝牙';
    if (st == BluetoothAdapterState.unauthorized) throw '系统未授权蓝牙，请到设置里允许';
    _readyAt = DateTime.now();
  }

  /// 开始扫描（Android 12+ 需已授权）
  Future<void> startScan() async {
    if (await FlutterBluePlus.isSupported == false) {
      state.value = BleState.idle;
      return;
    }
    state.value = BleState.scanning;
    scanResults.value = const [];
    // 先挂监听再启动：否则扫描已经开始、结果却在 await 之后才订阅，列表会一直是空的
    _scanSub?.cancel();
    _scanSub = FlutterBluePlus.scanResults.listen((results) {
      // 不再过滤空名字：部分机型未授扫描权限时 platformName 为空，
      // 过滤掉会表现为"一个设备都搜不到"，UI 层用地址兜底显示。
      // 官方 startBluetoothDevicesDiscovery({services:["FFF0"]})：只留广播里
      // 带 FFF0 的模块。不过滤会把已下电的旧 BOOT、其它厂商设备都留在列表里。
      // 蓝牙页「搜不到设备？显示全部蓝牙设备」可临时关掉这层过滤。
      final want = Guid(serviceUuid);
      scanResults.value = results
          .where((r) =>
              scanAllDevices || r.advertisementData.serviceUuids.contains(want))
          .map((r) =>
              BleDeviceInfo(r.device.platformName, r.device.remoteId.str))
          .toList();
    });
    try {
      // 必须 await：startScan 会校验权限/适配器，异常若不等就变成静默失败
      await FlutterBluePlus.startScan(
        timeout: const Duration(seconds: 20),
        withServices: scanAllDevices ? const [] : [Guid(serviceUuid)],
        androidScanMode: AndroidScanMode.lowLatency,
      );
      state.value = BleState.idle;
    } catch (e) {
      state.value = BleState.idle;
      rethrow;
    }
  }

  Future<void> stopScan() async {
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
  }

  /// 连接指定设备（connect 自带 mtu 参数）
  Future<void> connect(BleDeviceInfo info) async {
    _lastInfo = info;
    diag('CONN_START', '${info.name} ${info.address}');
    _handshakeRetried = false; // 每次连接都允许 2s 后补发握手
    _authKeySentThisConnection = false;
    _authRejected = false;
    _triedKeys.clear();
    _lastSubmittedKey = '';
    _rejectedKey = '';
    _lastBleKeyStatus = null;
    _a0ConfigCount = 0;
    state.value = BleState.connecting;
    deviceName.value = info.name;
    deviceAddress.value = info.address;
    try {
      BluetoothDevice? already = FlutterBluePlus.connectedDevices
          .where((d) => d.remoteId.str == info.address)
          .firstOrNull;
      BluetoothDevice device;
      if (already != null) {
        // iOS：系统可能缓存「已连接」但链路实际已失效（App 重开/自动重连场景），
        // 直接 connect 会秒连秒断。先强制断开，让链路从干净状态重建。
        if (already.isConnected) {
          diag('CONN_PRE_CLEANUP', '系统缓存仍显示已连接，先底层断开');
          try {
            await already.disconnect();
          } catch (_) {}
        }
        device = already;
      } else {
        device = BluetoothDevice(remoteId: DeviceIdentifier(info.address));
      }
      await device.connect(
          timeout: const Duration(seconds: 20), mtu: requestMtu);
      _device = device;
      // 协商后的真实 MTU 决定分包大小；拿不到就退回默认 23（→20B 负载）
      final negotiated = device.mtuNow;
      // 特控口径：mtu 默认 20，只有 Android 才 setBLEMTU(247)；
      // iOS 不做 MTU 协商，固定 20B 分包（大包会被模块静默丢弃）。
      final chunkAll =
          ((negotiated > 0 ? negotiated : 23) - 3).clamp(20, 244).toInt();
      // 2.2.16 口径（实测 BOOT 可刷）：全平台按协商 MTU 分包
      _chunkNegotiated = chunkAll;
      _chunkSize = Platform.isAndroid ? chunkAll : 20;

      // Android 上服务发现可能不完整：延迟 + 重试 3 次。
      // 提速：首轮 discoverServices 返回后先立即读 servicesList（多数机型此刻
      // 已就绪），只有读不到才退避重试——旧实现每轮固定等 300/600/900ms，
      // 等于每次连接白等 300ms。
      BluetoothService? service;
      for (var i = 0; i < 3 && service == null; i++) {
        await device.discoverServices();
        service = device.servicesList
            .where((s) => uuidEq(s.uuid.str128, serviceUuid))
            .firstOrNull;
        if (service == null) {
          await Future.delayed(Duration(milliseconds: 150 * (i + 1)));
          service = device.servicesList
              .where((s) => uuidEq(s.uuid.str128, serviceUuid))
              .firstOrNull;
        }
      }
      if (service == null) {
        final list =
            device.servicesList.map((s) => s.uuid.str128).toList().join(', ');
        throw Exception('未找到服务 FFF0，设备实际服务: [$list]');
      }
      final ch = service.characteristics
          .where((c) => uuidEq(c.uuid.str128, charUuid))
          .firstOrNull;
      if (ch == null) {
        final list = service.characteristics
            .map((c) => c.uuid.str128)
            .toList()
            .join(', ');
        throw Exception('未找到特征 FFF1，实际特征: [$list]');
      }
      _txChar = ch;
      await ch.setNotifyValue(true);
      // P0 修复：重连会叠加帧监听。connect() 被 verifyPassword 重连 / OTA
      // autoReconnect / 手动重连 / 切换设备多次调用，旧 onValueReceived 订阅
      // 不取消会与新增订阅叠加——同一帧被 _onNotify 重复处理（_acc 重复解析、
      // _authEvents/_rxFrames 重复发射、_a0ConfigCount 翻倍、跨设备串台）。
      await _notifySub?.cancel();
      _notifySub = ch.onValueReceived.listen(_onNotify);
      authenticated.value = false; // 认证未通过前不算完全连接
      // 计数与缓存必须按连接清零：官方 authSession 每次 connect 都 reset，
      // 否则第二次连接会拿上次的 0xA0 计数直接判「认证成功」。
      _a0ConfigCount = 0;
      _lastBleKeyStatus = null;
      connected.value = true;
      state.value = BleState.connected;
      // 远端被动断连监听（模块断电/掉线/重启）：flutter_blue_plus 不自动
      // 同步 connected，必须自己订阅 connectionState，否则断开后所有页面
      // 仍显示"已连接"（fbp-code:6 writeCharacteristic 失败才暴露）。
      await _connSub?.cancel();
      _connSub = device.connectionState.listen((st) {
        if (st == BluetoothConnectionState.disconnected) {
          _onRemoteDisconnected();
        }
      });
      // 统一遥测调度：连接成功即启动（不绑任何页面），断开即停。
      _startTelemetry();
      // 官方小程序连接后自动握手：0xA0 查询 + 250ms 后若本地存有密码则发 0xA8 校验。
      // 不做密码校验模块不响应任何业务命令（参数读取/快捷指令等全无响应）。
      // 缓存不在这里写：等认证通过（2×0xA0 / 0xA8=1）或 App 发起激活成功后写入。
      unawaited(_sendHandshake());
      _startAuthWindow();
    } catch (e) {
      diag('CONN_FAIL', '$e');
      authenticated.value = false;
      connected.value = false;
      state.value = BleState.disconnected;
      rethrow;
    }
  }

  void _onNotify(List<int> data) {
    final bytes = Uint8List.fromList(data);
    _logRx(bytes);
    _recentRawHex.add(_hex(bytes));
    if (_recentRawHex.length > 8) _recentRawHex.removeAt(0);
    _rawFrames.add(bytes);
    final frames = _acc.push(bytes);
    for (final f in frames) {
      _countFrame('RX', f.type, f.data);
      if (f.type == Op.activate && f.data.isNotEmpty) {
        // 0xAF 激活回包：01 成功 / 00 校验失败 / 02 未激活
        final st = f.data[0];
        activateStatus.value = st;
        _activationEvents.add(st);
        final w = _actWait;
        if (w != null && !w.isCompleted) w.complete(st);
      }
      if (f.type == Op.bleKey) {
        // 0xA8 密码校验响应：1=正确 0=错误 254=明确要求人工输入
        // 255=需要密码但本机未发送（→ 有存密码自动验证，无存密码由 UI 弹框）
        final status = f.data.isEmpty ? 255 : f.data[0];
        // 补试默认密码期间不向上层广播「密码错误」，避免弹窗抢在兜底之前
        var suppressAuthEvent = false;
        // 认证只在连接握手期判定；认证通过后偶发的 0xA8 不再降级状态。
        if (!authenticated.value && status == 1) {
          _setAuthenticated('168');
        } else if (status == 0) {
          // 密码被模块明确拒绝：立即撤销认证状态，禁止后续 0xA0 再误判；
          // 同时清掉本机缓存（1234 除外，免得把默认值也清掉反复重试）。
          _authRejected = true;
          _rejectedKey = _lastSubmittedKey;
          _pendingPassword = null;
          authenticated.value = false;
          _authWindowTimer?.cancel();
          _authProbeTimer?.cancel();
    _silentAcceptTimer?.cancel();
          // 密码被拒只影响写操作：不能掐掉电量订阅，否则界面从此停更
          if (_lastSubmittedKey != kDefaultBleKey) {
            unawaited(
                clearPasswordFor(_lastInfo?.address ?? deviceAddress.value));
          }
          // 还有没试过的候选（默认 1234）就先补试，别急着弹框：
          // 对齐小程序 handleBleKeyFailed 的「候选列表继续试」。
          if (!_triedKeys.contains(kDefaultBleKey)) {
            unawaited(_retryWithDefaultKey());
            suppressAuthEvent = true;
          }
        } else if (status == 254 && !authenticated.value) {
          // 254 同样是“未通过/需要人工密码”；先锁死本轮 0xA0 自动认证，
          // 等用户重新输入后由新连接重新握手。
          _authRejected = true;
          _pendingPassword = null;
          _authWindowTimer?.cancel();
          _authProbeTimer?.cancel();
    _silentAcceptTimer?.cancel();
          // 同上：254 也不能停订阅（用户口径：不管认证，首页一直订阅）
          unawaited(clearPasswordFor(_lastInfo?.address ?? deviceAddress.value));
        }
        if (status == 255 && !authenticated.value) {
          // 255 = 模块要求密码：先发本设备缓存密码，没有缓存再静默试默认 1234，
          // 两者都失败才交给 UI 弹框（对齐小程序 handleBleKeyResponse）。
          unawaited(_answerPasswordRequest());
        }
        if (!suppressAuthEvent) _authEvents.add(status);
        // 记录最近一次 0xA8 响应，供 verifyPassword 重连后取用
        _lastBleKeyStatus = status;
      } else if (f.type == Op.queryInfo) {
        // 官方 handleDeviceRuntimeProof：认证中收到 2 帧 0xA0 = 设备信息验证通过。
        // 第 1 帧后 120ms 补发一次查询（readinessProbe），凑满第 2 帧。
        _a0ConfigCount++;
        if (!_authProbeSent) {
          _authProbeSent = true;
          _authProbeTimer?.cancel();
    _silentAcceptTimer?.cancel();
          _authProbeTimer = Timer(const Duration(milliseconds: 120), () {
            if (connected.value && !authenticated.value) {
              unawaited(queryInfo());
            }
          });
        }
        // 配置帧缓存：≥18B 即缓存（uid 需 14B）。VIN/MAC/版本等字段
        // 由页面按长度可用性解析（官方 76B/178B 帧；短帧显示部分字段），
        // 放宽条件避免"仅 18~59B 帧时 configBytes 缺失、我的页全 --"。
        if (f.data.length >= 18) {
          // 只缓存「有效」配置帧：认证前设备会先推一帧配置区（byte18 起）全零的
          // 0xA0，如果拿它覆盖已经认证过、带真实配置的那帧，之后所有字段都变回零，
          // 表现为「连上了但信息全空 / 型号识别失败」。全零帧仍在无有效帧时接受，
          // 保证首帧能拿到 UID。
          final tailAllZero = f.data.skip(18).every((b) => b == 0);
          final hasRealTail = configBytes != null &&
              configBytes!.length > 18 &&
              configBytes!.skip(18).any((b) => b != 0);
          // UID 一致性：同一台设备的 UID 不会变。打开「接收全部 ID」后 CAN 洪流
          // 里偶发被解析成 0xA0 的伪帧、或模块在调试接收态重推的不完整配置帧，
          // 会带不同 UID，覆盖后首页 CAN2/CAN3 灯会无故熄灭。这类帧一律丢弃。
          final sameUid = uid == null ||
              (f.data[4] == uid![0] &&
                  f.data[10] == uid![6] &&
                  f.data[17] == uid![13]);
          if (!(tailAllZero && hasRealTail) && sameUid) {
            configBytes = Uint8List.fromList(f.data);
            // 只认带 byte23 的完整帧，短帧不得把 CAN 位清零
            if (f.data.length >= 24) _applyCanBits(f.data[23]);
          }
          // 3.0.2：CAN 判定全链路（仅完整帧），定位「未插线束却亮」。
          if (f.data.length >= 24) {
            diag('A0_CAN',
                'len=${f.data.length} raw=${f.data[23] & 0x0F} '
                'can=$canBits valid=$canBitsValid uid=$sameUid '
                'tailBlock=${tailAllZero && hasRealTail}');
          }
        }
        // 设备信息帧：byte4..17 = 14B UID（官方 getUid = buf.slice(4,18)）
        if (f.data.length >= 18) {
          deviceInfoFrame = Uint8List.fromList(f.data);
          uid = Uint8List.fromList(f.data.sublist(4, 18));
          deviceInfoTick.value++;
          // 每次收到 0xA0 都落盘（小王每次配置更新都 persistConfigCache）：
          // 只在 UID 变化时落盘会让「同设备刷完新固件」读到的永远是旧帧
          unawaited(cacheDeviceFrame(deviceInfoFrame!));
        }
        // 1.84 口径（《Boot刷写_修复逻辑》2.2.13）：TSL9 对正确密码静默接受，
        // 不回 0xA8 结果帧、往往只回 1 帧 0xA0；若要求"先发过 0xA8 才认证"，
        // App 会一直停在未认证态——模块接受 0x53 却静默丢弃所有 0x57（页 0 无 ACK）。
        // 因此首帧有效 0xA0（≥18B）即认证通过；0xA8=0 明确拒绝优先，拒绝后不再自动认证。
        if (f.data.length >= 18 && !authenticated.value && isBootDevice) {
          // BOOT：官方对「运行固件未就绪」的设备直接放行，不要求密码
          _setAuthenticated('boot-no-password');
        } else if (f.data.length >= 18 &&
            !authenticated.value &&
            (otaBootMode || (_authKeySentThisConnection && !_authRejected))) {
          // 必须「本轮已经发过 0xA8」才允许用 0xA0 判定认证：
          // 模块在校验密码前会先推配置帧，若只看 A0，就会在密码错误、
          // 甚至一次密码都没发的情况下被误判成已认证（假认证：显示已连接但指令发不出去）。
          // BOOT 刷写期间（otaBootMode）不看该前提也不看 _authRejected：
          // 2.2.16 实测口径是「首帧有效 0xA0 即认证」，未认证时模块会接受 0x53
          // 却静默丢弃所有 0x57（页 0 无 ACK）。
          _setAuthenticated('160x1');
        }
      } else if (f.type == Op.gaugeSub) {
        // 0xB0 车辆状态：全局缓存一份，首页电量模块直接读（仪表盘页独立解析）
        if (f.data.length >= 4) {
          final g = GaugeCodec.parse(f.data);
          lastGauge = g;
          lastGaugeAt = DateTime.now();
          // g.speed 是带格式的字符串，提取数值用于「是否在行驶」判定。
          final speedMatch =
              RegExp(r'-?\d+(?:\.\d+)?').firstMatch(g.speed.toString());
          final spd = double.tryParse(speedMatch?.group(0) ?? '') ?? 0;
          if (spd > 5) {
            _lastB0MotionAt = DateTime.now();
          }
          _logB0Val(f.data.isNotEmpty ? f.data[0] : -1, g);
        }
      } else if (f.type == Op.gaugeDisp) {
        // 0xD0 电池总览：全局唯一解析点（首页/电池页都只读 bms）
        final ov = BatteryCodec.parse(f.data);
        if (ov != null) {
          bms = ov;
          bmsAt = DateTime.now();
          bmsTick.value++;
          _noteD0Core(ov, bmsAt!);
          _logD0Val(f.data.isNotEmpty ? f.data[0] : -1, ov);
        } else {
          final n = (frameCounters['PARSE_NULL_D0'] =
              (frameCounters['PARSE_NULL_D0'] ?? 0) + 1);
          if (n == 1 || n % 20 == 0) {
            diag('D0_PARSE_NULL', 'len=${f.data.length} #$n');
          }
        }
      } else if (f.type == Op.gaugeCell) {
        // 0xD1 电芯：不定长，必须跨帧累积，state 放在本层
        final r = BatteryCellCodec.parse(f.data, cellState);
        if (r != null) {
          cellAt = DateTime.now();
          cellTick.value++;
        }
      } else if (f.type == Op.gaugeDcdc) {
        final d = DcdcCodec.parse(f.data);
        if (d != null) {
          dcdc = d;
          dcdcAt = DateTime.now();
          dcdcTick.value++;
        }
      }
      lastAnyRxAt = DateTime.now();
      _rxFrames.add((type: f.type, data: f.data));
    }
    // 调试通道 D9 查询的回包可能是裸帧（不带 55 7F 业务头）。
    // FrameAccumulator 会把这类字节丢掉；这里补一条合成 0xC0 帧，
    // 让调试页和音量面板都能看到 D9 3B/38 的实际回包。
    var synthesized = false;
    if (AdvD9Status.parse(bytes) != null) {
      final hasD9Frame = frames
          .any((f) => f.type == Op.custom && AdvD9Status.parse(f.data) != null);
      if (!hasD9Frame) {
        final body = (bytes.length >= 2 && bytes[0] == 0x07 && bytes[1] == 0xFE)
            ? bytes.sublist(2)
            : bytes;
        _rxFrames.add((
          type: Op.custom,
          data: Uint8List.fromList([0x07, 0xFE, ...body]),
        ));
        synthesized = true;
      }
    }
    // 兜底：这一批字节既没解析出业务帧、也没被 D9 合成，说明是调试通道的
    // 未知裸回包。单独发一条，让调试页能看见「模块到底回没回」，
    // 不与正常 RX 重复。
    if (frames.isEmpty && !synthesized) {
      _rawOnlyFrames.add(bytes);
    }
  }

  /// 测试注入原始 notify 字节（验证裸 D9 回包合成路径）
  @visibleForTesting
  void injectNotify(List<int> data) => _onNotify(data);

  /// 测试注入一帧（golden/单测用，不经过 BLE 通道）
  /// 测试钩子：模拟「本轮已经发出过一次密码」，
  /// 用于验证「发过密码后 0xA0 才可认证」与静默接受判定。
  @visibleForTesting
  void debugSimulateKeySent(String key) {
    _authKeySentThisConnection = true;
    _lastSubmittedKey = key;
    _triedKeys.add(key);
  }

  @visibleForTesting
  void emitFrame({required int type, required Uint8List data}) {
    _rxFrames.add((type: type, data: data));
    if (type == Op.queryInfo && data.length >= 60) {
      configBytes = Uint8List.fromList(data);
    }
  }

  /// 最近一次连接的设备（密码验证失败后自动重连用）
  BleDeviceInfo? _lastInfo;

  /// 统一发密码入口：记录本轮已试的密码，并挂上「静默接受」兜底判定。
  /// 所有密码都必须经这里发出，保证 [authenticated] 只会在真的发过密码后成立。
  Future<void> _submitKey(String key) async {
    _authKeySentThisConnection = true;
    _lastSubmittedKey = key;
    _triedKeys.add(key);
    _lastBleKeyStatus = null;
    await bleKey(key);
    _armSilentAccept();
  }

  /// TSL9 等型号对正确密码「静默接受」：只回 0xA0 设备信息，不回 0xA8=1。
  /// 发出密码 1.2s 后若既没被拒（0/254）、也没明确通过（1），
  /// 但确实收到过有效 0xA0，则视为密码已被接受。
  void _armSilentAccept() {
    _silentAcceptTimer?.cancel();
    _silentAcceptTimer = Timer(const Duration(milliseconds: 1200), () {
      if (!connected.value || authenticated.value) return;
      final st = _lastBleKeyStatus;
      if (st == 0 || st == 254) return; // 模块已明确拒绝，不能当通过
      // 刚被拒的同一串密码不能再被兜底判定为通过
      if (_rejectedKey.isNotEmpty && _rejectedKey == _lastSubmittedKey) return;
      if (_a0ConfigCount < 1) return; // 一帧设备信息都没收到，无法推断
      _setAuthenticated('168-silent');
    });
  }

  /// 缓存密码被模块拒绝后补试默认密码（对齐小程序 handleBleKeyFailed 候选列表）。
  /// 只补一次；仍失败则放开广播，由 UI 立刻弹「蓝牙密码错误」。
  Future<void> _retryWithDefaultKey() async {
    await Future.delayed(const Duration(milliseconds: 150));
    if (!connected.value || authenticated.value) return;
    if (isBootDevice) return;
    if (_triedKeys.contains(kDefaultBleKey)) return;
    await _submitKey(kDefaultBleKey);
  }

  /// 0xA8=255：模块要求密码。
  /// 有本设备缓存密码就发缓存，没有就静默试默认 1234；
  /// 两者都失败（0xA8=0）才会广播错误事件让 UI 弹框。
  Future<void> _answerPasswordRequest() async {
    if (_authKeySentThisConnection || _authRejected) return;
    if (!connected.value || authenticated.value) return;
    if (isBootDevice) return; // BOOT 不要密码
    final currentAddress = _lastInfo?.address ?? '';
    final pending = _pendingPassword;
    final saved = pending ??
        (currentAddress.isEmpty ? '' : await loadPasswordFor(currentAddress));
    _pendingPassword = null;
    final key = saved.isNotEmpty ? saved : kDefaultBleKey;
    if (_triedKeys.contains(key)) return;
    await _submitKey(key);
  }

  /// 连接后主动握手：0xA0 查询 → 200ms → 0xA8 密码帧。
  /// 候选顺序：显式验证密码（_pendingPassword）→ 本设备缓存 → 默认 1234。
  /// 默认值只试一次，失败即弹框；不再有「没发密码就显示已连接」的假认证。
  /// 2s 后若模块连 0xA8 都没回，补发一次同一密码（覆盖 iOS notify 延迟）。
  Future<void> _sendHandshake() async {
    handshakeOk = false;
    try {
      await queryInfo();
      if (isBootDevice) {
        // TSL6/8/9-BOOT：引导固件没有密码校验，查一次设备信息即可
        handshakeOk = true;
        _armTelemetry('BOOT免密');
        return;
      }
      // 先等第一帧 0xA0 回来，拿到当前设备地址后再判断缓存密码归属；
      // 否则 queryInfo 只代表写入成功，_lastInfo 可能还是空的/上一台设备的。
      await Future.delayed(const Duration(milliseconds: 200));
      final pending = _pendingPassword;
      final stored = await loadPasswordFor(_lastInfo?.address ?? '');
      final key = (pending != null && pending.isNotEmpty)
          ? pending
          : (stored.isNotEmpty ? stored : kDefaultBleKey);
      _pendingPassword = null;
      if (connected.value && !_authRejected && !_triedKeys.contains(key)) {
        await _submitKey(key);
      }
      handshakeOk = true;
      if (!_handshakeRetried) {
        _handshakeRetried = true;
        await Future.delayed(const Duration(seconds: 2));
        // 只有「模块完全没回应 0xA8」才补发；明确拒绝过就不再骚扰
        if (connected.value &&
            !authenticated.value &&
            !_authRejected &&
            _lastBleKeyStatus == null) {
          await _submitKey(key);
        }
      }
    } catch (_) {
      // 握手失败不阻断连接，页面读取时会再次触发；标记供调试/认证判定参考
    }
  }

  /// 连接后开启 20s 认证窗口（小程序 authTimeout=20s）。
  /// 刷写期间（otaBusy）不起窗口也不计时：闸门会挡掉握手 0xA0，
  /// 计时只会弹「验证超时」误报（刷写照常成功的假警报）。
  void _startAuthWindow() {
    if (otaBusy) return;
    _authWindowTimer?.cancel();
    _authProbeTimer?.cancel();
    _silentAcceptTimer?.cancel();
    _authProbeSent = false;
    _a0ConfigCount = 0;
    authTimedOut.value = false;
    _authWindowTimer = Timer(const Duration(seconds: 20), () {
      if (!connected.value || authenticated.value || otaBusy) return;
      authTimedOut.value = true;
    });
  }

  /// 认证通过统一入口：置位、停计时、写设备缓存、再启动业务订阅。
  /// 业务订阅（0xB0）必须在认证之后，否则未认证时发 0xB0 会诱发 0xA8=254。
  void _setAuthenticated(String reason) {
    if (authenticated.value) return;
    // 本轮模块认可的密码入库，下次连接直接复用（对齐小程序 _saveBleKey）
    final ok = _lastSubmittedKey;
    if (ok.isNotEmpty && !isBootDevice) {
      unawaited(savePasswordFor(
          _lastInfo?.address ?? deviceAddress.value, ok));
    }
    _authRejected = false;
    authenticated.value = true;
    authTimedOut.value = false;
    _authWindowTimer?.cancel();
    _authProbeTimer?.cancel();
    _silentAcceptTimer?.cancel();
    unawaited(rememberCurrentDevice());
    _maybeStartGauge();
    _armTelemetry('认证通过');
  }

  /// 认证成功后才允许写「已缓存设备」，避免未认证/连错的设备污染缓存。
  Future<void> rememberCurrentDevice() async {
    final info = _lastInfo;
    if (info == null) return;
    // BOOT 引导态只是刷写中转，不进缓存/last_device：
    // 否则下次自动重连会一直停在 Boot，正常模块反而连不上。
    if (isBootDevice) return;
    await saveDevice(info.address, info.name);
    await cacheDevice(info.address, info.name);
  }

  // ================= 按设备 id 存密码 =================
  // 键 = 蓝牙名称下方那串 id（iOS 为 CoreBluetooth UUID，Android 为 MAC）。
  // 之前只有一条全局 ble_password，且要求「上次认证地址 == 当前地址」才自动发，
  // 所以两个模块来回切换时每次都要重新输密码。
  static const _prefPwdMap = 'ble_passwords_by_id_v1';

  static String _idKey(String address) => address.trim().toUpperCase();

  static Future<Map<String, String>> _pwdMap() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefPwdMap);
    if (raw == null || raw.isEmpty) return <String, String>{};
    try {
      return (jsonDecode(raw) as Map)
          .map((k, v) => MapEntry('$k', '$v'));
    } catch (_) {
      return <String, String>{};
    }
  }

  /// 取某台设备的密码；旧版单条全局密码在同地址时自动迁移过来。
  static Future<String> loadPasswordFor(String address) async {
    if (address.isEmpty) return '';
    final m = await _pwdMap();
    final hit = m[_idKey(address)];
    if (hit != null && hit.isNotEmpty) return hit;
    final last = await loadDevice();
    if (last != null && _idKey(last.address) == _idKey(address)) {
      final legacy = await loadPassword();
      if (legacy.isNotEmpty) {
        await savePasswordFor(address, legacy);
        return legacy;
      }
    }
    return '';
  }

  static Future<void> savePasswordFor(String address, String key) async {
    if (address.isEmpty || key.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final m = await _pwdMap();
    m[_idKey(address)] = key;
    await prefs.setString(_prefPwdMap, jsonEncode(m));
    // 同步旧字段：设置页/旧逻辑仍读它展示「当前密码」
    await prefs.setString('ble_password', key);
  }

  static Future<void> clearPasswordFor(String address) async {
    final prefs = await SharedPreferences.getInstance();
    final m = await _pwdMap();
    m.remove(_idKey(address));
    await prefs.setString(_prefPwdMap, jsonEncode(m));
  }

  /// 当前蓝牙密码（默认 1234），供设置页读写
  static Future<String> loadPassword() async {
    final prefs = await SharedPreferences.getInstance();
    // 无存储返回空串：弹窗不预填、握手不自动发（避免把默认 1234 当密码发出去）
    return prefs.getString('ble_password') ?? '';
  }

  static Future<void> savePassword(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ble_password', key);
  }

  static Future<void> clearPassword() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('ble_password');
  }

  /// 已缓存设备：握手成功过的模块（按最近使用排序，最多 5 台）
  static const _prefCache = 'cached_devices_v1';
  static const int _maxCached = 5;

  static Future<List<CachedDevice>> loadCachedDevices() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefCache);
    if (raw == null || raw.isEmpty) {
      // 兼容旧版单条记录
      final mac = prefs.getString('last_device_mac');
      if (mac != null && mac.isNotEmpty) {
        return [
          CachedDevice(mac, prefs.getString('last_device_name') ?? '', 0)
        ];
      }
      return const [];
    }
    try {
      final list = jsonDecode(raw) as List;
      final out = <CachedDevice>[];
      for (final e in list) {
        final m = (e as Map).cast<String, dynamic>();
        final addr = (m['address'] as String?) ?? '';
        if (addr.isEmpty) continue;
        out.add(CachedDevice(addr, (m['name'] as String?) ?? '',
            (m['lastUsed'] as num?)?.toInt() ?? 0));
      }
      out.sort((a, b) => b.lastUsed.compareTo(a.lastUsed));
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 缓存（已存在则刷新名称与使用时间并置顶）
  static Future<void> cacheDevice(String address, String name) async {
    if (address.isEmpty) return;
    final list = await loadCachedDevices();
    list.removeWhere((d) => d.address.toLowerCase() == address.toLowerCase());
    list.insert(
        0, CachedDevice(address, name, DateTime.now().millisecondsSinceEpoch));
    if (list.length > _maxCached) list.removeRange(_maxCached, list.length);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _prefCache, jsonEncode([for (final d in list) d.toJson()]));
    // 同步旧字段，保持「最近设备」语义
    await prefs.setString('last_device_mac', address);
    await prefs.setString('last_device_name', name);
  }

  static Future<void> removeCachedDevice(String address) async {
    final list = await loadCachedDevices();
    list.removeWhere((d) => d.address.toLowerCase() == address.toLowerCase());
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _prefCache, jsonEncode([for (final d in list) d.toJson()]));
    if (prefs.getString('last_device_mac')?.toLowerCase() ==
        address.toLowerCase()) {
      await prefs.remove('last_device_mac');
      await prefs.remove('last_device_name');
    }
    // 只清这台设备的密码，其它模块的缓存密码保留
    await clearPasswordFor(address);
  }

  static Future<void> clearCachedDevices() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefCache);
    await prefs.remove('last_device_mac');
    await prefs.remove('last_device_name');
  }

  /// 记住最近认证成功的模块（MAC + 名称），供下次自动连接
  static Future<void> saveDevice(String address, String name) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_device_mac', address);
    await prefs.setString('last_device_name', name);
  }

  static Future<BleDeviceInfo?> loadDevice() async {
    final prefs = await SharedPreferences.getInstance();
    final mac = prefs.getString('last_device_mac');
    if (mac == null || mac.isEmpty) return null;
    return BleDeviceInfo(prefs.getString('last_device_name') ?? '', mac);
  }

  static Future<void> clearDevice() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('last_device_mac');
    await prefs.remove('last_device_name');
  }

  /// 自动连接上次认证成功的模块：扫描 → 按 MAC 匹配 → connect（存有密码时握手自动认证）。
  /// 返回是否找到并触发连接；找不到不抛错（UI 保持列表）。
  /// ⚠️ 次数闸（v1.30）：自动重连最多 _maxAutoAttempts 次，之后停止，
  /// 避免「认证判定不过 → 断开重连」死循环；手动 connect 成功后重置。
  static const int _maxAutoAttempts = 2;
  int _autoAttempts = 0;

  /// 自动连接缓存设备（按最近使用顺序，v1.78 提速版）。
  /// 提速策略：
  ///  1) 系统层仍保留链路（App 回前台 / 被保活）→ 直接 connect，完全不扫描；
  ///  2) 扫描结果一变就试连，不再固定等 500ms 才检查一次；
  ///  3) 命中后立即 stopScan，让射频独占，避免扫描与建链抢带宽；
  ///  4) 地址对不上时按名称兜底（iOS 重装 / 换机后 remoteId 可能变更）；
  ///  5) connect 返回即视为成功，认证在后台继续，不阻塞启动提示。
  Future<bool> autoConnect() async {
    if (_userHandsOn) return false;
    if (connected.value || _autoConnecting) return false;
    if (_autoAttempts >= _maxAutoAttempts) return false;
    final cached = await loadCachedDevices();
    if (cached.isEmpty) return false;
    _autoConnecting = true;
    _autoAttempts++;
    try {
      // —— 快速路径：系统已连着缓存设备，直接建 GATT 链路，省掉整轮扫描 ——
      final sysConnected = FlutterBluePlus.connectedDevices
          .map((d) => BleDeviceInfo(d.platformName, d.remoteId.str))
          .toList();
      final fast = _matchCached(cached, sysConnected);
      if (fast != null && !connected.value) {
        _debugLog.add('autoConnect 命中系统已连设备 ${fast.address}，跳过扫描');
        await connect(fast);
        return true;
      }

      await startScan();
      // 轮询 60ms：旧实现固定等 500ms 才检查一次，命中后还要再等下一轮；
      // 现在广播一到就连，平均省 300~400ms。
      final deadline = DateTime.now().add(const Duration(milliseconds: 5000));
      BleDeviceInfo? hit;
      while (DateTime.now().isBefore(deadline) && !connected.value) {
        hit = _matchCached(cached, scanResults.value);
        if (hit != null) break;
        await Future.delayed(const Duration(milliseconds: 60));
      }
      // 命中即停扫：扫描一直在跑会和建链抢射频（旧实现要等到 20s 扫描超时）
      await stopScan();
      if (hit == null || connected.value) return hit != null;
      await connect(hit);
      return true;
    } catch (_) {
      return false;
    } finally {
      _autoConnecting = false;
    }
  }

  /// 缓存匹配：先按地址精确匹配；只有「缓存里就一台设备」时才按名称兜底
  /// （普通用户单模块，iOS 重装/换机 remoteId 变了还能找回来）。
  /// 缓存有多台时禁用名称兜底：开发测试多台同名模块，兜底会连错。
  /// 返回扫描/系统结果里排最前的一台，保证「最近使用」优先。
  static BleDeviceInfo? _matchCached(
      List<CachedDevice> cached, List<BleDeviceInfo> found) {
    for (final d in cached) {
      final m = found
          .where((r) => r.address.toLowerCase() == d.address.toLowerCase())
          .firstOrNull;
      if (m != null) return m;
    }
    if (cached.length == 1) {
      for (final d in cached) {
        if (d.name.isEmpty) continue;
        final m = found
            .where((r) => r.name.toLowerCase() == d.name.toLowerCase())
            .firstOrNull;
        if (m != null) return m;
      }
    }
    return null;
  }

  /// 命中后的认证跟进（后台执行，不阻塞「已自动连接」提示）。
  /// 4s 内没认证成功 → 自动断开重连验证一次（verifyPassword 自带互斥锁）。
  /// 手动连接成功时重置自动尝试计数（v1.30）
  Timer? _flashReconnectTimer;

  /// 刷写成功 / 模块重启后的自动重连缓存设备。
  /// 模块重启需要几秒（刷写还会先进 BOOT 再回主固件），立刻连必失败，
  /// 所以每 4s 试一次、最多 10 次（约 40s 覆盖重启窗口），连上即停。
  void scheduleAutoReconnect() {
    _flashReconnectTimer?.cancel();
    _userHandsOn = false; // 刷写是用户主动发起的，但重连必须允许自动路径
    resetAutoAttempts();
    var tries = 0;
    _flashReconnectTimer =
        Timer.periodic(const Duration(seconds: 4), (t) async {
      tries++;
      if (connected.value || tries > 10) {
        t.cancel();
        return;
      }
      _autoAttempts = 0; // 每轮重置次数闸，避免被 _maxAutoAttempts 卡死
      try {
        await autoConnect();
      } catch (_) {}
    });
  }

  void resetAutoAttempts() => _autoAttempts = 0;

  /// 用户手动接管连接：阻止自动重连干扰（点击设备/已手动连接后置位）
  void markUserConnect() => _userHandsOn = true;

  /// 是否处于用户手动接管状态（自动路径验证失败静默等待，手动路径才弹框）
  bool get userHandsOn => _userHandsOn;

  bool _autoConnecting = false;
  bool _userHandsOn = false;

  /// 就绪检查时间戳缓存（见 ensureReady，15s 内复用结果）
  DateTime? _readyAt;

  /// 已存密码（免弹窗判断）
  /// 当前连接的是不是 BOOT 引导固件（TSL6-BOOT / TSL8-BOOT / TSL9-BOOT）。
  /// 官方：BOOT 没有密码流程，点击即连并提示「处于升级模式」。
  bool get isBootDevice {
    final n = (_lastInfo?.name ?? deviceName.value).trim().toUpperCase();
    return n.contains('BOOT');
  }

  /// 发送通道是否就绪（诊断用）
  bool get txReady => _txChar != null;

  /// 验证蓝牙密码（供 UI 输入后调用）。
  /// ⚠️ 模块认证状态机（韩文源码注释实证 + v1.18~1.21 多轮实证）：
  /// 每个连接只在「连接后 250ms 窗口内」接受一次 0xA8 认证；
  /// 同一连接里稍后补发的 0xA8 一律被忽略（表现为无响应）。
  /// 因此**验证 = 保存密码 + 自动断开重连**：重连握手会在窗口内发出刚存的密码，
  /// 模块回 1=正确 / 0=错误 / 254/255=需要密码 / 无响应=null。
  /// 返回 1=正确（已存本地）/ 0=错误 / 254/255=需要密码 / -1=输入无效 / null=重连后仍无响应。
  Future<int?> verifyPassword(String key) async {
    // 互斥锁：认证重连进行中时拒绝再次进入，防 254/255→自动验证→重连 死循环
    if (_verifying) return null;
    _verifying = true;
    try {
      return await _verifyPasswordInner(key);
    } finally {
      _verifying = false;
    }
  }

  Future<int?> _verifyPasswordInner(String key) async {
    final code = key.trim();
    _debugLog.add('verify 入参 "$key" → 规范化 "$code" (${code.length}位)');
    // 模块只认 4 位密码（韩文源码强制 4 位）；非 4 位直接拒绝，避免模块静默
    if (code.length != 4) return -1;
    final info = _lastInfo;
    if (info == null) return -1;
    _debugLog.add('verify 重连，让握手在窗口内认证...');
    // 不在入口就入库：密码只有在模块返回 0xA8=1 / 静默接受后
    // 才由 _setAuthenticated 写入，避免把错密码缓存下来反复自动发。
    await disconnect();
    // iOS CoreBluetooth 断开后立即重连常失败/时序不稳（认证窗口错过 → 反复重连），
    // 给系统释放连接的时间再重连。
    await Future.delayed(const Duration(milliseconds: 800));
    // 清空旧认证状态，避免读到上一连接的残留
    _lastBleKeyStatus = null;
    _a0ConfigCount = 0;
    _pendingPassword = code;
    try {
      await connect(info);
    } catch (e) {
      _pendingPassword = null;
      _debugLog.add('verify 重连失败: $e');
      return -2;
    }
    // 认证成功判定（对齐官方小程序源码）：
    //  ① 0xA8 结果帧 = 1 → 成功
    //  ② 0xA8 结果帧 = 0 → 密码错误（模块明确拒绝）
    //  ③ 0xA8 结果帧 = 254/255 → 需要密码（模块未接受，交给 UI）
    //  ④ 收到 2 次 0xA0 配置帧（opcode 160）→ 设备信息验证通过 = 认证成功
    // 超时 20s（对齐官方 sendBleKeyCheck 的 2e4 超时）。
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    int? status;
    while (DateTime.now().isBefore(deadline)) {
      if (authenticated.value) {
        status = 1;
        break;
      }
      final s = _lastBleKeyStatus;
      if (s == 0) {
        // 缓存密码被拒但默认密码还没试过：等兜底结果，别急着判失败
        if (!_triedKeys.contains(kDefaultBleKey)) {
          await Future.delayed(const Duration(milliseconds: 100));
          continue;
        }
        status = 0;
        break;
      }
      if (s == 1) {
        status = 1;
        break;
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }
    _debugLog.add('verify 重连认证结果: $status (A0配置帧x$_a0ConfigCount)');
    if (status == 1) {
      _setAuthenticated('verify');
    }
    if (status == 0 || status == null) {
      // 密码错 / 完全无响应：清这台设备的缓存密码，避免下次连接自动发错密码
      await clearPasswordFor(info.address);
    }
    return status; // 1 成功 / 0 错误 / null 无响应 / 255 需要密码
  }

  /// 发送业务帧（0x55 0x7F 封装 + 按协商 MTU 分包）。
  ///
  /// 2.2.14 对齐小王源码传输层：
  /// - 全局写队列串行，防止 0xA0 / 0xA8 / 0x57 互相插入；
  /// - FFF1 同时支持 write 与 writeNoResponse 时，优先用带响应写，让模块
  ///   的 BLE 接收缓冲有流控（第 4 页 4KB 扇区边界最容易吃这个亏）；
  /// - 单 chunk 失败重试 10 次、间隔 30ms（官方 E=10）。
  /// OTA 刷写独占链路（特控口径：刷写期间不做任何业务轮询）。
  /// 首页每 500ms 的 0xD0、仪表 0xB0 订阅会在页数据分包之间插入，
  /// 模块按 0x55 帧头解析时会被打断 → 整页丢弃 → 等超时才算失败。
  static bool otaBusy = false;

  /// 刷写对象是 BOOT 引导区：写路径改用带响应写（对齐官方小程序）。
  /// 运行固件保持 false，写方式与超时都不变。
  static bool otaBootMode = false;

  /// 调试通道（0xC0）是否处于「接收态」。
  ///
  /// 音量开关面板进入时会发 `0xC0[1]` 打开接收、退出时发 `0xC0[0]` 关闭。
  /// 关闭帧是无响应写，可能丢；一旦丢了，模块会一直停在接收全部 CAN 的
  /// 调试态，此后 0xD0/0xB0 的请求得不到正常应答 —— 这正是「进音量开关
  /// 再退回首页，电池信息卡住不动」的直接原因。这里记状态，供首页兜底补发。
  bool _debugChannelOpen = false;

  /// 调试通道是否还处于接收态（供页面兜底判断）
  bool get debugChannelOpen => _debugChannelOpen;

  /// 蓝牙页「搜不到设备？」入口：true 时扫描不再按 FFF0 过滤，显示全部蓝牙设备。
  /// 默认 false；每次手动点「开始扫描」都会复位成默认过滤。
  static bool scanAllDevices = false;

  // ===================== 统一遥测调度（3.0.0） =====================
  //
  // 设计口径：**全世界只有这一个地方发轮询帧**。
  // 首页、电池页、任何页面都只读下面的缓存，一律不许自己发 0xD0 / 0xA0。
  //
  // 为什么这么改：2.6.6~2.7.4 一直在「多入口 + 重建 + 自愈」上打补丁，
  // 首页每秒发一帧、电池页每 500ms 发三帧（还在自己 await）、冷启抢跑再发一帧，
  // 全部挤进同一条 _writeChain；一帧超时（3×1200ms）就把后面的帧全堵死，
  // 队列破 8 帧弃链、BLE 栈拒绝新写、连续 3 帧失败 → GATT 重连 →
  // 界面卡住 5~10 秒。看症状像「订阅丢了」，实际是**我们自己在抢通道**。
  // 收敛成单一调度器之后，帧率恒定、物理上不可能积压。

  /// 电池总览（0xD0）最近一次解析结果
  BatteryOverview? bms;

  /// 最近一次收到 0xD0 的时间
  DateTime? bmsAt;

  /// 电池总览更新通知
  final ValueNotifier<int> bmsTick = ValueNotifier<int>(0);

  /// 电芯累积状态（0xD1 是不定长数组，必须跨帧累积，所以放在这里全局一份）
  CellState cellState = BatteryCellCodec.createState();

  /// 最近一次收到 0xD1 的时间
  DateTime? cellAt;

  /// 电芯更新通知
  final ValueNotifier<int> cellTick = ValueNotifier<int>(0);

  /// DC-DC（0xD2）
  DcdcFrame? dcdc;
  DateTime? dcdcAt;
  final ValueNotifier<int> dcdcTick = ValueNotifier<int>(0);

  /// 最近一次收到**任何**业务帧的时间（看门狗输入）
  DateTime? lastAnyRxAt;

  Timer? _telemetry;
  DateTime? _nextBmsAt;
  DateTime? _nextCellAt;
  DateTime? _nextDcdcAt;
  DateTime? _nextInfoAt;
  DateTime? _nextGaugeAt;
  DateTime? _lastTeleTxAt;

  // 3.0.10 冷启首显 A0 短 burst：仅每次连接放行后的一小段窗口内把 A0 提到
  // ~500ms 一拍（优先级介于 D0 与 B0 之间），快速凑齐完整帧 / CAN 灭确认；
  // 窗口或帧数耗尽即恢复 2s 稳态周期。仅本连接首次 rebuild 启动，
  // 进出页面触发的后续 rebuild 不再重复 burst，避免无谓增加写负载。
  DateTime? _infoBoostUntil;
  int _infoBurstLeft = 0;

  /// 连续多少拍 0xD0 没回来（自愈判据，唯一的一条）
  DateTime? _bmsRescueAt;

  // ---- 0xD0 订阅选举（3.0.4 诊断：对齐小王 batteryHub）----
  // 首页 index=3000ms 一次 [2]；电池页 battery=500ms；多 holder 取最小间隔。
  // 首页不再周期发 [3]/[4]，它们只在电池页对应标签可见时附加，避免子命令
  // 来回切换让这版固件的总览一直返回缓存快照。
  final Map<String, int> _d0Holders = {};
  int _d0IntervalMs = 3000;
  bool _batteryVisible = false;
  int _batteryTab = 0;
  DateTime? _lastD0StartAt;

  // D0 冻结探针：电压/电流/SOC/续航主值签名与最近变化时刻。
  String? _lastD0CoreSig;
  DateTime? _lastD0CoreChangeAt;
  // B0 近期是否在行驶（速度>5），用于区分「停车静止」与「行驶中 D0 被冻」。
  DateTime? _lastB0MotionAt;
  DateTime? _lastD0KickAt;
  bool _d0KickPending = false;
  DateTime? _d0KickAt;
  Timer? _d0KickTimer;
  // kick 后进入短时高频 burst（500ms [2]），模拟电池页连续请求，
  // 因为实测单次 D0[1] 后若回到 1s/3s 慢节拍，模块仍可能停在旧缓存。
  DateTime? _d0BurstUntil;

  // 本连接是否真的用过 0xC0 通道（发过 [1] 或具体 CAN 帧）。
  // 冷启动没开过就不再无脑发 C0[0]（小王 canHub 只在真有 holder 时才发）。
  bool _c0UsedThisConn = false;

  // 最近一次 C0[0] 真正写成功的时刻。模块退出 CAN 透传后有数百 ms 的
  // CAN 位抖动/聚合恢复窗口，紧贴其后的 D0[1] 起始帧可能被吞，重建前补足。
  DateTime? _lastC0CloseAt;

  /// 握手让路闸门（3.0.1）。
  ///
  /// 3.0.0 在 connect 成功的同一拍就以 500ms 高频发 0xD0[1/2/3/4]+0xB0，
  /// 而此时密码握手（0xA0→0xA8）往往还没完成。模块在未认证态不回 0xD0，
  /// 早期版本还出现过认证前业务帧诱发 0xA8=254、把自动认证锁死的问题，
  /// 结果是后面一直发、模块一直丢，表现为冷启电池彻底不动。
  ///
  /// 因此调度器启动后先静默，直到：认证通过 / BOOT 免密放行 / 3s 兜底。
  /// 3s 兜底保证「不管认证」的口径——认证失败或没有密码，最多让 3 秒，
  /// 之后照样持续订阅，不会被认证永久卡住。
  bool _telemetryArmed = false;
  Timer? _armFallback;

  /// 遥测让路放行（认证通过 / BOOT 免密 / 3s 兜底）的时刻；
  /// 首页车型/CAN 首锁以它为业务就绪基准，避免把认证握手耗时算进稳定窗。
  DateTime? telemetryArmedAt;

  /// 重建订阅序列进行中（0xC0[0]→等→[1]→等→[2]），期间 pump 不抢发。
  bool _rebuilding = false;
  int _rebuildToken = 0;

  /// pump 被闸门挡住的原因（只在变化时记日志，避免 250ms 刷一条）
  String? _lastPumpBlock;

  /// 5s 周期心跳日志时间（即使被闸门挡住也记录，便于看卡死时长）
  DateTime? _lastHbAt;

  int _sumCounters(String prefix) => frameCounters.entries
      .where((e) => e.key.startsWith(prefix))
      .fold<int>(0, (a, e) => a + e.value);

  /// 闸门：独占期间调度器完全静默（刷写、256B 读写、认证握手）
  bool _exclusive = false;

  /// 是否处于独占（业务侧只读判断）
  bool get exclusive => _exclusive;

  /// 当前是否有独占类操作在跑（含页面持有的兜底口径）
  bool get telemetryBlocked => _exclusive || pageBusy || otaBusy;

  /// 进入独占事务。
  ///
  /// 三步走，少一步就会撞：
  /// 1) 置位，调度器下一拍不再发新帧；
  /// 2) 等写链排空（已经排队的帧写完）；
  /// 3) 再静默 [quiet]，让上一帧的**回包**也落地
  ///    （0xD0 回包约 100~200B，5~10 个 notify，100ms 内到，给 400ms 富余）。
  /// 2.7.3 只做了第 1 步，所以偶尔还是撞。
  Future<void> beginExclusive(String tag, {int quiet = 400}) async {
    holdPage();
    _debugLog.add('独占开始：$tag');
    diag('EXCL_BEGIN', tag);
    _exclusive = true;
    try {
      await _writeChain;
    } catch (_) {}
    await Future<void>.delayed(Duration(milliseconds: quiet));
  }

  /// 退出独占事务（幂等；页面 dispose 和 finally 都可以调）
  void endExclusive() {
    if (!_exclusive) return;
    _exclusive = false;
    _debugLog.add('独占结束');
    diag('EXCL_END');
    releasePage();
    // 快捷指令/备份等大帧独占结束：把 D0 节拍拉回，并在节流允许时补一次
    // D0[1] 起始，避免返回首页后模块总览仍停在独占前的旧缓存。
    if (_d0Holders.isNotEmpty && _telemetryArmed && connected.value) {
      _nextBmsAt = null;
      _maybeStartD0('excl-end');
    }
    // 立刻补一拍，页面退出后不用等满 250ms
    _telemetryPump();
  }

  void _startTelemetry() {
    _telemetry?.cancel();
    _armFallback?.cancel();
    _nextBmsAt = null;
    _nextCellAt = null;
    _nextDcdcAt = null;
    _nextInfoAt = null;
    _nextGaugeAt = null;
    _lastTeleTxAt = null;
    _bmsRescueAt = null;
    _telemetryArmed = false;
    _rebuilding = false;
    _lastPumpBlock = null;
    _lastD0StartAt = null;
    _c0UsedThisConn = false;
    telemetryArmedAt = null;
    _infoBoostUntil = null;
    _infoBurstLeft = 5;
    _resetD0FreezeProbe();
    _electD0Interval();
    _rebuildToken++;
    diag('TELE_START');
    _telemetry = Timer.periodic(
        const Duration(milliseconds: 250), (_) => _telemetryPump());
    // 认证/BOOT 放行通常 1s 内完成；3s 兜底保证认证失败也不会饿死订阅。
    _armFallback = Timer(const Duration(seconds: 3), () {
      _armTelemetry('握手3s兜底');
    });
    _telemetryPump();
  }

  /// 握手让路结束：认证通过 / BOOT 免密 / 3s 超时兜底，三选一（只生效一次）。
  void _armTelemetry(String reason) {
    if (_telemetryArmed) return;
    if (!connected.value) return;
    _telemetryArmed = true;
    _armFallback?.cancel();
    _armFallback = null;
    telemetryArmedAt = DateTime.now();
    diag('TELE_ARM', reason);
    unawaited(rebuildGaugeSession(reason).catchError((Object _) {}));
  }

  void _stopTelemetry() {
    _telemetry?.cancel();
    _telemetry = null;
    _armFallback?.cancel();
    _armFallback = null;
    _telemetryArmed = false;
    _rebuilding = false;
    _rebuildToken++;
    diag('TELE_STOP');
  }

  /// 完整重建 0xD0 电池快照会话（3.0.1 收敛为唯一重建入口）：
  ///
  /// `0xC0[0]`×2 退出可能残留的调试接收态（音量面板/调试页会进该态，
  /// 无响应 release 帧丢失时模块会一直停在里面，忽略 0xD0）→ 250ms
  /// → `0xD0[1]` 开快照订阅 → 120ms → `0xD0[2]` 立即取一帧。
  ///
  /// 触发时机：握手放行（冷启/重连）、音量面板退出、连续 4s 收不到 0xD0
  /// 的自愈。用 [_rebuildToken] 让旧序列在断开/新连接后自动作废，
  /// [_rebuilding] 让周期 pump 在序列期间不抢写链。
  Future<void> rebuildGaugeSession(String reason,
      {bool? forceCloseC0}) async {
    if (!connected.value || otaBusy) {
      diag('REBUILD_SKIP', '$reason（未连接/OTA）');
      return;
    }
    if (_exclusive || pageBusy) {
      // 大帧事务（快捷指令/备份）占用写链，不抢；4s 自愈会在结束后重试。
      diag('REBUILD_DEFER', '$reason（页面独占）');
      return;
    }
    final token = ++_rebuildToken;
    _rebuilding = true;
    // 3.0.4：只有本连接真的用过 0xC0（或调用方强制：音量退出/rescue/手动）
    // 才发 C0[0]。冷启动认证放行时没开过调试通道，小王 canHub 也不会发 [0]。
    final closeC0 = forceCloseC0 ?? _c0UsedThisConn;
    diag('REBUILD_BEGIN', '$reason c0=$closeC0');
    var ok = false;
    try {
      if (closeC0) {
        for (var i = 0; i < 2; i++) {
          try {
            await send(Op.custom, const [0]);
          } catch (e) {
            diag('REBUILD_ERR', 'C0#$i $e');
          }
          if (token != _rebuildToken || !connected.value) return;
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
        await Future<void>.delayed(const Duration(milliseconds: 180));
      } else {
        // 未进调试接收态：不发 C0[0]，仅给写链/模块一个短间隔再开 D0 快照。
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      if (token != _rebuildToken || !connected.value) return;

      // C0 关闭保护窗口：距最后一次 C0[0] 写成功不足 450ms 时补足等待，
      // 避免 D0[1] 落在模块退出 CAN 透传的抖动/聚合恢复期而被忽略——
      // 实测该窗口内发起的 D0 会话会让模块长期只回旧缓存。
      final closedAt = _lastC0CloseAt;
      if (closedAt != null) {
        final waitMs =
            450 - DateTime.now().difference(closedAt).inMilliseconds;
        if (waitMs > 0) {
          diag('REBUILD_C0_GRACE', 'wait=${waitMs}ms reason=$reason');
          await Future<void>.delayed(Duration(milliseconds: waitMs));
          if (token != _rebuildToken || !connected.value) return;
        }
      }

      try {
        await send(Op.gaugeDisp, const [1]);
      } catch (e) {
        diag('REBUILD_ERR', 'D0[1] $e');
      }
      if (token != _rebuildToken || !connected.value) return;
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (token != _rebuildToken || !connected.value) return;

      try {
        await send(Op.gaugeDisp, const [2]);
        ok = true;
      } catch (e) {
        diag('REBUILD_ERR', 'D0[2] $e');
      }
      if (token != _rebuildToken || !connected.value) return;

      final now = DateTime.now();
      _lastTeleTxAt = now;
      final d0Iv = _d0Holders.isEmpty ? 3000 : _d0IntervalMs;
      _nextBmsAt = now.add(Duration(milliseconds: d0Iv));
      _nextCellAt = now.add(const Duration(milliseconds: 1200));
      _nextDcdcAt = now.add(const Duration(milliseconds: 2000));
      // 3.0.10：仅本连接首次重建启动一次性 A0 快速窗口（首拍 450ms），
      // 让车型/CAN 完整帧与「灭 3 连」在 1~2s 内收敛；之后 pop/excl/rescue
      // 触发的重建窗口已过期，回到 2s 稳态，不重复增加写负载。
      if (_infoBurstLeft > 0 && _infoBoostUntil == null) {
        _infoBoostUntil = now.add(const Duration(seconds: 5));
        diag('INFO_BOOST_BEGIN', 'left=$_infoBurstLeft');
      }
      final inInfoBoost = _infoBurstLeft > 0 &&
          _infoBoostUntil != null &&
          now.isBefore(_infoBoostUntil!);
      _nextInfoAt =
          now.add(Duration(milliseconds: inInfoBoost ? 450 : 2000));
      // B0 首拍 1500ms → 700ms，加快首页 SOC/速度首显；稳态 1500ms 周期不变。
      _nextGaugeAt = now.add(const Duration(milliseconds: 700));
      _bmsRescueAt = now;
      _lastD0StartAt = now;
      diag('REBUILD_DONE', '$reason ok=$ok iv=${d0Iv}ms');
    } finally {
      if (token == _rebuildToken) _rebuilding = false;
    }
  }

  /// 一拍：最多发一帧。四个时钟各走各的，谁到点发谁，永不并发。
  void _emitHb(DateTime now, String? block) {
    if (_lastHbAt != null &&
        now.difference(_lastHbAt!) < const Duration(seconds: 5)) {
      return;
    }
    _lastHbAt = now;
    final bmsAge = bmsAt == null
        ? '-'
        : '${now.difference(bmsAt!).inMilliseconds}';
    final rxAge = lastAnyRxAt == null
        ? '-'
        : '${now.difference(lastAnyRxAt!).inMilliseconds}';
    diag('HB',
        'block=${block ?? "-"} armed=$_telemetryArmed bmsAge=${bmsAge}ms '
        'rxAge=${rxAge}ms txD0=${_sumCounters("TX:D0")} '
        'rxD0=${_sumCounters("RX:D0")} rxB0=${_sumCounters("RX:B0")} '
        'rxA0=${_sumCounters("RX:A0")}');
  }

  void _telemetryPump() {
    if (!connected.value) return;
    final now = DateTime.now();
    // 闸门状态机：只在「挡住原因」变化时记一条日志，诊断页能看出卡在哪。
    String? block;
    if (otaBusy) {
      block = 'ota';
    } else if (_exclusive) {
      block = 'exclusive';
    } else if (pageBusy) {
      block = 'pageBusy';
    } else if (!_telemetryArmed) {
      block = 'wait-arm';
    } else if (_rebuilding) {
      block = 'rebuild';
    }
    _emitHb(now, block);
    if (block != null) {
      if (_lastPumpBlock != block) {
        _lastPumpBlock = block;
        diag('PUMP_BLOCK', block);
      }
      return;
    }
    if (_lastPumpBlock != null) {
      diag('PUMP_RESUME', _lastPumpBlock!);
      _lastPumpBlock = null;
    }
    // 帧间静默：一帧 20B 拆包 + 模块消化，220ms 足够，也留出回包窗口
    if (_lastTeleTxAt != null &&
        now.difference(_lastTeleTxAt!) <
            const Duration(milliseconds: 220)) {
      return;
    }
    final d0Active = _d0Holders.isNotEmpty;
    // 冻结探针：帧一直在回、但行驶中总览主值长期不变时，补发一次 D0[1]
    // 验证「[1] 触发刷新」假设；本拍不再发其他帧。
    if (d0Active && _maybeKickFrozenD0(now)) return;
    // 自愈：有 D0 订阅者且连续 4 秒完全收不到 0xD0 → 完整重建。
    // rescue 强制带 C0[0]：模块可能残留在音量/调试接收态，单发 [1] 会被忽略。
    if (d0Active &&
        (bmsAt == null ||
            now.difference(bmsAt!) > const Duration(seconds: 4)) &&
        (_bmsRescueAt == null ||
            now.difference(_bmsRescueAt!) > const Duration(seconds: 4))) {
      _bmsRescueAt = now;
      // 是否发 C0[0] 由本连接是否真用过调试通道决定（_c0UsedThisConn）：
      // 快捷指令等大帧独占并不会打开 C0，不应误发调试关闭帧。
      unawaited(rebuildGaugeSession('rescue').catchError((Object _) {}));
      return;
    }
    List<int>? sub;
    // A0 是否到点 / 是否处于冷启首显快速窗口（3.0.10）。
    final infoDue =
        _nextInfoAt == null || now.isAfter(_nextInfoAt!);
    final infoFast = infoDue &&
        _infoBurstLeft > 0 &&
        _infoBoostUntil != null &&
        now.isBefore(_infoBoostUntil!);
    // [4]DCDC 仅电池页「概览」标签需要；[3]电芯仅「电芯」标签需要。
    // 首页不再混发这些子命令，避免模块总览在不同数据源间切换而返回旧缓存。
    if (_batteryVisible &&
        _batteryTab == 0 &&
        (_nextDcdcAt == null || now.isAfter(_nextDcdcAt!))) {
      sub = const [4];
      _nextDcdcAt = now.add(const Duration(seconds: 4));
    } else if (_batteryVisible &&
        _batteryTab == 1 &&
        (_nextCellAt == null || now.isAfter(_nextCellAt!))) {
      sub = const [3];
      _nextCellAt = now.add(const Duration(seconds: 2));
    } else if (d0Active &&
        (_nextBmsAt == null || now.isAfter(_nextBmsAt!))) {
      sub = const [2];
      final inBurst = _d0BurstUntil != null && now.isBefore(_d0BurstUntil!);
      final gap = inBurst ? 500 : _d0IntervalMs;
      _nextBmsAt = now.add(Duration(milliseconds: gap));
    } else if (infoFast) {
      // 冷启首显：有限次数的 A0 快速查询，排在 B0 之前（D0 分支仍更优先）。
      _infoBurstLeft--;
      _nextInfoAt = now.add(const Duration(milliseconds: 500));
      _lastTeleTxAt = now;
      diag('INFO_BURST', 'left=$_infoBurstLeft');
      unawaited(send(Op.queryInfo, const []).catchError((Object _) {}));
      return;
    } else if (_gaugeRefs > 0 &&
        !_gaugeSuspended &&
        (_nextGaugeAt == null || now.isAfter(_nextGaugeAt!))) {
      // 0xB0 保活也收进同一个节拍器。原来它有自己的 1500ms Timer，
      // 是第二条独立写链，和 0xD0 抢 GATT —— 合并后全项目只有这一个 Timer 发帧。
      _nextGaugeAt = now.add(const Duration(milliseconds: 1500));
      _lastTeleTxAt = now;
      unawaited(send(Op.gaugeSub, const [1]).catchError((Object _) {}));
      return;
    } else if (infoDue) {
      _nextInfoAt = now.add(const Duration(seconds: 2));
      _lastTeleTxAt = now;
      unawaited(send(Op.queryInfo, const []).catchError((Object _) {}));
      return;
    }
    if (sub == null) return;
    _lastTeleTxAt = now;
    unawaited(send(Op.gaugeDisp, sub).catchError((Object _) {}));
  }

  /// 页面独占链路：子页面正在读写大帧（256B 快捷指令 / 备份）时，
/// 首页心跳必须停下来，否则首页每秒一次的 0xD0[2] 会把大帧的
/// 14 个连续 notify 切断——结果是大帧读不全、0xD0 也被吞。
  int _pageHold = 0;
  DateTime? _pageHoldAt;

  /// 是否处于页面独占（超过 60s 视为异常未释放，自动失效，避免首页永久停摆）
  bool get pageBusy {
    if (_pageHold <= 0) return false;
    final at = _pageHoldAt;
    if (at != null && DateTime.now().difference(at).inSeconds > 60) {
      return false;
    }
    return true;
  }

  void holdPage() {
    _pageHold++;
    _pageHoldAt = DateTime.now();
  }

  void releasePage() {
    if (_pageHold > 0) _pageHold--;
    if (_pageHold == 0) _pageHoldAt = null;
  }

  /// 清掉组包器里的残帧（半截大帧会持续吞掉后续 0xD0 帧）
  void pruneStaleFrames() => _acc.pruneIfIdle();

  /// 发送一帧。
  ///
  /// ⚠️ 2.6.10 曾加过 [ttl]「排队过期作废」，2.6.11 已彻底撤销：
  /// 作废帧会走到成功回调里把 `_txFailStreak` 清零，写通道明明已经堵死，
  /// 失败计数却永远归零 → GATT 自愈永不触发 → 轮询帧全部作废、一帧都发不出去，
  /// 表现为「电池获取到一次就再也不动，下拉也不动」。这个机制必须先撤掉。
  Future<void> send(int type, List<int> data) async {
    if (otaBusy) {
      if (otaBootMode) {
        // BOOT 严格照抄 2.2.16（实测可刷）：只丢高频电量轮询，
        // 其余帧照发。2.6.0 收紧成「只放行 OTA 五帧」后 BOOT 页 0 必失败。
        if (type == Op.gaugeDisp || type == Op.gaugeSub) {
          return Future<void>.value();
        }
      } else {
        // 运行固件：保持 2.6.0 的独占口径（只放行 OTA 五帧），行为不变
        const otaTypes = {
          OpOta.prepare,
          OpOta.start,
          OpOta.page,
          OpOta.verify,
          OpOta.done,
        };
        if (!otaTypes.contains(type)) return Future<void>.value();
      }
    }
    final ch = _txChar;
    if (ch == null) throw Exception('未连接');
    // 调试通道（0xC0）接收态跟踪：只在会话真正开始/结束时改。
    // 音量面板退出时若 release 帧丢失，模块会一直停在「接收全部 CAN」态，
    // 之后 0xD0/0xB0 的请求全部石沉大海，首页电池就永久卡住。
    // 记下状态，首页断流时可以补一次 release 兜底。
    final isChanCtl = type == Op.custom && data.length == 1;
    if (isChanCtl && data[0] == 1) _debugChannelOpen = true;
    // 3.0.4：[1] 或具体 CAN 帧（如 D933）都算「用过调试通道」；
    // [0] 关闭在真正写成功后的回调里清标志，写失败保留以便 rescue 兜底。
    if (type == Op.custom && data.isNotEmpty && data[0] != 0) {
      _c0UsedThisConn = true;
    }
    _countFrame('TX', type, data);
    final frame = TslFrame.encode(type, data);
    _logTx(frame);
    final parts = TslFrame.split(frame, otaBootMode ? _chunkNegotiated : _chunkSize);
    // 业务帧防堵：队列里压着 8 帧以上还没写完，说明写通道已经堵死。
    // 不重置的话，订阅帧会永远排在那条挂死的链后面，而且越积越多，
    // 就算后面恢复了也要几十秒才轮到最新帧——这就是「电池卡住」的真凶。
    // 这里直接弃链、从当前帧重开；刷写期间（otaBusy）绝不做这个判断。
    if (!otaBusy && _txSeq - _txDone > 8) {
      _writeChain = Future<void>.value();
      _txDone = _txSeq;
    }
    final my = ++_txSeq;
    final previous = _writeChain;
    final task = previous.then((_) async {
      await _writeParts(ch, parts);
    }).then<void>((_) {
      if (my > _txDone) _txDone = my;
      _txFailStreak = 0;
      // 真正写成功后才认为调试通道已关闭；丢了就保持 true 等兜底补发。
      if (isChanCtl && data[0] == 0) {
        _debugChannelOpen = false;
        _c0UsedThisConn = false;
        _lastC0CloseAt = DateTime.now();
        // 3.0.12：C0 关闭后模块 CAN 控制器要重新枚举（实测 raw 7→1/0→5→7，
        // 中断 1~3.4s，车机侧表现为闪断/重启）。这里立刻打一轮 A0 短 burst，
        // 主动把模块问起来加速枚举，缩短中断窗口。
        _infoBoostUntil = DateTime.now().add(const Duration(seconds: 5));
        _infoBurstLeft = 8;
        _nextInfoAt = null;
        diag('INFO_BURST_KICK', 'reason=c0-close');
      }
    }, onError: (Object e, StackTrace st) {
      if (my > _txDone) _txDone = my;
      if (!otaBusy) {
        // 连续写不出去 = GATT 通道失效，必须重建连接（不是「没收到回包」）
        ++_txFailStreak;
        diag('TX_FAIL',
            '0x${type.toRadixString(16)} streak=$_txFailStreak $e');
        if (_txFailStreak >= 3) {
          _txFailStreak = 0;
          _requestGattRecover();
        }
      }
      Error.throwWithStackTrace(e, st);
    });
    _writeChain =
        task.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return task;
  }

  /// 写通道连续失败：重建 GATT 连接（20s 节流）。
  /// 和「多久没收到回包」无关——只由真正的写失败触发，不会因为模块
  /// 只是安静就把连接掐掉（掐连接会清 configBytes/lastGauge，界面瞬灭）。
  void _requestGattRecover() {
    if (otaBusy || !connected.value) return;
    final now = DateTime.now();
    if (_lastGattRecoverAt != null &&
        now.difference(_lastGattRecoverAt!) < const Duration(seconds: 20)) {
      return;
    }
    final addr = deviceAddress.value;
    if (addr.isEmpty) return;
    _lastGattRecoverAt = now;
    _debugLog.add('连续写失败，重建 GATT 连接');
    diag('GATT_RECOVER', '连续写失败，断开重连');
    unawaited(() async {
      try {
        await disconnect();
        await autoReconnect(addr, timeout: const Duration(seconds: 20));
      } catch (_) {}
    }());
  }

  Future<void> _writeParts(
      BluetoothCharacteristic ch, List<List<int>> parts) async {
    // 写方式严格照抄 2.2.16（实测 BOOT 可刷完且校验通过）：无响应写。
    // 2.2.14 试过带响应写，BOOT 页 0 被回 0 拒绝，已回退；不要再改回去。
    final withoutResponse = ch.properties.writeWithoutResponse;
    if (otaBusy && !_otaWriteLogged) {
      _otaWriteLogged = true;
      _debugLog.add('OTA 写路径：parts=${parts.length} '
          '首包=${parts.isEmpty ? 0 : parts.first.length}B '
          'writeType=${withoutResponse ? 'writeNoResponse' : 'write'}'
          '（${otaBootMode ? 'BOOT 2.2.16 口径' : '运行固件'}）');
    }
    // ⚠️ 刷写路径（otaBusy）保持 2.2.16 原口径：10 次重试、不加超时，一行不改。
    //    业务帧才加超时：无响应写可能永不回调，不设上限就会把整条写链挂死。
    final isOta = otaBusy;
    final maxAttempts = isOta ? 10 : 3;
    const txTimeout = Duration(milliseconds: 1200);
    for (var pi = 0; pi < parts.length; pi++) {
      final part = parts[pi];
      Object? lastErr;
      for (var attempt = 0; attempt < maxAttempts; attempt++) {
        try {
          final w = ch.write(part, withoutResponse: withoutResponse);
          if (isOta) {
            await w;
          } else {
            await w.timeout(txTimeout);
          }
          lastErr = null;
          break;
        } catch (e) {
          lastErr = e;
          final s = e.toString().toLowerCase();
          if (s.contains('not connected') ||
              s.contains('10006') ||
              s.contains('disconnect')) {
            rethrow;
          }
          // 2.2.16 实测口径：单包重试间隔 2ms
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      }
      if (lastErr != null) throw lastErr;
    }
  }

  static bool _otaWriteLogged = false;

  /// 查询设备信息（0xA0）
  Future<void> queryInfo() => send(Op.queryInfo, const []);

  /// 可弃的设备信息查询（名称保留，实现已改为严格发送）。
  ///
  /// 2.6.10 的 TTL 作废机制已撤销：作废帧会被记成成功、清零失败计数，
  /// 让写通道的自愈彻底失效。所有轮询帧现在都真发出去。
  Future<void> queryInfoPoll() => send(Op.queryInfo, const []);

  /// 发一帧 0xAF 并等回包（null = 超时/未连接）
  Future<int?> sendActivation(List<int> payload,
      {Duration wait = const Duration(milliseconds: 600)}) async {
    if (!connected.value) return null;
    final c = Completer<int>();
    _actWait = c;
    try {
      await send(Op.activate, payload);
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

  /// 把最近一次设备信息帧存到本地。
  /// 官方这部分数据来自服务器（`fun=getinfo`），本工程断网运行，
  /// 因此把「仅用于展示/激活」的设备信息在本地留一份，重开 App 也能看到 UID。
  static Future<void> cacheDeviceFrame(Uint8List f) async {
    if (f.length < 18) return;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('last_device_frame',
          f.map((b) => b.toRadixString(16).padLeft(2, '0')).join());
    } catch (_) {}
  }

  /// 读取本地缓存的设备信息帧（无缓存返回 null）
  static Future<Uint8List?> loadCachedDeviceFrame() async {
    try {
      final p = await SharedPreferences.getInstance();
      final hex = p.getString('last_device_frame');
      if (hex == null || hex.length < 36 || hex.length.isOdd) return null;
      final out = Uint8List(hex.length ~/ 2);
      for (var i = 0; i < out.length; i++) {
        final v = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
        if (v == null) return null;
        out[i] = v;
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  /// 启动时把上次缓存的设备信息帧回填到内存。
  ///
  /// `cacheDeviceFrame` 只负责落盘，过去没有任何地方调用 `loadCachedDeviceFrame`，
  /// 等于只写不读——重开 App（或 Tsl控制 连上后不发任何命令）时 `deviceInfoFrame`
  /// 一直是 null，页面上的设备信息就永远是空的。
  Future<void> restoreCachedDeviceInfo() async {
    if (deviceInfoFrame != null) return;
    final f = await loadCachedDeviceFrame();
    if (f == null || deviceInfoFrame != null) return;
    deviceInfoFrame = f;
    uid ??= Uint8List.fromList(f.sublist(4, 18));
    deviceInfoTick.value++;
  }

  /// 写参数表（0xA3，76B 配置帧）
  Future<void> writeParams(List<int> table) => send(Op.writeParams, table);

  /// 执行功能动作（0xBB/187）
  Future<void> execFun(int code) => send(Op.execFun, [code]);

  /// 车辆控制（0xA7：车门/座椅/记忆/电机/漂移）
  Future<void> vehicleCtrl(int cmd) => send(Op.vehicleCtrl, [cmd]);

  /// BLE 密码校验（4×charCode）
  Future<void> bleKey(String code) => send(Op.bleKey, code.codeUnits.toList());

  /// 只发 0xAF，不等回包；结果由 [activationEvents] 推送。
  Future<void> sendActivationRaw(List<int> payload) =>
      send(Op.activate, payload);

  /// 重启 / 恢复默认（UID 14B）
  Future<void> reboot(Uint8List uid) => send(Op.reboot, uid);
  Future<void> restoreDefault(Uint8List uid) => send(Op.restoreDefault, uid);

  /// 自定义直发（调试页）
  Future<void> custom(List<int> data) => send(Op.custom, data);

  // ------------------------------------------------------------ 调试通道 0xC0
  // 官方 `pages/debug` 的「数据调试」= `tx(192, [idHi, idLo, data…])`，
  // 即 0xC0 载荷 = 2B CAN ID + 最多 8B 数据。
  // 调试页由监听开关控制 `0xC0 [0]/[1]`；单次发帧不再自动关通道，
  // 否则会把模块尚未取走的 CAN 帧一起丢掉。`sendD933` 仍保留发完即关。

  /// 经 0xC0 调试通道发一帧 CAN 数据（官方 debug 页 sendFrame 同款）
  Future<void> sendDebugCan(int canId, List<int> data) {
    final payload = <int>[
      (canId >> 8) & 0xFF,
      canId & 0xFF,
      ...data.take(8),
    ];
    return send(Op.custom, payload);
  }

  /// 关闭调试通道（0xC0 [0]，官方 canHub.release）
  Future<void> closeDebugChannel() => send(Op.custom, const [0]);

  /// 兜底关闭调试通道（幂等）：只有确实处于接收态才发一次 `0xC0[0]`。
  ///
  /// 音量面板退出时那次 release 是无响应写，丢了模块就停在接收态，
  /// 之后所有 0xD0/0xB0 请求都不正常应答。首页发现电池断流时调一次这个，
  /// 不需要知道是哪个页面漏关的。
  Future<void> ensureDebugChannelClosed() async {
    if (!_debugChannelOpen || !connected.value || otaBusy) return;
    try {
      await send(Op.custom, const [0]);
      _debugChannelOpen = false;
    } catch (_) {
      // 发不出去就保持 true，下一轮断流检查会再补
    }
  }

  /// 只读轮询帧的发送入口（名称保留，实现已改为严格发送）。
  ///
  /// 语义是「取最新值」，但**不能靠丢弃来控队列**：丢了就等于这一轮白跑，
  /// 而且掩盖写通道故障。队列积压交给 `send()` 里的弃链阈值处理。
  Future<void> sendPoll(
    int type,
    List<int> data, {
    Duration maxWait = const Duration(seconds: 1),
  }) =>
      send(type, data);

  /// 完整重建 0xD0 电池快照订阅：`0xC0[0]` 退出调试接收态 → 300ms
  /// → `0xD0[1]` 开订阅 → 120ms → `0xD0[2]` 取一帧。
  ///
  /// 为什么必须先发 `0xC0[0]`：音量开关面板会经 `0xC0` 发 CAN 调试帧，
  /// 模块进入「接收全部 CAN」态后，`0xD0[1]` 会被忽略 —— 只重发 `[1]`
  /// 怎么都开不起来，这就是「进音量开关再退回来，电池卡住不动」。
  ///
  /// 为什么要间隔：三帧挤在同一批 GATT 写里，模块可能只处理最后一帧。
  ///
  /// 并发保护：多次触发（回首页 + 断流自愈）只让最后一次跑完，用序号丢弃旧的。
  /// D933 扩展命令：走调试通道下发（无回执：发出即生效），再关闭调试通道。
  /// 帧 = D9 33 | 01 sub a b 00 XOR，其中 D9 33 是 CAN ID，后面 6B 是数据。
  Future<void> sendD933(int sub, int a, int b) async {
    final f = D933Frame.encode(sub, a, b);
    await sendDebugCan((f[0] << 8) | f[1], f.sublist(2));
    // 给模块留出执行时间，再关闭调试通道，避免影响后续正常收发
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await closeDebugChannel();
  }

  /// 裸帧直写（仅限固件明确要求的场景；正常业务请用 [send]）
  Future<void> sendRaw(Uint8List frame) async {
    final ch = _txChar;
    if (ch == null) throw Exception('未连接');
    await ch.write(frame, withoutResponse: true);
  }

  // ------------------------------------------------------- 0xB0 车辆状态订阅
  // 官方 gaugeHub：引用计数 + 1.5s 保活重发 + release 延迟 400ms 发 [0]。
  int _gaugeRefs = 0;
  Timer? _gaugeKeepAlive;
  bool _gaugeSuspended = false; // OTA 刷机期间暂停保活，避免 0xB0 帧干扰写页
  Future<void> _gaugeTx(int v) => send(Op.gaugeSub, [v]);

  /// OTA 刷机开始：暂停 gauge 保活（保留引用计数，不发退订）。
  void suspendGauge() {
    _gaugeSuspended = true;
    _gaugeKeepAlive?.cancel();
    _gaugeKeepAlive = null;
  }

  /// 写队列解锁：无响应写偶尔不回回调，会让整条 _writeChain 永久挂起，
  /// 表现为「发什么都发不出去」。看门狗重连前先重置一次。
  void resetWriteChain() {
    _writeChain = Future<void>.value();
  }

  /// 刷写结束后补一次握手（未认证才发）：刷写期间 connect 的握手帧被
  /// otaBusy 闸门丢掉，不补的话业务订阅要等下次手动重连才恢复。
  void kickAuthIfNeeded() {
    if (!connected.value || authenticated.value) return;
    unawaited(_sendHandshake());
  }

  /// OTA 刷机结束（成功/失败）：恢复 gauge 保活（仍有引用且已连接时）。
  void resumeGauge() {
    _gaugeSuspended = false;
    _maybeStartGauge();
  }

  Future<void> acquireGauge() async {
    _gaugeRefs++;
    diag('GAUGE_ACQ', 'refs=$_gaugeRefs');
    // 3.0.1：不在此处直发 0xB0——连接刚建立、握手未完成时它同样属于抢跑帧。
    // 只计数；arm 放行后由统一调度器按 1.5s 节拍发，已 arm 时这里立即催一拍。
    _maybeStartGauge();
  }

  void _maybeStartGauge() {
    // 不再要求 authenticated：认证失败/未走完不能让电量永久停更。
    // 3.0.0：保活交给 telemetryLoop（_nextGaugeAt 分支），这里只强制下一拍就发。
    if (!_gaugeSuspended && _gaugeRefs > 0 && connected.value) {
      _nextGaugeAt = null;
      _gaugeKeepAlive?.cancel();
      _gaugeKeepAlive = null;
      _telemetryPump();
    }
  }

  /// gauge 当前引用数（首页连接事件判断是否需要重新订阅）
  int get gaugeRefs => _gaugeRefs;

  // 3.0.0：独立的 1500ms 保活 Timer 已删除，0xB0 保活并入 telemetryLoop，
  // 避免两条写链并行抢 GATT（那是「数据互相顶掉」的结构性来源）。

  /// 手动刷新：已订阅状态下立即补发 0xB0[1] 并重启保活计时（不改引用计数）
  Future<void> refreshGauge() async {
    if (!connected.value || _gaugeRefs <= 0) return;
    try {
      await _gaugeTx(1);
    } catch (_) {}
    _maybeStartGauge();
  }

  Future<void> releaseGauge() async {
    _gaugeRefs = _gaugeRefs > 0 ? _gaugeRefs - 1 : 0;
    diag('GAUGE_REL', 'refs=$_gaugeRefs');
    if (_gaugeRefs > 0) return;
    _gaugeKeepAlive?.cancel();
    _gaugeKeepAlive = null;
    if (!connected.value) {
      diag('GAUGE_OFF_SKIP', 'delay前已断开');
      return; // 未连接无需补发 [0]
    }
    await Future<void>.delayed(const Duration(milliseconds: 400));
    if (_gaugeRefs > 0) {
      diag('GAUGE_REL_CANCEL', '400ms内重新acquire refs=$_gaugeRefs');
      return; // 期间又被 acquire 了
    }
    if (!connected.value) {
      diag('GAUGE_OFF_SKIP', 'delay后已断开');
      return;
    }
    try {
      await _gaugeTx(0);
      diag('GAUGE_OFF', 'refs=0 已发退订[0]');
    } catch (_) {}
  }

  // ------------------------------------------------- 0xD0 总览订阅选举（3.0.4）
  // 对齐小王 batteryHub：首页 index 3s 一次 [2]；电池页 battery 500ms；
  // 多 holder 取最小间隔。[3]/[4] 由泵按电池页当前标签附加，首页不发。

  void _electD0Interval() {
    var ms = 3000;
    for (final v in _d0Holders.values) {
      if (v < ms) ms = v;
    }
    _d0IntervalMs = ms;
  }

  /// 持有一路 0xD0 总览订阅。[intervalMs] 为该 holder 期望的 [2] 节拍。
  Future<void> acquireD0(String key, {int intervalMs = 3000}) async {
    final existed = _d0Holders.containsKey(key);
    final prev = _d0IntervalMs;
    _d0Holders[key] = intervalMs;
    _electD0Interval();
    diag('D0_ACQ',
        '$key iv=${_d0IntervalMs}ms holders=${_d0Holders.length}');
    if (!_telemetryArmed || !connected.value) return;
    // 新 holder 进入或节拍变快（打开电池页）时，按官方 enter 语义补一次 [1]。
    if (!existed || _d0IntervalMs < prev) {
      _maybeStartD0('d0-acq-$key');
    } else {
      _nextBmsAt = null;
      _telemetryPump();
    }
  }

  /// 释放一路 0xD0 订阅。**不发 D0[0]**：首页/电池页频繁切换，[0] 会关掉
  /// 模块侧快照，返回后只发 [2] 救不回来（3.0.1 已验证的教训）；断链由模块复位。
  Future<void> releaseD0(String key) async {
    _d0Holders.remove(key);
    _electD0Interval();
    diag('D0_REL',
        '$key holders=${_d0Holders.length} iv=${_d0IntervalMs}ms');
  }

  /// 电池页可见性与当前标签：控制 [3]电芯 / [4]DCDC 的附加轮询。
  void setBatteryPanel({required bool visible, int? tab}) {
    _batteryVisible = visible;
    if (tab != null) _batteryTab = tab;
    diag('D0_PANEL', 'vis=$visible tab=$_batteryTab');
    if (visible && _telemetryArmed && connected.value) {
      if (_batteryTab == 1) _nextCellAt = null;
      if (_batteryTab == 0) _nextDcdcAt = null;
      _telemetryPump();
    }
  }

  /// 从大帧独占（快捷指令/备份）或子页面返回首页后调用：立即安排一帧 [2]，
  /// 并在节流允许时走一次 D0[1] 起始序列，避免模块总览停在旧快照。
  void resumeOverviewAfterInterruption(String reason) {
    if (!connected.value || !_telemetryArmed || _d0Holders.isEmpty) return;
    diag('D0_RESUME', reason);
    _nextBmsAt = null;
    _maybeStartD0(reason);
    _telemetryPump();
  }

  /// 订阅意图变化时的轻量起始序列（2s 节流，避免与 arm/rescue/音量重建叠加）。
  void _maybeStartD0(String reason) {
    if (!_telemetryArmed ||
        !connected.value ||
        otaBusy ||
        _rebuilding ||
        _exclusive ||
        pageBusy) {
      return;
    }
    final now = DateTime.now();
    if (_lastD0StartAt != null &&
        now.difference(_lastD0StartAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastD0StartAt = now;
    unawaited(rebuildGaugeSession(reason).catchError((Object _) {}));
  }

  /// 记录 D0 主值签名与变化时刻；若正处于 kick 观察窗，输出一次效果日志。
  void _noteD0Core(BatteryOverview o, DateTime now) {
    final sig = '${o.voltage}|${o.current}|${o.soc}|${o.rangeKm}';
    _lastD0CoreChangeAt ??= now;
    if (sig != _lastD0CoreSig) {
      _lastD0CoreSig = sig;
      _lastD0CoreChangeAt = now;
      if (_d0KickPending && _d0KickAt != null) {
        diag('D0_KICK_EFFECT',
            'kick后${now.difference(_d0KickAt!).inMilliseconds}ms主值变化');
        _d0KickPending = false;
        _d0KickTimer?.cancel();
        _d0KickTimer = null;
      }
    }
  }

  /// D0 冻结探针：帧正常在回（bmsAge<2s），但电压/电流/SOC/续航连续 12s
  /// 不变，且处于行驶（B0 近 10s 速度>5）或充放电（|电流|>3A）工况——
  /// 这些工况下主值理应缓变，不变即模块停在旧缓存。补发一次 D0[1] 并进入
  /// 4s 的 500ms 高频 burst（单次唤醒后回到慢节拍仍会再次冻结）。20s 冷却。
  bool _maybeKickFrozenD0(DateTime now) {
    if (_d0KickPending) return false;
    if (bmsAt == null ||
        now.difference(bmsAt!) > const Duration(seconds: 2)) {
      return false; // 不是「回旧值」，而是断流，交给 rescue。
    }
    final lastChg = _lastD0CoreChangeAt;
    if (lastChg == null ||
        now.difference(lastChg) < const Duration(seconds: 12)) {
      return false;
    }
    final motion = _lastB0MotionAt;
    final moving = motion != null &&
        now.difference(motion) <= const Duration(seconds: 10);
    // 充电/放电中（如实测 -25A）电压电流本应缓变；静置 0A 时不变是真实稳态，
    // 不判冻结。BatteryOverview.current 是带符号字符串（A）。
    final currentA = double.tryParse(bms?.current ?? '') ?? 0;
    final flowing = currentA.abs() > 3;
    if (!moving && !flowing) {
      return false;
    }
    if (_lastD0KickAt != null &&
        now.difference(_lastD0KickAt!) < const Duration(seconds: 20)) {
      return false;
    }
    _lastD0KickAt = now;
    _d0KickAt = now;
    _d0KickPending = true;
    _d0BurstUntil = now.add(const Duration(seconds: 4));
    diag('D0_KICK1',
        '主值${now.difference(lastChg).inSeconds}s未变 moving=$moving '
        'I=${currentA.toStringAsFixed(1)}A，补发D0[1]并进入4s高频');
    unawaited(send(Op.gaugeDisp, const [1]).catchError((Object _) {}));
    _lastTeleTxAt = now;
    _nextBmsAt = now.add(const Duration(milliseconds: 500));
    _d0KickTimer?.cancel();
    _d0KickTimer = Timer(const Duration(seconds: 3), () {
      if (_d0KickPending) {
        _d0KickPending = false;
        diag('D0_KICK_EFFECT', '3s内主值仍未变化');
      }
    });
    return true;
  }

  void _resetD0FreezeProbe() {
    _lastD0CoreSig = null;
    _lastD0CoreChangeAt = null;
    _lastB0MotionAt = null;
    _lastD0KickAt = null;
    _d0KickAt = null;
    _d0KickPending = false;
    _d0KickTimer?.cancel();
    _d0KickTimer = null;
    _d0BurstUntil = null;
  }

  /// 断开时清干净本次连接的内存态：UID/配置帧/认证进度。
  /// 只清运行时，不动 SharedPreferences（缓存设备与密码由调用方决定）。
  void _clearSessionState() {
    _authWindowTimer?.cancel();
    _authProbeTimer?.cancel();
    _silentAcceptTimer?.cancel();
    _authProbeSent = false;
    _a0ConfigCount = 0;
    _lastBleKeyStatus = null;
    _authKeySentThisConnection = false;
    _authRejected = false;
    _pendingPassword = null;
    authTimedOut.value = false;
    uid = null;
    _stopTelemetry();
    bms = null;
    bmsAt = null;
    cellAt = null;
    dcdc = null;
    dcdcAt = null;
    cellState = BatteryCellCodec.createState();
    // CAN 位迟滞计数跨连接清零（canBits 本身故意保留，断开不清零）
    _canBitsDownSeen = 0;
    _canBitsDownStreak = 0;
    // 断链后模块侧的调试通道随连接一起复位了，本地状态同步清掉，
// 避免重连后误发一次无意义的 0xC0[0]
    _debugChannelOpen = false;
    _c0UsedThisConn = false;
    _resetD0FreezeProbe();
    // deviceInfoFrame 故意保留：这是「上次看到的设备信息」，
    // 断开/重开后仍要能显示（落盘缓存由 restoreCachedDeviceInfo 回填）。
    configBytes = null;
  }

  /// 清理缓存专用：先断开，再清本机运行时态（密码/缓存由 UI 一并清）。
  Future<void> resetSession() async {
    await disconnect();
    _clearSessionState();
    activateStatus.value = null;
    lastGauge = null;
  }

  /// 远端断开（模块掉线/断电/重启/信号丢失）：与主动 disconnect 同款清理。
  /// 不主动调 device.disconnect（连接已断），只清应用层状态并通知所有页面。
  void _onRemoteDisconnected() {
    if (!connected.value) return;
    diag('CONN_REMOTE');
    _stopTelemetry();
    _notifySub?.cancel();
    _notifySub = null;
    _acc.reset();
    _gaugeRefs = 0;
    _gaugeKeepAlive?.cancel();
    _gaugeKeepAlive = null;
    authenticated.value = false;
    connected.value = false;
    activateStatus.value = null;
    state.value = BleState.disconnected;
    lastGauge = null;
    _clearSessionState();
  }

  Future<void> disconnect() async {
    diag('CONN_LOCAL', _callerTag());
    try {
      await _device?.disconnect();
    } catch (_) {}
    // 断开时释放 notify 订阅，避免旧订阅残留在已断开特征上（重连会重新注册）
    await _notifySub?.cancel();
    _notifySub = null;
    await _connSub?.cancel();
    _connSub = null;
    _acc.reset();
    _gaugeRefs = 0;
    _gaugeKeepAlive?.cancel();
    _gaugeKeepAlive = null;
    authenticated.value = false;
    connected.value = false;
    activateStatus.value = null;
    state.value = BleState.disconnected;
    lastGauge = null;
    _clearSessionState();
  }

  /// OTA 等待重连：固件复位进 Boot 后 BLE 断开，轮询扫描同一 MAC，
  /// 出现后自动 [connect]。返回是否重连成功。
  /// 官方语义：等模块进 Boot 主动上报 0xA0（90s 超时）；此处轮询为兜底实现，
  /// 期间若收到 0xA0 由 OtaController.onRx 直接触发 0x53，无需等轮询完成。
  Future<bool> autoReconnect(
    String address, {
    Duration timeout = const Duration(milliseconds: 90000),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (connected.value) return true; // 可能已自动恢复连接
      ScanResult? hit;
      try {
        await FlutterBluePlus.startScan(timeout: const Duration(seconds: 3));
        final sub = FlutterBluePlus.scanResults.listen((results) {
          for (final r in results) {
            if (r.device.remoteId.str == address) hit = r;
          }
        });
        await Future.delayed(const Duration(seconds: 3));
        await sub.cancel();
        await FlutterBluePlus.stopScan();
        if (hit != null) {
          try {
            await connect(BleDeviceInfo(hit!.device.platformName, address));
            return true;
          } catch (_) {
            // 连接失败（模块可能仍在重启）→ 继续轮询
          }
        }
      } catch (_) {}
      await Future.delayed(const Duration(seconds: 2));
    }
    return false;
  }
}
