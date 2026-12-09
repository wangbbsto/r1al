import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/license.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 测试用固定 UID：11 22 33 44 55 66 77 88 99 AA BB CC DD EE
Uint8List uidA() => Uint8List.fromList([
      0x11,
      0x22,
      0x33,
      0x44,
      0x55,
      0x66,
      0x77,
      0x88,
      0x99,
      0xAA,
      0xBB,
      0xCC,
      0xDD,
      0xEE
    ]);

Uint8List uidB() => Uint8List.fromList(List.filled(14, 0x01));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('识别码（车架号 + UID）与生成器一致', () {
    expect(License.idCode('LFV2A21K7P3000001', uidA()), 'KARGIQY3');
    expect(License.idCode('LSGKB54H8NG000001', uidA()), 'ZLHU94CP');
  });

  test('换设备 UID 识别码即变，同一 VIN 不再通用', () {
    final a = License.idCode('LFV2A21K7P3000001', uidA());
    final b = License.idCode('LFV2A21K7P3000001', uidB());
    expect(a, isNot(b));
    expect(b, 'VG74N9NZ');
    expect(License.idCode('LFV2A21K7P3000001', null), '');
    expect(License.idCode('LFV2A21K7P3000001', Uint8List(5)), '');
  });

  test('启动密码为 8 位且与生成器一致', () {
    expect(License.passwordFor('KARGIQY3'), '50208050');
    expect(License.passwordFor('ZLHU94CP'), '46121036');
    expect(License.passwordFor('KARGIQY3').length, 8);
  });

  test('校验通过 / 失败', () {
    expect(License.verify('KARGIQY3', '50208050'), isTrue);
    expect(License.verify('KARGIQY3', '50208051'), isFalse);
    expect(License.verify('', '50208050'), isFalse);
  });

  test('连续 4 次错误延迟递增，第 5 次锁定 10 分钟', () async {
    SharedPreferences.setMockInitialValues({});
    await License.resetFails();
    final delays = <int>[];
    for (var i = 0; i < 4; i++) {
      await License.recordFail();
      delays.add(License.retryDelaySeconds());
    }
    expect(delays, [1, 2, 4, 8]);
    expect(License.lockRemainSeconds(), 0);

    await License.recordFail();
    expect(License.failCount, 0);
    final left = License.lockRemainSeconds();
    expect(left, greaterThan(590));
    expect(left, lessThanOrEqualTo(600));
  });

  test('解锁成功清空错误记录', () async {
    SharedPreferences.setMockInitialValues({});
    await License.resetFails();
    await License.recordFail();
    await License.recordFail();
    expect(License.failCount, 2);
    await License.unlock('KARGIQY3');
    expect(License.failCount, 0);
    expect(License.lockUntilMs, 0);
    expect(await License.isUnlocked('KARGIQY3'), isTrue);
  });

  test('从 0xA0 配置帧取 VIN（偏移 46，长度 17）', () {
    final cfg = Uint8List(80);
    final vin = 'LFV2A21K7P3000001';
    for (var i = 0; i < vin.length; i++) {
      cfg[46 + i] = vin.codeUnitAt(i);
    }
    expect(License.vinFromConfig(cfg), 'LFV2A21K7P3000001');
    expect(License.vinFromConfig(Uint8List(40)), '');
  });

  test('换车判定：存档与当前识别码不同即视为外来', () async {
    SharedPreferences.setMockInitialValues({});
    await License.unlock('KARGIQY3');
    expect(await License.isForeign('KARGIQY3'), isFalse);
    expect(await License.isForeign('ZLHU94CP'), isTrue);
  });
}
