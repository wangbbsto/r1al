/// 0xF0 bleHost：模块作为 BLE 主机管理外部蓝牙按钮
/// 帧 = [UID 14B][命令字节]；UID 来自 0xA0 回包 [4..18)
/// ACTION: 1=搜索 2=停止 4=查询已配对 5=连接 7=删除
/// 回包（对齐小程序 9C22CD44 解析器）：
///  type3 search: [3][loading][rssi i8][addrType][mac6][name 24B percent]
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

  /// 搜索回包里的 24B 原始名称（模块按原字节回写，连接时优先使用）
  final Uint8List? nameBytes;

  BleHostDevice(this.mac, this.name, this.rssi, this.addrType, this.battery,
      {this.nameBytes});

  String get addrTypeText => addrType == 1 ? '随机地址' : '公共地址';
  String get rssiText => '$rssi dBm';
  String get signalLevel => rssi >= -55 ? '强' : (rssi >= -75 ? '中' : '弱');
  String get battText => battery > 0 ? '${battery.clamp(0, 99)}%' : '未知';
}

class BleHostCodec {
  static const int uidLen = 14;
  static const actions = {
    'find': 1,
    'stop': 2,
    'query': 4,
    'connect': 5,
    'delete': 7
  };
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

  /// 小程序 stringToBytes：encodeURIComponent 后再按 %XX 拆成字节
  static Uint8List encodeName(String name) {
    final enc = Uri.encodeComponent(name);
    final out = <int>[];
    for (var i = 0; i < enc.length; i++) {
      if (enc[i] == '%' && i + 2 < enc.length) {
        out.add(int.parse(enc.substring(i + 1, i + 3), radix: 16));
        i += 2;
      } else {
        out.add(enc.codeUnitAt(i));
      }
    }
    return Uint8List.fromList(out);
  }

  static String _bytesToMac(Uint8List b, int o) => [
        for (var i = 0; i < 6; i++)
          b[o + i].toRadixString(16).padLeft(2, '0').toUpperCase()
      ].join(':');

  /// 小程序 bytesToString：逐字节拼 %XX，再 decodeURIComponent。
  /// 模块存的是 percent 编码字节，不能直接 utf8.decode。
  static String _bytesToString(Uint8List b, int o, int len) {
    var end = o + len;
    if (end > b.length) end = b.length;
    var n = b.sublist(o, end);
    var l = n.length;
    while (l > 0 && n[l - 1] == 0) {
      l--;
    }
    if (l == 0) return '';
    final buf = StringBuffer();
    for (var i = 0; i < l; i++) {
      buf.write('%');
      buf.write(n[i].toRadixString(16).padLeft(2, '0'));
    }
    try {
      return Uri.decodeComponent(buf.toString());
    } catch (_) {
      try {
        return utf8.decode(Uint8List.sublistView(n, 0, l));
      } catch (_) {
        return '';
      }
    }
  }

  /// 连接：UID + [5][addrType][mac6][name24]
  static Uint8List buildConnectCommand(
    Uint8List uid,
    BleHostDevice d, {
    Uint8List? nameBytes,
  }) {
    final name = Uint8List(24);
    final src = (nameBytes != null && nameBytes.isNotEmpty)
        ? nameBytes
        : encodeName(d.name);
    final n = src.length > 24 ? 24 : src.length;
    name.setRange(0, n, src);
    final payload = Uint8List(8 + 24);
    payload[0] = actions['connect']!;
    payload[1] = d.addrType & 0xFF;
    final mac = _macBytes(d.mac);
    payload.setRange(2, 8, mac);
    payload.setRange(8, 32, name);
    final out = Uint8List(uid.length + payload.length);
    out.setRange(0, uid.length, uid);
    out.setRange(uid.length, out.length, payload);
    return out;
  }

  /// 删除：UID + [7][addrType][mac6]
  static Uint8List buildDeleteCommand(Uint8List uid, BleHostDevice d) {
    final payload = Uint8List(8);
    payload[0] = actions['delete']!;
    payload[1] = d.addrType & 0xFF;
    payload.setRange(2, 8, _macBytes(d.mac));
    final out = Uint8List(uid.length + payload.length);
    out.setRange(0, uid.length, uid);
    out.setRange(uid.length, out.length, payload);
    return out;
  }

  static Uint8List _macBytes(String mac) {
    final parts = mac.split(':');
    final out = Uint8List(6);
    for (var i = 0; i < 6 && i < parts.length; i++) {
      out[i] = int.tryParse(parts[i], radix: 16) ?? 0;
    }
    return out;
  }

  /// 解析 0xF0 回包；返回 (type, devices/status/code)
  static ({
    int type,
    List<BleHostDevice> devices,
    String? status,
    int? code,
    bool loading
  })? parse(Uint8List b) {
    if (b.length < 3) return null;
    final type = b[0] & 0xFF;
    final loading = b[1] != 0;
    if (type == 3) {
      if (b.length < 10) return null;
      final rssi = b[2].toSigned(8);
      final addrType = b[3] & 0xFF;
      final mac = _bytesToMac(b, 4);
      if (mac == '00:00:00:00:00:00') {
        return (
          type: 3,
          devices: const [],
          status: null,
          code: null,
          loading: loading
        );
      }
      final raw =
          Uint8List.fromList(b.sublist(8, b.length < 32 ? b.length : 32));
      final name = _bytesToString(b, 8, 24);
      return (
        type: 3,
        devices: [
          BleHostDevice(mac, name.isEmpty ? '未命名蓝牙设备' : name, rssi, addrType, 0,
              nameBytes: raw)
        ],
        status: null,
        code: null,
        loading: loading
      );
    }
    if (type == 4) {
      if (b.length < 4) return null;
      // 小程序要求尾部 0x5A；没有尾字节的包视为半包/脏包
      if (b[b.length - 1] != 0x5A) return null;
      final count = b[2] & 0xFF;
      if (count == 0) {
        return (
          type: 4,
          devices: const [],
          status: null,
          code: null,
          loading: loading
        );
      }
      final devices = <BleHostDevice>[];
      var o = 3;
      for (var i = 0; i < count && o + 33 <= b.length - 1; i++) {
        final rssi = b[o].toSigned(8);
        final batt = b[o + 1] & 0xFF;
        final addrType = b[o + 2] & 0xFF;
        final mac = _bytesToMac(b, o + 3);
        if (mac != '00:00:00:00:00:00') {
          final raw = Uint8List.fromList(b.sublist(o + 9, o + 33));
          final name = _bytesToString(b, o + 9, 24);
          devices.add(BleHostDevice(
              mac, name.isEmpty ? '未命名蓝牙设备' : name, rssi, addrType, batt,
              nameBytes: raw));
        }
        o += 33;
      }
      return (
        type: 4,
        devices: devices,
        status: null,
        code: null,
        loading: loading
      );
    }
    if (type == 6) {
      final code = b[2] & 0xFF;
      final text = code < statusText.length ? statusText[code] : '未知状态';
      return (
        type: 6,
        devices: const [],
        status: text,
        code: code,
        loading: loading
      );
    }
    return null;
  }
}
