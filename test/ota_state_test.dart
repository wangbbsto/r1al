import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/proto/ota.dart';

/// 用假 onSend 记录发出的帧，验证「重启后等 0xA0 再发 0x53」和「0x53 被拒重发」。
void main() {
  final uid = Uint8List.fromList(List<int>.generate(14, (i) => 0x10 + i));
  late List<({int type, Uint8List data})> sent;
  late OtaController c;
  var awaitReconnect = 0;
  bool? finishedOk;

  tearDown(() => c.abort());

  setUp(() {
    sent = [];
    awaitReconnect = 0;
    finishedOk = null;
    c = OtaController(
      builder: OtaBuilder(pageSize: 1026, uid: uid, isApp: 1),
      onSend: (t, d) async {
        sent.add((type: t, data: d));
      },
      onLog: (_) {},
      onProgress: (_) {},
      onFinished: (ok, _) => finishedOk = ok,
      onAwaitReconnect: () => awaitReconnect++,
    );
  });

  test('0x55 回 [1] → 重启 → 收 0xA0 后才发 0x53（不早发）', () async {
    final bin = Uint8List(1024 * 2);
    c.start(bin);
    expect(sent.single.type, 0x55);
    expect(sent.single.data.length, 15); // is_app + UID×14
    expect(sent.single.data.sublist(1), uid);

    c.onRx(0x55, Uint8List.fromList([1]));
    expect(awaitReconnect, 1);
    // 重连后不应立刻发 0x53
    c.resumeAfterReconnect();
    expect(sent.where((e) => e.type == 0x53), isEmpty);

    // 收到 Boot 的 0xA0 → 300ms 后发 0x53
    c.onRx(0xA0, Uint8List.fromList([19, 1, 2, 3]));
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(sent.where((e) => e.type == 0x53).length, 1);
  });

  test('0x53 先回 [0] → 延迟重发，回 [1] 后开始写页', () async {
    c.start(Uint8List(1024 * 2));
    c.onRx(0x55, Uint8List.fromList([1]));
    c.onRx(0xA0, Uint8List.fromList([19, 0]));
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(sent.where((e) => e.type == 0x53).length, 1);

    c.onRx(0x53, Uint8List.fromList([0]));
    await Future<void>.delayed(const Duration(milliseconds: 1400));
    expect(sent.where((e) => e.type == 0x53).length, 2, reason: '被拒后应重发 0x53');

    c.onRx(0x53, Uint8List.fromList([1]));
    expect(sent.last.type, 0x57, reason: '接受后立刻写第 0 页');
    expect(finishedOk, isNull);
  });

  test('无关帧（0xB0）不清超时计时器', () async {
    c.start(Uint8List(1024 * 2));
    c.onRx(0x55, Uint8List.fromList([1]));
    c.resumeAfterReconnect();
    c.onRx(0xA0, Uint8List.fromList([19, 1]));
    // 等 0x53 发出后，塞一帧 gauge
    await Future<void>.delayed(const Duration(milliseconds: 450));
    final startCount = sent.where((e) => e.type == 0x53).length;
    c.onRx(0xB0, Uint8List.fromList([1, 2, 3]));
    // 特控口径 1200ms 超时：等 1.4s 应至少重发一次；
    // 若 gauge 帧误清计时器则一次都不会重发。
    await Future<void>.delayed(const Duration(milliseconds: 1400));
    expect(sent.where((e) => e.type == 0x53).length,
        greaterThanOrEqualTo(startCount + 1));
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('0x55 回 [1] 后链路断开 → 不判失败，等重连再发 0x53', () async {
    c.start(Uint8List(1024 * 2));
    c.onRx(0x55, Uint8List.fromList([1]));
    expect(awaitReconnect, 1);
    c.resumeAfterReconnect();
    // 模拟 Boot 切换中写失败（未连接）
    c.onSendError(Exception('not connected'));
    expect(finishedOk, isNull, reason: 'Boot 窗口内断链不能判升级失败');
    await Future<void>.delayed(const Duration(milliseconds: 1700));
    expect(awaitReconnect, 2, reason: '应重新进入等待重连');
  });
}
