/// OTA 本地刷写：bin → 页序列 → 状态机（官方小程序 OTA 逆向对齐）
///
/// 官方协议（走 0x55 0x7F 业务帧通道，帧 = 55 7F type lenHi lenLo payload sum）：
///   0x55 准备 [is_app, UID×14]
///        is_app=1（运行固件）：回 [0] → 直接 0x53；回 [1] → 模块自行复位进 Boot
///        is_app=0（BOOT 固件）：回 [1] → 直接 0x53；回 [0] → 只能升级运行固件
///   0x53 开始 [is_app, UID×14] → 响应 e[0]==is_app 才算接受；e[1]==1 表示需 0x52 读回
///   0x57 数据页 [seqHi, seqLo, data...] → 响应 [0] 或回显整页（ACK）
///   0x52 校验读 [indexHi, indexLo, UID×14] → 回显页逐字节比对（按需）
///   0x45 完成 [is_app, UID×14] → 必须收到结束 ACK 才算升级成功
/// 每页：1024B 内容 + 2B 序号（大端），末页不足补 0xFF → 页大小固定 1026
///
/// 官方重连时序（app-service.js `Check` / `getinfo`）：模块重启后，App 收到新的
/// 0xA0 设备信息帧才调 start() 发 0x53。本实现同口径：重连后先等 0xA0，再发 0x53，
/// 避免 Boot 还没起来就发 0x53 被回 [0]（表现为「开始升级被拒绝 0x53」）。
///
/// 官方参数：超时 3000ms；重试 prepare=3 / 写页=10 / 校验=5 / 完成=10；
/// 等待 0xA0 上报 90s；进度断点每 5 页（tsl_ota_session，24h 有效）。
library;

import 'dart:async';

import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'opcodes.dart';

/// 官方常量（与小程序 OTA 模块一致）
const int kOtaTimeoutMs = 1200; // 特控 Write()：setInterval 1200ms 重发
/// BOOT 刷写专用超时：对齐官方小程序 OTA 的 g=3000。
/// BOOT 走带响应写（每包 ATT 往返），一页 244B 分包需要更长时间才写完，
/// 1200ms 会在分包途中就判超时、重发整页，越重发越堵。运行固件仍用 1200ms。
const int kOtaBootTimeoutMs = 3000;
const int kOtaPrepareRetryMax = 3; // 官方 0x55 重试 3 次
const int kOtaWriteRetryMax = 10; // 官方 0x57 / 0x45 重试 10 次
const int kOtaVerifyRetryMax = 5; // 官方 0x52 重试 5 次
const int kOtaCheckpointEvery = 5; // 官方 m=5：每 5 页存断点进度
const int kOtaAwaitA0TimeoutMs = 90000; // 官方 d=9e4：等待 160(0xA0) 包超时
const int kOtaA0Opcode = 0xA0; // 模块进入 Boot 后上报的设备信息帧（160）

/// Boot 就绪等待：优先等 0xA0；超时兜底
const int kOtaBootSettleMs = 1500; // 重连后最多等 1.5s 的 0xA0
const int kOtaA0SettleMs = 300; // 收到 0xA0 后再缓 300ms（让 Boot 收尾）

/// 0x53 被回 [0] 时的重发次数（Boot 收尾中会短暂拒绝）
const int kOtaStartRejectRetryMax = 2;
const int kOtaStartRejectDelayMs = 1200;

class OtaPage {
  final int index;
  final Uint8List raw; // 含 2B 序号
  final int check16;

  OtaPage(this.index, this.raw) : check16 = _sum16(raw);

  static int _sum16(List<int> bytes) {
    var s = 0;
    for (final b in bytes) {
      s = (s + b) & 0xFFFF;
    }
    return s;
  }
}

/// 断点进度（官方 tsl_ota_session 内容）
class OtaCheckpoint {
  final int isApp;
  final int totalPages;
  final int donePages;
  final int ts;

  OtaCheckpoint({
    required this.isApp,
    required this.totalPages,
    required this.donePages,
    required this.ts,
  });
}

class OtaBuilder {
  /// 页大小（含 2B 序号）。固件端硬校验 0x402=1026（1024B 内容 + 2B 页号）。
  static const int fixedPageSize = 1026;
  final int pageSize;
  final int isApp; // 1=运行固件 0=BOOT
  final Uint8List uid; // 14B（设备信息帧 byte4..17）

