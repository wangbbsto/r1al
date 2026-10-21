/// BLE 连接层：扫描/连接 FFF0-FFF1、MTU、写无响应、帧收发
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../proto/frame.dart';
import '../proto/opcodes.dart';

class BleDeviceInfo {
  final String name;
  final String address;
  BleDeviceInfo(this.name, this.address);
}

enum BleState { idle, scanning, connecting, connected, disconnected }

class BleService {
  static const String serviceUuid = '0000fff0-0000-1000-8000-00805f9b34fb';
  static const String charUuid = '0000fff1-0000-1000-8000-00805f9b34fb';
  static const int mtu = 247;

  final ValueNotifier<BleState> state = ValueNotifier(BleState.idle);
  final ValueNotifier<String> deviceName = ValueNotifier('');
  final ValueNotifier<String> deviceAddress = ValueNotifier('');
  final ValueNotifier<bool> connected = ValueNotifier(false);
  final ValueNotifier<List<BleDeviceInfo>> scanResults =
      ValueNotifier(const []);
  final StreamController<({int type, Uint8List data})> _rxFrames =
      StreamController.broadcast();

  BluetoothDevice? _device;
  BluetoothCharacteristic? _txChar;
  StreamSubscription? _scanSub;
  final FrameAccumulator _acc = FrameAccumulator();

  Stream<({int type, Uint8List data})> get rxFrames => _rxFrames.stream;

  bool get isConnected => connected.value;

  void dispose() {
    _scanSub?.cancel();
    _rxFrames.close();
  }

  /// 开始扫描（Android 12+ 需已授权）
  Future<void> startScan() async {
    if (await FlutterBluePlus.isSupported == false) {
      state.value = BleState.idle;
      return;
    }
    state.value = BleState.scanning;
    scanResults.value = const [];
    try {
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 20));
      _scanSub?.cancel();
      _scanSub = FlutterBluePlus.scanResults.listen((results) {
        scanResults.value = results
            .where((r) => r.device.platformName.isNotEmpty)
            .map((r) =>
                BleDeviceInfo(r.device.platformName, r.device.remoteId.str))
            .toList();
      });
      state.value = BleState.idle;
    } catch (e) {
      state.value = BleState.idle;
      rethrow;
    }
  }

  Future<void> stopScan() async {
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
  }

  /// 连接指定设备（connect 自带 mtu 参数）
  Future<void> connect(BleDeviceInfo info) async {
    state.value = BleState.connecting;
    deviceName.value = info.name;
    deviceAddress.value = info.address;
    try {
      BluetoothDevice? already = FlutterBluePlus.connectedDevices
          .where((d) => d.remoteId.str == info.address)
          .firstOrNull;
      final device = already ??
          BluetoothDevice(remoteId: DeviceIdentifier(info.address));
      await device.connect(timeout: const Duration(seconds: 20), mtu: mtu);
      _device = device;
      await device.discoverServices();
      final service = device.servicesList
          .where((s) => s.uuid.str.toLowerCase() == serviceUuid)
          .firstOrNull;
      if (service == null) {
        throw Exception('未找到服务 FFF0');
      }
      final ch = service.characteristics
          .where((c) => c.uuid.str.toLowerCase() == charUuid)
          .firstOrNull;
      if (ch == null) {
        throw Exception('未找到特征 FFF1');
      }
      _txChar = ch;
      await ch.setNotifyValue(true);
      ch.onValueReceived.listen(_onNotify);
      connected.value = true;
      state.value = BleState.connected;
    } catch (e) {
      connected.value = false;
      state.value = BleState.disconnected;
      rethrow;
    }
  }

  void _onNotify(List<int> data) {
    final frames = _acc.push(Uint8List.fromList(data));
    for (final f in frames) {
      _rxFrames.add((type: f.type, data: f.data));
    }
  }

  /// 发送业务帧（0x55 0x7F 封装 + 分包）
  Future<void> send(int type, List<int> data) async {
    final ch = _txChar;
    if (ch == null) throw Exception('未连接');
    final frame = TslFrame.encode(type, data);
    final parts = TslFrame.split(frame, mtu);
    for (final part in parts) {
      await ch.write(part, withoutResponse: true);
    }
  }

  /// 查询设备信息（0xA0）
  Future<void> queryInfo() => send(Op.queryInfo, const []);

  /// 写参数表（0xA3，178B）
  Future<void> writeParams(List<int> table) => send(Op.writeParams, table);

  /// 按键事件（模拟滚轮 1-5 / 释放 6）
  Future<void> keyEvent(int key) => send(Op.keyEvent, [key]);

  /// 车辆控制
  Future<void> vehicleCtrl(int cmd) => send(Op.vehicleCtrl, [cmd]);

  /// BLE 密码校验（4×charCode）
  Future<void> bleKey(String code) =>
      send(Op.bleKey, code.codeUnits.take(4).toList());

  /// 重启 / 恢复默认（UID 14B）
  Future<void> reboot(Uint8List uid) => send(Op.reboot, uid);
  Future<void> restoreDefault(Uint8List uid) => send(Op.restoreDefault, uid);

  /// 自定义直发（调试页）
  Future<void> custom(List<int> data) => send(Op.custom, data);

  /// D933 帧/裸帧直接下发（不走 0x55 0x7F 封装，单包直写）
  Future<void> sendRaw(Uint8List frame) async {
    final ch = _txChar;
    if (ch == null) throw Exception('未连接');
    await ch.write(frame, withoutResponse: true);
  }

  Future<void> disconnect() async {
    try {
      await _device?.disconnect();
    } catch (_) {}
    connected.value = false;
    state.value = BleState.disconnected;
  }
}
