import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/ble/ble_service.dart';

void main() {
  group('BleService.uuidEq', () {
    const full = '0000fff0-0000-1000-8000-00805f9b34fb';
    const fullUpper = '0000FFF0-0000-1000-8000-00805F9B34FB';

    test('完整格式 相等', () {
      expect(BleService.uuidEq(full, full), isTrue);
      expect(BleService.uuidEq(full, fullUpper), isTrue);
    });

    test('16-bit 短格式 == 完整格式', () {
      // Guid.str 对 16-bit UUID 返回 'fff0'
      expect(BleService.uuidEq('fff0', full), isTrue);
      expect(BleService.uuidEq('FFF0', full), isTrue);
      expect(BleService.uuidEq('fff1', BleService.charUuid), isTrue);
    });

    test('32-bit 短格式 == 完整格式', () {
      expect(
          BleService.uuidEq('12345678', '12345678-0000-1000-8000-00805f9b34fb'),
          isTrue);
    });

    test('无连字符完整格式 == 连字符完整格式', () {
      expect(
          BleService.uuidEq('0000fff000001000800000805f9b34fb', full), isTrue);
    });

    test('不同 UUID 不相等', () {
      expect(BleService.uuidEq('fff0', 'fff1'), isFalse);
      expect(BleService.uuidEq(full, BleService.charUuid), isFalse);
    });
  });
}