  OtaBuilder({required this.pageSize, required this.uid, this.isApp = 1});

  /// 把固件 bin 切分为页序列。
  /// 官方 te()：若文件已是分页格式（长度%1026==0 且每页前 2B 序号==页索引）
  /// 则直接切片；否则按 1024B 数据重切，末页补 0xFF，数据从偏移 2 开始。
  List<OtaPage> buildPages(Uint8List bin) {
    final pages = <OtaPage>[];
    // 分支一：文件已是分页格式（1026 对齐 + 序号自检通过）
    if (bin.length % pageSize == 0) {
      final count = bin.length ~/ pageSize;
      var alreadyPaged = true;
      for (var u = 0; u < count; u++) {
        final c = u * pageSize;
        if (((bin[c] << 8) | bin[c + 1]) != u) {
          alreadyPaged = false;
          break;
        }
      }
      if (alreadyPaged) {
        for (var l = 0; l < count; l++) {
          pages.add(OtaPage(
              l, Uint8List.sublistView(bin, l * pageSize, (l + 1) * pageSize)));
        }
        return pages;
      }
    }
    // 分支二：裸固件，按 1024B 数据重切（页大小 1026，前 2B 大端序号，补 0xFF）
    final dataSize = pageSize - 2;
    var index = 0;
    for (var off = 0; off < bin.length; off += dataSize) {
      final chunk = <int>[
        (index >> 8) & 0xFF,
        index & 0xFF,
        ...bin.sublist(
            off, off + dataSize < bin.length ? off + dataSize : bin.length),
      ];
      // 页长度不足时补 0xFF 到 pageSize
      while (chunk.length < pageSize) {
        chunk.add(0xFF);
      }
      pages.add(OtaPage(index, Uint8List.fromList(chunk)));
      index++;
    }
    return pages;
  }

  Uint8List buildPrepare() => Uint8List.fromList([isApp, ...uid]);
  Uint8List buildStart() => Uint8List.fromList([isApp, ...uid]);
  Uint8List buildPage(OtaPage p) => p.raw;
  Uint8List buildVerify(int index) =>
      Uint8List.fromList([(index >> 8) & 0xFF, index & 0xFF, ...uid]);
  Uint8List buildDone() => Uint8List.fromList([isApp, ...uid]);
}

/// OTA 状态机（发送侧）。回调 [onSend] 发送业务帧（0x55 0x7F 封装由上层完成）。
/// 全局 OTA 进行中标志：连上设备的自动自检/密码弹窗必须避开刷写，
/// 否则会往刷写帧流里插 0xAF 帧。
final ValueNotifier<bool> otaActive = ValueNotifier<bool>(false);

class OtaController {
  final OtaBuilder builder;

  /// 发送一帧并等待 BLE 实际写完。2.2.14 起超时计时从「写完成」开始，
  /// 与小王源码 `tx(...).then(arm)` 一致，避免 1026B 还在分包时误判超时。
  final Future<void> Function(int type, Uint8List data) onSend;
  final void Function(String message) onLog;
  final void Function(double progress) onProgress;
  final void Function(bool ok, String msg) onFinished;

  /// 刷运行固件收到 0x55 回 [1] 时触发：固件将自行复位进 Boot，须等待
  /// 同设备重连（或收到 0xA0 上报）后调用 [resumeAfterReconnect] 继续。
  final void Function() onAwaitReconnect;

  /// 每 5 页（官方 m=5）上报断点进度，由上层持久化（tsl_ota_session 语义）。
  final void Function(OtaCheckpoint cp)? onCheckpoint;

  /// 硬件版本 hw_ver（设备信息帧 byte0）。官方 0x53 响应后若 hw_ver==20 强制
  /// 关闭读回校验（该硬件不支持 0x52），这里同口径处理。
  final int? hwVer;

  List<OtaPage>? _pages;
  int _index = -1;
  int _retry = 0;
  int _prepareRetry = 0;
  bool _verifying = false;
  bool _ing = false;
  bool _awaitingReconnect = false;
  bool _awaitingBootInfo = false; // 已重连，等 Boot 的 0xA0
  bool _postReboot = false; // 本次 0x53 是重启后发的
  bool _prepareDone = false; // 0x55 已应答，忽略重复帧
  bool _bootWindow = false; // 0x55 已确认、0x53 还没被接受：这段时间断链属正常
  int _startReject = 0;
  final bool _skipPrepare; // Boot 恢复：直接 0x53
  Timer? _retryTimer; // 帧等待响应超时重发（运行 1200ms / BOOT 3000ms）

