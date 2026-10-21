/// BLE 控制器：封装 BleService + UID 缓存 + 密码保存 + 常用操作
library;

import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import 'ble_service.dart';

class BleController {
  final BleService ble = BleService();

  Uint8List? _uid;
  List<int>? _paramTable;

  Uint8List? get uid => _uid;

  /// 从 0xA0 设备信息响应提取 UID（字节 4..18）
  void setDeviceInfo(Uint8List data) {
    if (data.length >= 18) {
      _uid = Uint8List.sublistView(data, 4, 18);
    }
  }

  Future<void> saveKey(String code) async {
    final p = await SharedPreferences.getInstance();
    await p.setString('ble_key', code);
  }

  Future<String?> getSavedKey() async {
    final p = await SharedPreferences.getInstance();
    return p.getString('ble_key');
  }

  Future<void> sendBleKey(String code) => ble.bleKey(code);

  /// 模拟滚轮
  Future<void> wheel(int key) => ble.keyEvent(key);

  /// 车门等车辆控制
  Future<void> vehicle(int cmd) => ble.vehicleCtrl(cmd);

  /// 写参数表
  Future<void> writeParams(List<int> table) async {
    await ble.writeParams(table);
    _paramTable = List.of(table);
  }

  List<int>? get paramTable => _paramTable;

  /// 重启模块
  Future<void> reboot() async {
    final u = _uid;
    if (u == null) return;
    await ble.reboot(u);
  }
}
