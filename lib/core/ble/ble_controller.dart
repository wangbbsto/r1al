/// BLE 控制器：封装 BleService + UID 缓存 + 密码保存 + 常用操作
library;

import 'dart:typed_data';

import 'ble_service.dart';

class BleController {
  final BleService ble = BleService();

  /// 模块 UID（0xA0 设备信息帧 byte4..17，14B）。
  /// 由 [BleService] 在收到设备信息帧时自动回填，0xA4/0xA5/0xAD/0xAF/0xF0 依赖它。
  Uint8List? get uid => ble.uid;

  /// 兼容旧接口：外部显式注入 UID
  void setDeviceInfo(Uint8List data) {
    if (data.length >= 18) {
      ble.uid = Uint8List.fromList(data.sublist(4, 18));
    }
  }

  /// 蓝牙密码按设备 id 存取（`ble_passwords_by_id_v1`），
  /// 旧全局键 `ble_password` 仅作同地址迁移兼容，不再作为读取入口。
  Future<void> saveKey(String code) =>
      BleService.savePasswordFor(ble.deviceAddress.value, code);

  Future<String?> getSavedKey() async {
    final v = await BleService.loadPasswordFor(ble.deviceAddress.value);
    return v.isEmpty ? null : v;
  }

  Future<void> sendBleKey(String code) => ble.bleKey(code);

  /// 模拟滚轮：官方走 0xBB 功能码（不是 0xA2 按键事件）
  Future<void> wheel(int code) => ble.execFun(code);

  /// 车门等车辆控制
  Future<void> vehicle(int cmd) => ble.vehicleCtrl(cmd);

  /// 重启模块（需要 UID）
  Future<bool> reboot() async {
    final u = uid;
    if (u == null) return false;
    await ble.reboot(u);
    return true;
  }
}
