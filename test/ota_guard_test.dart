import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/proto/opcodes.dart';
import 'package:real_tsl/core/proto/ota.dart';

/// 固件/BOOT 刷写红线回归（docs/固件刷写红线.md）。
/// 任何连接、认证、页面、订阅改动都不许改变这里锁死的行为。
OtaController _controller({
  required int isApp,
  required List<int> sent,
  required List<String> logs,
  required void Function(bool ok, String msg) onFinished,
}) {
  return OtaController(
    builder: OtaBuilder(pageSize: 1026, uid: Uint8List(14), isApp: isApp),
    onSend: (type, data) async => sent.add(type),
    onLog: logs.add,
    onProgress: (_) {},
    onFinished: onFinished,
    onAwaitReconnect: () {},
  );
}

void main() {
  test('BOOT 刷写：0x55[1] → 0x53[0] → 页 0，无关帧不清超时，空 0x57 算 ACK', () {
    fakeAsync((async) {
      final sent = <int>[];
      final logs = <String>[];
      String? result;
      final c = _controller(
        isApp: 0,
        sent: sent,
        logs: logs,
        onFinished: (ok, msg) => result = '$ok:$msg',
      );
      c.start(Uint8List(4096)); // 4 页 BOOT 固件
      async.elapse(const Duration(milliseconds: 10));
      expect(sent, [OpOta.prepare]);

      c.onRx(OpOta.prepare, Uint8List.fromList([1]));
      async.elapse(const Duration(milliseconds: 10));
      expect(sent, [OpOta.prepare, OpOta.start]);

      c.onRx(OpOta.start, Uint8List.fromList([0]));
      async.elapse(const Duration(milliseconds: 10));
      expect(sent, [OpOta.prepare, OpOta.start, OpOta.page]);

      // 0xB0 / 0xA0 等无关帧不得影响写页等待（红线 8）
      // BOOT 超时按官方小程序 3000ms（带响应写，整页分包耗时更长）
      async.elapse(const Duration(milliseconds: 600));
      c.onRx(Op.gaugeSub, Uint8List(4));
      async.elapse(const Duration(milliseconds: 2300)); // 累计 2900ms 未超时
      expect(sent.where((t) => t == OpOta.page).length, 1);
      async.elapse(const Duration(milliseconds: 200)); // 累计 3100ms → 重发页 0
      expect(sent.where((t) => t == OpOta.page).length, 2);

      // 空 0x57 = ACK（红线 5），推进到下一页
      c.onRx(OpOta.page, Uint8List(0));
      async.elapse(const Duration(milliseconds: 10));
      expect(sent.where((t) => t == OpOta.page).length, 3);
      expect(result, isNull);
    });
  });

  test('运行固件超时仍是 1200ms（BOOT 改 3000ms 不影响正常刷写）', () {
    fakeAsync((async) {
      final sent = <int>[];
      final logs = <String>[];
      final c = _controller(
        isApp: 1,
        sent: sent,
        logs: logs,
        onFinished: (ok, msg) {},
      );
      c.start(Uint8List(20480));
      async.elapse(const Duration(milliseconds: 10));
      c.onRx(OpOta.prepare, Uint8List.fromList([0])); // 无需重启，直接 0x53
      async.elapse(const Duration(milliseconds: 10));
      c.onRx(OpOta.start, Uint8List.fromList([1]));
      async.elapse(const Duration(milliseconds: 10));
      expect(sent.where((t) => t == OpOta.page).length, 1);
      async.elapse(const Duration(milliseconds: 1000)); // 1100ms 未超时
      expect(sent.where((t) => t == OpOta.page).length, 1);
      async.elapse(const Duration(milliseconds: 200)); // 1300ms → 重发页 0
      expect(sent.where((t) => t == OpOta.page).length, 2);
    });
  });

  test('0x57 单字节非 0 = 模块明确拒绝，立即终止不重试', () {
    fakeAsync((async) {
      final sent = <int>[];
      final logs = <String>[];
      String? result;
      final c = _controller(
        isApp: 0,
        sent: sent,
        logs: logs,
        onFinished: (ok, msg) => result = '$ok:$msg',
      );
      c.start(Uint8List(4096));
      async.elapse(const Duration(milliseconds: 10));
      c.onRx(OpOta.prepare, Uint8List.fromList([1]));
      c.onRx(OpOta.start, Uint8List.fromList([0]));
      async.elapse(const Duration(milliseconds: 10));
      c.onRx(OpOta.page, Uint8List.fromList([2]));
      async.elapse(const Duration(seconds: 30));
      expect(result, startsWith('false:固件校验失败'));
      expect(sent.where((t) => t == OpOta.page).length, 1);
    });
  });

  test('Boot 态刷 BOOT：0x55 回 [0] 直接失败，文案用官方原文', () {
    fakeAsync((async) {
      final sent = <int>[];
      final logs = <String>[];
      String? result;
      final c = _controller(
        isApp: 0,
        sent: sent,
        logs: logs,
        onFinished: (ok, msg) => result = '$ok:$msg',
      );
      c.start(Uint8List(4096));
      async.elapse(const Duration(milliseconds: 10));
      c.onRx(OpOta.prepare, Uint8List.fromList([0]));
      expect(result, contains('只能升级<运行固件>'));
      expect(result, contains('不能升级<BOOT启动固件>'));
      expect(sent, [OpOta.prepare]); // 不许继续发 0x53
    });
  });

  test('运行固件：0x55[0] 直接 0x53，0x53 首字节必须是 isApp', () {
    fakeAsync((async) {
      final sent = <int>[];
      final logs = <String>[];
      String? result;
      final c = _controller(
        isApp: 1,
        sent: sent,
        logs: logs,
        onFinished: (ok, msg) => result = '$ok:$msg',
      );
      c.start(Uint8List(20480));
      async.elapse(const Duration(milliseconds: 10));
      c.onRx(OpOta.prepare, Uint8List.fromList([0]));
      async.elapse(const Duration(milliseconds: 10));
      expect(sent, [OpOta.prepare, OpOta.start]);
      c.onRx(OpOta.start, Uint8List.fromList([1]));
      async.elapse(const Duration(milliseconds: 10));
      expect(sent, [OpOta.prepare, OpOta.start, OpOta.page]);
      expect(result, isNull);
    });
  });
}
