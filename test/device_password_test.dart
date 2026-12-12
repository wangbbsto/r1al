import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:real_tsl/core/ble/ble_service.dart';

/// 多模块切换：密码必须按「蓝牙名称下方那串设备 id」各存一份。
/// 旧实现只有一条全局 ble_password + 上次认证地址比对，切来切去每次都要重输。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const a = '4EF9D446-5FC5-FEBA-5EB9-3F9F7DFA159F';
  const b = '9781922C-F7F7-375A-F8D0-39BF98BB4C95';

  test('两台设备各自保存/读取密码，互不影响', () async {
    SharedPreferences.setMockInitialValues({});
    await BleService.savePasswordFor(a, '1234');
    await BleService.savePasswordFor(b, '8888');
    expect(await BleService.loadPasswordFor(a), '1234');
    expect(await BleService.loadPasswordFor(b), '8888');
    // 地址大小写不敏感
    expect(await BleService.loadPasswordFor(a.toLowerCase()), '1234');
    // 没存过的设备不给密码（不会拿别的模块的密码去试）
    expect(await BleService.loadPasswordFor('AA-BB-CC'), '');
  });

  test('旧版全局密码在同地址时迁移到按设备存储', () async {
    SharedPreferences.setMockInitialValues({
      'ble_password': '6666',
      'last_device_mac': a,
      'last_device_name': 'TSL9',
    });
    expect(await BleService.loadPasswordFor(a), '6666');
    // 另一台设备不能复用这台的密码
    expect(await BleService.loadPasswordFor(b), '');
  });

  test('删除某台设备只清它自己的密码', () async {
    SharedPreferences.setMockInitialValues({});
    await BleService.savePasswordFor(a, '1234');
    await BleService.savePasswordFor(b, '8888');
    await BleService.clearPasswordFor(a);
    expect(await BleService.loadPasswordFor(a), '');
    expect(await BleService.loadPasswordFor(b), '8888');
  });
}