  /// BOOT 刷写按官方小程序口径用 3000ms；运行固件保持 1200ms 不变。
  int get _timeoutMs =>
      builder.isApp == 0 ? kOtaBootTimeoutMs : kOtaTimeoutMs;
  Timer? _bootTimer; // 等 0xA0 / 兜底
  Timer? _rejectTimer; // 0x53 被拒后的延迟重发
  int _pendingType = 0;

  OtaController({
    required this.builder,
    required this.onSend,
    required this.onLog,
    required this.onProgress,
    required this.onFinished,
    required this.onAwaitReconnect,
    this.onCheckpoint,
    this.hwVer,
    bool skipPrepare = false,
  }) : _skipPrepare = skipPrepare;

  void start(Uint8List bin) {
    otaActive.value = true;
    _pages = builder.buildPages(bin);
    _index = -1;
    _retry = 0;
    _prepareRetry = 0;
    _verifying = false;
    _ing = true;
    _awaitingReconnect = false;
    _awaitingBootInfo = false;
    _postReboot = false;
    _prepareDone = false;
    _startReject = 0;
    _bootWindow = false;
    onLog('OTA 开始：${_pages!.length} 页 × ${builder.pageSize}B，'
        '固件 ${bin.length}B，校验页序列…');
    if (_skipPrepare) {
      // Boot 恢复：模块已在 Boot 模式，直接从 0x53 开始
      onLog('Boot 模式：跳过 0x55 准备，直接 0x53 开始');
      _postReboot = true;
      _bootWindow = true;
      _send(OpOta.start, builder.buildStart());
      return;
    }
    _send(OpOta.prepare, builder.buildPrepare());
  }

  /// 发送帧并在 BLE 写完成后启动超时重发定时器（官方 3000ms）。
  /// 小王源码 `tx(...).then(r.arm)`：计时不包含 1026B 的分包写时间。
  int _sendSeq = 0;

  void _send(int type, Uint8List data) {
    _pendingType = type;
    _retryTimer?.cancel();
    final seq = ++_sendSeq;
    _writing = true;
    unawaited(_sendThenArm(type, data, seq));
  }

  /// 当前是否有帧还在 BLE 分包写。写飞行中不能重发同页，
  /// 否则模块会收到两份同序号页，ACK 会多一次、进度直接错位。
  bool _writing = false;

  Future<void> _sendThenArm(int type, Uint8List data, int seq) async {
    try {
      await onSend(type, data);
    } catch (e) {
      onSendError(e);
    }
    if (seq == _sendSeq) _writing = false;
    if (!_ing || seq != _sendSeq || _pendingType != type) return;
    _retryTimer?.cancel();
    _retryTimer =
        Timer(Duration(milliseconds: _timeoutMs), _onTimeout);
  }

  /// 上层异步写 BLE 失败时回调（避免 unhandled exception，同时让状态机知情）
  void onSendError(Object error) {
    if (!_ing) return;
    final s = error.toString().toLowerCase();
    final isLinkDown = s.contains('not connected') ||
        s.contains('disconnect') ||
        s.contains('10006') ||
        s.contains('未连接');
    if (isLinkDown) {
      // 0x55 已确认、0x53 还没被接受：模块正在切 Boot，断链是预期行为，
      // 不能直接判失败——回到「等重连 + 等 0xA0」窗口继续。
      if (_bootWindow) {
        onLog('Boot 切换期间链路断开，等待重连后继续 0x53…');
        _retryTimer?.cancel();
        _bootTimer?.cancel();
        _awaitingReconnect = true;
        _awaitingBootInfo = false;
        onAwaitReconnect();
        return;
      }
      _fail('蓝牙已断开');
      return;
    }
    onLog('写 BLE 失败：$error（等 ${_timeoutMs}ms 超时重发）');
  }

