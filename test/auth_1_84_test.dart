import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/ble/ble_service.dart';
import 'package:real_tsl/core/proto/frame.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('1.84 口径：未发 0xA8 时首帧有效 0xA0（≥18B）即认证通过', () async {
    // 《Boot刷写_修复逻辑》2.2.13：TSL9 对正确密码静默接受、只回 1 帧 0xA0。
    // 若要求"先发过 0xA8 才认证"，App 停在未认证态，模块接受 0x53 却静默
    // 丢弃所有 0x57（BOOT 刷写页 0 无 ACK 的根因）。
    final ble = BleService();
    ble.injectNotify(TslFrame.encode(0xA0, List<int>.filled(76, 0x11)));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ble.authenticated.value, isTrue);
  });

  test('0xA8=0 明确拒绝优先：拒绝后 0xA0 不再自动认证', () async {
    final ble = BleService();
    ble.injectNotify(TslFrame.encode(0xA8, const [0]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    ble.injectNotify(TslFrame.encode(0xA0, List<int>.filled(76, 0x11)));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ble.authenticated.value, isFalse);
  });
}
