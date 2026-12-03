/// 0xF0 bleHost：模块作为 BLE 主机管理外部蓝牙按钮
/// 帧 = [UID 14B][命令字节]；UID 来自 0xA0 回包 [4..18)
/// ACTION: 1=搜索 2=停止 4=查询已配对 5=连接 7=删除
/// 回包：
///  type3 search: [3][loading][rssi i8][addrType][mac6][name 24B(utf8 percent)]
///  type4 bond:  [4][loading][count][33B×n: rssi,batt,addrType,mac6,name24][0x5A]
///  type6 status:[6][loading][code]
library;

import 'dart:convert';
import 'dart:typed_data';

class BleHostDevice {
  final String mac;
  final String name;
  final int rssi;
  final int addrType;
  final int battery;
  BleHostDevice(this.mac, this.name, this.rssi, this.addrType, this.battery);

  String get addrTypeText => addrType == 1 ? '随机地址' : '公共地址';
  String get rssiText => '$rssi dBm';
  String get signalLevel =>
      rssi >= -55 ? '强' : (rssi >= -75 ? '中' : '弱');
  String get battText => battery > 0 ? '${battery.clamp(0, 99)}%' : '未知';
}

class BleHostCodec {
  static const int uidLen = 14;
  static const actions = {'find': 1, 'stop': 2, 'query': 4, 'connect': 5, 'delete': 7};
  static const statusText = [
    '连接中…',
    '连接成功',
    '连接失败',
    '连接超时',
    '删除成功',
    '配对数已最大',
    '连接数已最大',
  ];

  /// UID：0xA0 回包 [4..18)
  static Uint8List uidOf(Uint8List a0Buf) {
    if (a0Buf.length < 18) return Uint8List(uidLen);
    return Uint8List.fromList(a0Buf.sublist(4, 18));
  }

  static Uint8List createCommand(Uint8List uid, int action) {
    final out = Uint8List(uid.length + 1);
    out.setRange(0, uid.length, uid);
    out[uid.length] = action & 0xFF;
    return out;
  }

  static String _bytesToMac(Uint8List b, int o) => [
        for (var i = 0; i < 6; i++) b[o + i].toRadixString(16).padLeft(2, '0').toUpperCase()
      ].join(':');

  /// percent-encoded utf8 → 字符串
  static String _bytesToString(Uint8List b, int o, int len) {
    var n = Uint8List.fromList(b.sublist(o, o + len));
    var l = n.length;
    while (l > 0 && n[l - 1] == 0) {
      l--;
    }
    n = Uint8List.sublistView(n, 0, l);
    try {
      return utf8.decode(n);
    } catch (_) {
      return '';
    }
  }

  /// 解析 0xF0 回包；返回 (type, devices/statusText)
  static ({int type, List<BleHostDevice> devices, String? status, bool loading})? parse(
      Uint8List b) {
    if (b.length < 3) return null;
    final type = b[0] & 0xFF;
    final loading = b[1] != 0;
    if (type == 3) {
      if (b.length < 10) return null;
      final rssi = b[2].toSigned(8);
      final addrType = b[3] & 0xFF;
      final mac = _bytesToMac(b, 4);
      final name = _bytesToString(b, 8, 24);
      return (
        type: 3,
        devices: [BleHostDevice(mac, name.isEmpty ? '未命名蓝牙设备' : name, rssi, addrType, 0)],
        status: null,
        loading: loading
      );
    }
    if (type == 4) {
      if (b.length < 4) return null;
      final count = b[2] & 0xFF;
      if (count == 0) return (type: 4, devices: const [], status: null, loading: loading);
      final devices = <BleHostDevice>[];
      var o = 3;
      for (var i = 0; i < count && o + 33 <= b.length; i++) {
        final rssi = b[o].toSigned(8);
        final batt = b[o + 1] & 0xFF;
        final addrType = b[o + 2] & 0xFF;
        final mac = _bytesToMac(b, o + 3);
        if (mac == '00:00:00:00:00:00') {
          o += 33;
          continue;
        }
        final name = _bytesToString(b, o + 9, 24);
        devices.add(BleHostDevice(
            mac, name.isEmpty ? '未命名蓝牙设备' : name, rssi, addrType, batt));
        o += 33;
      }
      return (type: 4, devices: devices, status: null, loading: loading);
    }
    if (type == 6) {
      final code = b[2] & 0xFF;
      final text = code < statusText.length ? statusText[code] : '未知状态';
      return (type: 6, devices: const [], status: text, loading: loading);
    }
    return null;
  }
}
