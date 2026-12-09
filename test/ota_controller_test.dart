// OtaController 状态机测试：逐帧驱动，核对官方协议响应处理（防砖关键）。
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/proto/ota.dart';
import 'package:real_tsl/core/proto/opcodes.dart';

class _Harness {
  final Uint8List uid =
      Uint8List.fromList(List<int>.generate(14, (i) => i + 1));
  final List<(int, Uint8List)> sent = [];
  final List<String> logs = [];
  bool awaitReconnect = false;
  bool? finished;
  String? finishedMsg;
  double progress = -1;
  late OtaController ctrl;

  _Harness({required int isApp, bool skipPrepare = false}) {
    ctrl = OtaController(
      builder: OtaBuilder(
          pageSize: OtaBuilder.fixedPageSize, uid: uid, isApp: isApp),
      onSend: (t, d) async {
        sent.add((t, Uint8List.fromList(d)));
      },
      onLog: (m) => logs.add(m),
      onProgress: (p) => progress = p,
      onFinished: (ok, m) {
        finished = ok;
        finishedMsg = m;
      },
      onAwaitReconnect: () => awaitReconnect = true,
      skipPrepare: skipPrepare,
    );
  }

  int get pageCount {
    final b =
        OtaBuilder(pageSize: OtaBuilder.fixedPageSize, uid: uid, isApp: 1);
    return b.buildPages(_bin).length;
  }

  static final Uint8List _bin = Uint8List(1024 * 2); // 2 整页
}