  void _onTimeout() {
    if (!_ing) return;
    if (_awaitingReconnect || _awaitingBootInfo) return; // 重启窗口内不计超时
    if (_writing) {
      // 整页还在写（无响应写没有 ATT 流控），此时判超时会重发导致重页。
      _retryTimer?.cancel();
      _retryTimer = Timer(const Duration(milliseconds: 300), _onTimeout);
      return;
    }
    onLog('等待响应超时，重发 0x${_pendingType.toRadixString(16)}…');
    switch (_pendingType) {
      case OpOta.prepare:
        if (++_prepareRetry >= kOtaPrepareRetryMax) {
          _fail('0x55 准备重试 $kOtaPrepareRetryMax 次无响应');
          return;
        }
        _send(OpOta.prepare, builder.buildPrepare());
      case OpOta.start:
        // 官方 G()：U(u,...,f,g) 重试 g=10 次
        if (++_retry >= kOtaWriteRetryMax) {
          _fail('0x53 开始重试 $kOtaWriteRetryMax 次无响应');
          return;
        }
        _send(OpOta.start, builder.buildStart());
      case OpOta.page:
        if (++_retry >= kOtaWriteRetryMax) {
          _fail('多次写入失败 @页 $_index');
          return;
        }
        _send(OpOta.page, _pages![_index].raw);
      case OpOta.verify:
        if (++_retry >= kOtaVerifyRetryMax) {
          _fail('多次校验失败 @页 $_index');
          return;
        }
        _send(OpOta.verify, builder.buildVerify(_index));
      case OpOta.done:
        // 官方 Q()：与写页同参数，重试上限 10，达上限即失败
        if (++_retry >= kOtaWriteRetryMax) {
          _fail('0x45 结束重试 $kOtaWriteRetryMax 次无响应');
          return;
        }
        _send(OpOta.done, builder.buildDone());
    }
  }

  /// 等待同设备重连成功后由上层调用。
  ///
  /// 官方不会在重连瞬间就发 0x53：它等模块上报 0xA0 设备信息帧（`getinfo` →
  /// `Check` → `start()`）才发。这里同口径：先等 0xA0，最多 [kOtaBootSettleMs]
  /// 兜底，避免 Boot 尚未就绪时 0x53 被回 [0]。
  void resumeAfterReconnect() {
    if (!_ing || !_awaitingReconnect) return;
    _awaitingReconnect = false;
    _awaitingBootInfo = true;
    onLog('已重连，等待模块 Boot 就绪（0xA0）…');
    _retryTimer?.cancel();
    _bootTimer?.cancel();
    _bootTimer = Timer(const Duration(milliseconds: kOtaBootSettleMs), () {
      if (!_ing || !_awaitingBootInfo) return;
      _awaitingBootInfo = false;
      onLog('${kOtaBootSettleMs}ms 内未收到 0xA0，按超时兜底发 0x53');
      _beginAfterBoot();
    });
  }

  void _beginAfterBoot() {
    if (!_ing) return;
    _postReboot = true;
    _startReject = 0;
    _send(OpOta.start, builder.buildStart());
  }

