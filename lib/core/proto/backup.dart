/// 备份/恢复（对齐官方 pages/backup）
/// 三块：设置参数 0xA0[0]读/0xA3写；快捷指令 0xAB[2]读/0xAB写；蓝牙按钮 0xBA[2]读/0xBA写
/// 本地存储为 hex 字符串（SharedPreferences）
library;

import 'dart:convert';
import 'dart:typed_data';

class BackupType {
  final int dataId;
  final String key;
  final String name;
  final int readType;
  final List<int> readPayload;
  final int writeType;
  const BackupType(this.dataId, this.key, this.name, this.readType,
      this.readPayload, this.writeType);
}

class BackupModel {
  static const types = [
    BackupType(0, 'set', '设置参数', 0xA0, [0], 0xA3),
    BackupType(1, 'btn', '快捷指令', 0xAB, [2], 0xAB),
    BackupType(2, 'ble', '蓝牙按钮', 0xBA, [2], 0xBA),
  ];

  static String hex(Uint8List b) =>
      b.map((v) => v.toRadixString(16).padLeft(2, '0').toUpperCase()).join();

  static Uint8List? unhex(String? s) {
    if (s == null || s.isEmpty) return null;
    final clean = s.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    if (clean.isEmpty || clean.length.isOdd) return null;
    final out = Uint8List(clean.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(clean.substring(2 * i, 2 * i + 2), radix: 16);
    }
    return out;
  }

  /// 生成官方 v3 兼容 JSON（可导出/导入）
  static String toJson(String deviceId,
      List<({int id, String key, String name, String data})> items) {
    final payload = jsonEncode({
      'app': 'TSL',
      'type': 'backup',
      'version': 3,
      'deviceId': deviceId,
      'create_time': DateTime.now()
          .toIso8601String()
          .replaceFirst('T', ' ')
          .substring(0, 19),
      'items': [
        for (final it in items)
          {
            'id': it.id,
            'key': it.key,
            'name': it.name,
            'backupData': it.data,
          }
      ],
    });
    return payload;
  }
}
