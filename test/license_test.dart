import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:real_tsl/core/flavor.dart';
import 'package:real_tsl/core/license.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 测试用固定 UID：11 22 33 44 55 66 77 88 99 AA BB CC DD EE
Uint8List uidA() => Uint8List.fromList([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
    0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE]);

Uint8List uidB() => Uint8List.fromList(List.filled(14, 0x01));

// Tsl控制 分支使用独立盐（#TSLCTL / TSLCTL-PWD），同一 VIN+UID 的识别码与密码
// 与 R1al 不同：前 4 位相同，后 4 位与密码不同。测试按编译分支取期望值。
final String expIdA1 = kControl ? 'KARGGG7N' : 'KARGIQY3';
final String expIdA2 = kControl ? 'ZLHUTQCL' : 'ZLHU94CP';
final String expIdB = kControl ? 'VG74Q4I7' : 'VG74N9NZ';
final String expPwd1 = kControl ? '73783147' : '50208050';
final String expPwd2 = kControl ? '97079558' : '46121036';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('识别码（车架号 + UID）与生成器一致', () {
    expect(License.idCode('LFV2A21K7P3000001', uidA()), expIdA1);
    expect(License.idCode('LSGKB54H8NG000001', uidA()), expIdA2);
  });

  test('换设备 UID 识别码即变，同一 VIN 不再通用', () {
    final a = License.idCode('LFV2A21K7P3000001', uidA());
    final b = License.idCode('LFV2A21K7P3000001', uidB());
    expect(a, isNot(b));
    expect(b, expIdB);
    expect(License.idCode('LFV2A21K7P3000001', null), '');
    expect(License.idCode('LFV2A21K7P3000001', Uint8List(5)), '');
  });

  test('启动密码为 8 位且与生成器一致', () {
    expect(License.passwordFor(expIdA1), expPwd1);
    expect(License.passwordFor(expIdA2), expPwd2);
    expect(License.passwordFor(expIdA1).length, 8);
  });

  test('校验通过 / 失败', () {
    expect(License.verify(expIdA1, expPwd1), isTrue);
    expect(License.verify(expIdA1, expPwd2), isFalse);
    expect(License.verify('', expPwd1), isFalse);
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
    await License.unlock(expIdA1);
    expect(License.failCount, 0);
    expect(License.lockUntilMs, 0);
    expect(await License.isUnlocked(expIdA1), isTrue);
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
    await License.unlock(expIdA1);
    expect(await License.isForeign(expIdA1), isFalse);
    expect(await License.isForeign(expIdA2), isTrue);
  });
}