  /// 处理固件响应（0x55/0x53/0x57/0x52/0x45，及 0xA0 设备信息帧）
  void onRx(int type, Uint8List data) {
    // 0xA0：模块（含 Boot）上报设备信息。官方在此回调里推进 0x53。
    if (type == kOtaA0Opcode) {
      if (_awaitingReconnect) {
        _awaitingReconnect = false;
        _awaitingBootInfo = true;
        _bootTimer?.cancel();
        onLog('收到 0xA0（模块已进入 Boot），${kOtaA0SettleMs}ms 后发 0x53…');
        _bootTimer = Timer(const Duration(milliseconds: kOtaA0SettleMs), () {
          if (!_ing || !_awaitingBootInfo) return;
          _awaitingBootInfo = false;
          _beginAfterBoot();
        });
        return;
      }
      if (_awaitingBootInfo) {
        _awaitingBootInfo = false;
        _bootTimer?.cancel();
        onLog('收到 0xA0（Boot 已就绪），发 0x53…');
        _beginAfterBoot();
      }
      return;
    }

    // 只有 OTA 5 个 opcode 参与状态机；其余帧（0xB0 gauge、0xA3 参数等）
    // 绝不能清掉等待响应的超时计时器——否则写页会卡死或提前重发。
    if (type != OpOta.prepare &&
        type != OpOta.start &&
        type != OpOta.page &&
        type != OpOta.verify &&
        type != OpOta.done) {
      return;
    }
    if (!_ing && type != OpOta.prepare) return;

    // 0x55 可能作为模块状态上报随时出现，单独允许；其余响应必须是当前等待的那条
    if (type == OpOta.prepare) {
      if (_prepareDone && _ing && _pendingType != OpOta.prepare) return;
    } else if (type != _pendingType) {
      onLog('忽略非等待中的 0x${type.toRadixString(16)} 响应'
          '（当前等待 0x${_pendingType.toRadixString(16)}）');
      return;
    }

    _retryTimer?.cancel();
    switch (type) {
      case OpOta.prepare:
        _prepareDone = true;
        // 官方 K() 响应表（t=payload[0]）：
        //  isApp=1：t==0 → 直接 0x53；t==1 → 重启进 Boot，等 0xA0
        //  isApp=0：t==1 → 直接 0x53；t==0 → 只能升级运行固件
        final t = data.isEmpty ? null : data[0];
        if (builder.isApp == 1) {
          if (t == 0) {
            onLog('0x55 允许（模块无需重启），直接 0x53');
            _beginAfterBoot();
            return;
          }
          // 官方：空响应也按「重启中」处理（undefined != 0 → is_start=1）
          _awaitingReconnect = true;
          _postReboot = true;
          _bootWindow = true;
          onLog(t == 1
              ? '固件已确认准备：模块将重启进入 Boot，等待重连或 0xA0…'
              : '0x55 响应异常（${_hex(data)}），按重启处理，等待 0xA0…');
          onAwaitReconnect();
          return;
        }
        if (t == 1) {
          onLog('0x55 允许（BOOT 直接写页）');
          _beginAfterBoot();
          return;
        }
        // 官方 K()：模块处于升级模式时只能升级<运行固件>
        _fail('模块处于升级模式\n只能升级<运行固件>\n不能升级<BOOT启动固件>');
      case OpOta.start:
        if (data.isEmpty || data[0] != builder.isApp) {
          onLog('0x53 响应 ${_hex(data)}，期望首字节 '
              '0x${builder.isApp.toRadixString(16)}'
              '${_postReboot ? '（重启后）' : ''}');
          // Boot 收尾阶段会短暂回 [0]：延迟重发几次，再判失败
          if (_startReject < kOtaStartRejectRetryMax) {
            _startReject++;
            onLog('${kOtaStartRejectDelayMs}ms 后重发 0x53'
                '（第 $_startReject/$kOtaStartRejectRetryMax 次）');
            _rejectTimer?.cancel();
            _rejectTimer =
                Timer(const Duration(milliseconds: kOtaStartRejectDelayMs), () {
              if (!_ing) return;
              _send(OpOta.start, builder.buildStart());
            });
            return;
          }
          _fail('开始升级被拒绝 0x53');
          return;
        }
        _bootWindow = false;
        onLog('0x53 已接受${data.length > 1 ? '（读回校验=${data[1]}）' : ''}');
        // 官方 isRead：响应 2B 且 e[1]==1 → 需 0x52 读回校验；
        // 官方随后强制 hw_ver==20 → isRead=false（该硬件不支持回读）。
        _verifying = data.length >= 2 && data[1] == 1;
        if (_verifying && hwVer == 20) {
          _verifying = false;
          onLog('硬件 hw_ver=20，按官方规则跳过 0x52 回读校验');
        }
        _index = 0; // 官方 JS：0x53 响应后 index=0 进入写页
        _retry = 0;
        _checkpoint(); // 官方 z(e)：激活即存断点（donePages=0）
        _writeNext();
      case OpOta.page:
        // 小王源码：0x57 回 1 字节且非 0 = 模块明确拒绝，立即终止，不再重试。
        if (data.length == 1 && data[0] != 0) {
          _fail('固件校验失败（模块拒绝 0x${data[0].toRadixString(16).toUpperCase()}）');
          return;
        }
        // 1.84 实测口径（本机可刷）：空帧 / 单字节 0 / 整页回显 都算 ACK。
        // 模块在扇区收尾时可能只回一帧空 0x57，若按特控严格判会白等超时。
        final ok = data.isEmpty ||
            (data.length == 1 && data[0] == 0) ||
            _verifyPage(data);
        if (ok) {
          // 页级 ACK 日志：实机排障要看清模块到底回没回、回的是什么形态
          if (_index < 2 || _index % kOtaCheckpointEvery == 0) {
            onLog('0x57 第 $_index 页 ACK（${data.length}B'
                '${data.isEmpty ? '，空帧' : ''}）');
          }
          _index++;
          _retry = 0;
          if (_index % kOtaCheckpointEvery == 0) _checkpoint(); // 官方每 5 页 z(e)
        }
        _writeNext();
      case OpOta.verify:
        _readNext(data);
      case OpOta.done:
        // 必须收到结束 ACK 才算成功
        _ing = false;
        otaActive.value = false;
        _retryTimer?.cancel();
        onLog('OTA 完成（已收到结束确认）');
        onProgress(1.0);
        onFinished(true, '升级完成，模块将重启');
    }
  }