void main() {
  test('运行固件完整成功流程（0x55→0xA0→0x53→0x57×N→0x45）', () async {
    final h = _Harness(isApp: 1);
    h.ctrl.start(_Harness._bin);
    expect(h.sent.last.$1, OpOta.prepare); // 先 0x55

    // 0x55 回 [1] → 等待重连
    h.ctrl.onRx(OpOta.prepare, Uint8List.fromList([1]));
    expect(h.awaitReconnect, isTrue);
    expect(h.sent.last.$1, OpOta.prepare); // 等待期间不发新帧

    // 重连后收到 0xA0：按官方先缓 300ms 让 Boot 收尾，不立刻发 0x53
    h.ctrl.onRx(0xA0, Uint8List(0));
    expect(h.sent.last.$1, OpOta.prepare);
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(h.sent.last.$1, OpOta.start);

    // 0x53 回 [isApp]，不校验
    h.ctrl.onRx(OpOta.start, Uint8List.fromList([1]));
    expect(h.sent.last.$1, OpOta.page);

    // 逐页 ACK
    final n = h.pageCount;
    for (var i = 0; i < n; i++) {
      expect(h.sent.last.$1, OpOta.page);
      h.ctrl.onRx(OpOta.page, Uint8List.fromList([0]));
    }
    // 全部写完 → 0x45
    expect(h.sent.last.$1, OpOta.done);
    h.ctrl.onRx(OpOta.done, Uint8List.fromList([1]));
    expect(h.finished, isTrue);
    expect(h.progress, 1.0);
  });

  test('0x55 回 [0]（isApp=1，无需重启）→ 直接 0x53', () {
    final h = _Harness(isApp: 1);
    h.ctrl.start(_Harness._bin);
    h.ctrl.onRx(OpOta.prepare, Uint8List.fromList([0]));
    expect(h.awaitReconnect, isFalse);
    expect(h.sent.last.$1, OpOta.start); // 不等待重连
  });

  test('0x57 空帧（length=0）= ACK（官方 87&&0===length）', () {
    final h = _Harness(isApp: 1);
    h.ctrl.start(_Harness._bin);
    h.ctrl.onRx(OpOta.prepare, Uint8List.fromList([0]));
    h.ctrl.onRx(OpOta.start, Uint8List.fromList([1]));
    final firstPage = h.sent.last.$2;
    expect(firstPage.length, OtaBuilder.fixedPageSize);
    // 空帧 ACK：应推进到下一页
    h.ctrl.onRx(OpOta.page, Uint8List(0));
    expect(h.sent.last.$1, OpOta.page);
    // 第二页的序号应为 1
    expect((h.sent.last.$2[0] << 8) | h.sent.last.$2[1], 1);
  });

  test('0x57 回显整页（逐字节一致）= ACK', () {
    final h = _Harness(isApp: 1);
    h.ctrl.start(_Harness._bin);
    h.ctrl.onRx(OpOta.prepare, Uint8List.fromList([0]));
    h.ctrl.onRx(OpOta.start, Uint8List.fromList([1]));
    final page = h.sent.last.$2;
    h.ctrl.onRx(OpOta.page, Uint8List.fromList(page)); // 回显
    expect((h.sent.last.$2[0] << 8) | h.sent.last.$2[1], 1); // 已推进
  });

  test('0x57 错误内容（非空非0非整页）→ 不推进，重发同页', () {
    final h = _Harness(isApp: 1);
    h.ctrl.start(_Harness._bin);
    h.ctrl.onRx(OpOta.prepare, Uint8List.fromList([0]));
    h.ctrl.onRx(OpOta.start, Uint8List.fromList([1]));
    expect((h.sent.last.$2[0] << 8) | h.sent.last.$2[1], 0);
    h.ctrl.onRx(OpOta.page, Uint8List.fromList([9])); // 非法 ACK
    // 立即重发同一页（序号仍 0）
    expect(h.sent.last.$1, OpOta.page);
    expect((h.sent.last.$2[0] << 8) | h.sent.last.$2[1], 0);
  });

  test('BOOT 固件（isApp=0）：skipPrepare 直接 0x53', () {
    final h = _Harness(isApp: 0, skipPrepare: true);
    h.ctrl.start(_Harness._bin);
    expect(h.sent.last.$1, OpOta.start); // 无 0x55
    h.ctrl.onRx(OpOta.start, Uint8List.fromList([0]));
    expect(h.sent.last.$1, OpOta.page);
  });

  test('0x53 回 [1,1] → 需 0x52 读回校验；短响应不判成功', () {
    final h = _Harness(isApp: 1);
    h.ctrl.start(_Harness._bin);
    h.ctrl.onRx(OpOta.prepare, Uint8List.fromList([0]));
    // isRead：回 [isApp,1]
    h.ctrl.onRx(OpOta.start, Uint8List.fromList([1, 1]));
    // 写完所有页
    final n = h.pageCount;
    for (var i = 0; i < n; i++) {
      h.ctrl.onRx(OpOta.page, Uint8List.fromList([0]));
    }
    // 进入 0x52 校验
    expect(h.sent.last.$1, OpOta.verify);
    // 短响应（length=1）→ 不判成功，重发同页 verify（不推进）
    final idxBefore = (h.sent.last.$2[0] << 8) | h.sent.last.$2[1];
    h.ctrl.onRx(OpOta.verify, Uint8List.fromList([0]));
    expect(h.sent.last.$1, OpOta.verify);
    final idxAfter = (h.sent.last.$2[0] << 8) | h.sent.last.$2[1];
    expect(idxAfter, idxBefore); // 未推进
  });

  test('0x52 完整回显逐字节一致 → 推进，全部校验后 0x45', () {
    final h = _Harness(isApp: 1);
    h.ctrl.start(_Harness._bin);
    h.ctrl.onRx(OpOta.prepare, Uint8List.fromList([0]));
    h.ctrl.onRx(OpOta.start, Uint8List.fromList([1, 1]));
    final n = h.pageCount;
    for (var i = 0; i < n; i++) {
      h.ctrl.onRx(OpOta.page, Uint8List.fromList([0]));
    }
    // 每页用对应整页回显（_bin 内容全 0，仅前 2B 为序号）
    for (var i = 0; i < n; i++) {
      final verifyReq = h.sent.last.$2; // [seqHi,seqLo,uid]
      final seq = (verifyReq[0] << 8) | verifyReq[1];
      final page = Uint8List(OtaBuilder.fixedPageSize); // 内容全 0
      page[0] = (seq >> 8) & 0xFF;
      page[1] = seq & 0xFF;
      h.ctrl.onRx(OpOta.verify, page);
    }
    expect(h.sent.last.$1, OpOta.done);
    h.ctrl.onRx(OpOta.done, Uint8List.fromList([1]));
    expect(h.finished, isTrue);
  });

  test('已是分页格式的文件（1026 对齐+序号）→ 直接切片，不再加序号层', () {
    final uid = Uint8List(14);
    final b =
        OtaBuilder(pageSize: OtaBuilder.fixedPageSize, uid: uid, isApp: 1);
    // 构造 2 页已分页镜像（每页 1026，前 2B 为序号）
    final paged = Uint8List(1026 * 2);
    paged[1026] = 0; // 页1 seqHi
    paged[1027] = 1; // 页1 seqLo
    final pages = b.buildPages(paged);
    expect(pages.length, 2);
    expect(pages[0].raw.length, 1026);
    expect(pages[1].raw.length, 1026);
    expect((pages[1].raw[0] << 8) | pages[1].raw[1], 1);
  });

  test('裸固件（1024 对齐）→ 重切，补序号', () {
    final b = OtaBuilder(
        pageSize: OtaBuilder.fixedPageSize, uid: Uint8List(14), isApp: 1);
    final pages = b.buildPages(Uint8List(1024 * 2));
    expect(pages.length, 2);
    expect((pages[0].raw[0] << 8) | pages[0].raw[1], 0);
    expect((pages[1].raw[0] << 8) | pages[1].raw[1], 1);
  });
}
