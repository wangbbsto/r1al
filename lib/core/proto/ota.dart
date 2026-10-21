/// OTA 本地刷写：bin → 页序列 → 状态机（来自官方小程序 OTA 逆向）
///
/// 官方协议（走 0x55 0x7F 业务帧通道）：
///   0x55 准备 [is_app, UID×14] → 响应 e[0]
///   0x53 开始 [is_app, UID×14] → 响应 e[0]==is_app
///   0x57 数据页 [seqHi, seqLo, data...] → 响应 [0] 或回显整页
///   0x52 校验读 [indexHi, indexLo, UID×14] → 回显页逐字节比对
///   0x45 完成 [is_app, UID×14]
/// 每页：2B 序号（大端）+ 数据，CheckCode = 整页 16bit 累加和
library;

import 'dart:typed_data';

import 'opcodes.dart';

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

class OtaBuilder {
  /// 页大小（含 2B 序号）。官方服务器下发固定值，固件端决定；
  /// 默认 256（含序号），可调。
  final int pageSize;
  final int isApp; // 1=运行固件 0=BOOT
  final Uint8List uid; // 14B

  OtaBuilder({required this.pageSize, required this.uid, this.isApp = 1});

  /// 把固件 bin 切分为页序列。
  List<OtaPage> buildPages(Uint8List bin) {
    final pages = <OtaPage>[];
    final dataSize = pageSize - 2;
    var index = 0;
    for (var off = 0; off < bin.length; off += dataSize) {
      final chunk = <int>[
        (index >> 8) & 0xFF,
        index & 0xFF,
        ...bin.sublist(off, off + dataSize < bin.length ? off + dataSize : bin.length),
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

  Uint8List buildPrepare() =>
      Uint8List.fromList([isApp, ...uid]);
  Uint8List buildStart() =>
      Uint8List.fromList([isApp, ...uid]);
  Uint8List buildPage(OtaPage p) => p.raw;
  Uint8List buildVerify(int index) =>
      Uint8List.fromList([(index >> 8) & 0xFF, index & 0xFF, ...uid]);
  Uint8List buildDone() =>
      Uint8List.fromList([isApp, ...uid]);
}

/// OTA 状态机（发送侧）。回调 [onSend] 发送业务帧（0x55 0x7F 封装由上层完成）。
class OtaController {
  final OtaBuilder builder;
  final void Function(int type, Uint8List data) onSend;
  final void Function(String message) onLog;
  final void Function(double progress) onProgress;
  final void Function(bool ok, String msg) onFinished;

  List<OtaPage>? _pages;
  int _index = -1;
  int _retry = 0;
  bool _verifying = false;
  bool _ing = false;

  OtaController({
    required this.builder,
    required this.onSend,
    required this.onLog,
    required this.onProgress,
    required this.onFinished,
  });

  void start(Uint8List bin) {
    _pages = builder.buildPages(bin);
    _index = -1;
    _retry = 0;
    _verifying = false;
    _ing = true;
    onLog('OTA 开始：${_pages!.length} 页 × ${builder.pageSize}B，'
        '固件 ${bin.length}B，校验页序列…');
    // 发送准备
    onSend(OpOta.prepare, builder.buildPrepare());
  }

  /// 处理固件响应（type 0x55/0x53/0x57/0x52/0x45）
  void onRx(int type, Uint8List data) {
    if (!_ing && type != OpOta.prepare) return;
    switch (type) {
      case OpOta.prepare:
        // e[0]：is_app=1 → 0 允许；is_app=0 → 1 允许
        final ok = builder.isApp == 1 ? data.isNotEmpty && data[0] == 0
            : data.isNotEmpty && data[0] == 1;
        if (!ok) {
          _fail('固件拒绝升级（只能刷运行固件？）');
          return;
        }
        onSend(OpOta.start, builder.buildStart());
      case OpOta.start:
        if (data.isEmpty || data[0] != builder.isApp) {
          _fail('开始升级被拒绝 0x53');
          return;
        }
        _index = -1;
        _retry = 0;
        _writeNext();
      case OpOta.page:
        final ok = (data.length == 1 && data[0] == 0) ||
            _verifyPage(data);
        if (ok) {
          _index++;
          _retry = 0;
        }
        _writeNext();
      case OpOta.verify:
        _readNext(data);
      case OpOta.done:
        _ing = false;
        onLog('OTA 完成');
        onProgress(1.0);
        onFinished(true, '升级完成，模块将重启');
    }
  }

  bool _verifyPage(Uint8List data) {
    final pages = _pages;
    if (pages == null || _index < 0 || _index >= pages.length) return false;
    final expect = pages[_index].raw;
    if (data.length != expect.length) return false;
    for (var i = 0; i < data.length; i++) {
      if (data[i] != expect[i]) return false;
    }
    return true;
  }

  void _writeNext() {
    final pages = _pages;
    if (pages == null || !_ing) return;
    if (_index == -1) {
      onLog('发送开始升级 0x53');
      onSend(OpOta.start, builder.buildStart());
      return;
    }
    if (_index < pages.length) {
      if (++_retry >= 10) {
        _fail('多次写入失败 @页 $_index');
        return;
      }
      final p = pages[_index];
      onLog('写页 $_index/${pages.length} '
          '(校验 0x${p.check16.toRadixString(16).toUpperCase()})');
      onProgress(_index / pages.length);
      onSend(OpOta.page, p.raw);
      return;
    }
    // 全部写完 → 校验阶段（0x52）或直接完成
    onLog('全部页已写，开始校验…');
    _verifying = true;
    _index = -1;
    _readNext(Uint8List(0));
  }

  void _readNext(Uint8List response) {
    final pages = _pages;
    if (pages == null || !_ing) return;
    if (!_verifying) return;
    if (_index == -1) {
      _index = 0;
      _retry = 0;
      onSend(OpOta.verify, builder.buildVerify(_index));
      return;
    }
    if (_index < pages.length) {
      if (response.length > 1 && !_verifyPage(response)) {
        if (++_retry >= 5) {
          _fail('多次校验失败 @页 $_index');
          return;
        }
      } else {
        _index++;
        _retry = 0;
      }
      onProgress(_index / pages.length);
      onSend(OpOta.verify, builder.buildVerify(_index));
      return;
    }
    onSend(OpOta.done, builder.buildDone());
  }

  void _fail(String msg) {
    _ing = false;
    onLog('OTA 失败：$msg');
    onFinished(false, msg);
  }
}