  /// 官方 z(e)：上报当前断点进度（每 5 页 + 0x53 激活后）
  void _checkpoint() {
    final pages = _pages;
    if (pages == null) return;
    onCheckpoint?.call(OtaCheckpoint(
      isApp: builder.isApp,
      totalPages: pages.length,
      donePages: _index < 0 ? 0 : _index,
      ts: DateTime.now().millisecondsSinceEpoch,
    ));
  }

  bool _verifyPage(Uint8List data) {
    final pages = _pages;
    if (pages == null || _index < 0 || _index >= pages.length) return false;
    final expect = pages[_index].raw;
    if (data.length != expect.length) return false;
    // 小王源码 j()：运行固件第 7 页回显时忽略 7 个 CRC 字段字节
    // b=[120,121,122,123,154,155,156]，这些字节会被模块改写。
    final ignoreCrc = builder.isApp == 1 && _index == 7;
    for (var i = 0; i < data.length; i++) {
      if (ignoreCrc &&
          (i == 120 ||
              i == 121 ||
              i == 122 ||
              i == 123 ||
              i == 154 ||
              i == 155 ||
              i == 156)) {
        continue;
      }
      if (data[i] != expect[i]) return false;
    }
    return true;
  }

  void _writeNext() {
    final pages = _pages;
    if (pages == null || !_ing) return;
    if (_index == -1) {
      onLog('发送开始升级 0x53');
      _send(OpOta.start, builder.buildStart());
      return;
    }
    if (_index < pages.length) {
      final p = pages[_index];
      onLog('写页 $_index/${pages.length} '
          '(校验 0x${p.check16.toRadixString(16).toUpperCase()})');
      onProgress(_index / pages.length);
      _send(OpOta.page, p.raw);
      return;
    }
    // 全部写完 → 按需 0x52 校验（isRead）或直接 0x45 完成
    onLog('全部页已写，等待结束确认…');
    if (_verifying) {
      onLog('按需读回校验 0x52…');
      _index = -1;
      _readNext(Uint8List(0));
    } else {
      _retry = 0; // 官方每条指令独立计数，进入 0x45 重新开始
      _send(OpOta.done, builder.buildDone());
    }
  }

  void _readNext(Uint8List response) {
    final pages = _pages;
    if (pages == null || !_ing) return;
    if (!_verifying) return;
    if (_index == -1) {
      _index = 0;
      _retry = 0;
      _send(OpOta.verify, builder.buildVerify(_index));
      return;
    }
    if (_index < pages.length) {
      // 官方 J()：必须 length==pageSize 且逐字节一致才算通过
      final expect = pages[_index].raw;
      final matched = response.length == expect.length && _verifyPage(response);
      if (matched) {
        _index++;
        _retry = 0;
      } else {
        if (++_retry >= kOtaVerifyRetryMax) {
          _fail('多次校验失败 @页 $_index');
          return;
        }
      }
      onProgress(_index / pages.length);
      // 官方 J() 成功后递归，递归首部先判 index>=len → 直接 Q()（0x45）。
      if (_index >= pages.length) {
        _retry = 0;
        _send(OpOta.done, builder.buildDone());
        return;
      }
      _send(OpOta.verify, builder.buildVerify(_index));
      return;
    }
    _retry = 0;
    _send(OpOta.done, builder.buildDone());
  }

  void _fail(String msg) {
    _ing = false;
    otaActive.value = false;
    _bootWindow = false;
    _retryTimer?.cancel();
    _bootTimer?.cancel();
    _rejectTimer?.cancel();
    onLog('OTA 失败：$msg');
    onFinished(false, msg);
  }

  /// 中止（如等待重连超时），保持调用方状态一致。
  void abort() {
    if (!_ing) return;
    _fail('升级中止');
  }

  static String _hex(Uint8List d) {
    if (d.isEmpty) return '(空)';
    final n = d.length > 8 ? 8 : d.length;
    final s = d
        .sublist(0, n)
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(' ');
    return d.length > n ? '[$s … ×${d.length}]' : '[$s]';
  }
}
