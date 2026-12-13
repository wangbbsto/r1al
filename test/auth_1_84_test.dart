import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/ble/ble_service.dart';
import 'package:real_tsl/core/proto/frame.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  // 2026-12 修复：模块在校验密码前会先推 0xA0 配置帧。
  // 若只看 0xA0 就认证，会出现「一次密码都没发却显示已连接，但指令发不出去」
  // 的假认证（用户实机现象）。认证前提必须是「本轮真的发出过 0xA8」。
  test('防假认证：本轮没发过 0xA8，0xA0 不认证', () async {
    final ble = BleService();
    ble.injectNotify(TslFrame.encode(0xA0, List<int>.filled(76, 0x11)));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ble.authenticated.value, isFalse);
  });

  test('发过 0xA8 后首帧有效 0xA0 即认证（TSL9 静默接受口径）', () async {
    final ble = BleService();
    ble.debugSimulateKeySent('1234');
    ble.injectNotify(TslFrame.encode(0xA0, List<int>.filled(76, 0x11)));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ble.authenticated.value, isTrue);
  });

  test('0xA8=0 明确拒绝优先：即使发过密码，0xA0 也不再自动认证', () async {
    final ble = BleService();
    ble.debugSimulateKeySent('1234');
    ble.injectNotify(TslFrame.encode(0xA8, const [0]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    ble.injectNotify(TslFrame.encode(0xA0, List<int>.filled(76, 0x11)));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ble.authenticated.value, isFalse);
  });

  test('0xA8=1 直接认证', () async {
    final ble = BleService();
    ble.debugSimulateKeySent('2468');
    ble.injectNotify(TslFrame.encode(0xA8, const [1]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ble.authenticated.value, isTrue);
  });
}
