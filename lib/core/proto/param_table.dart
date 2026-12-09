/// 178B 参数表：字段定义 + 读写 + 打包（来自官方小程序 qdq/fdq/tsl6 逆向）
///
/// 布局（qdq 系）：
///   蓝牙密码 i[18:22]  锁屏密码 i[22:28]  蓝牙名称 i[28:46]  VIN i[46:63]
///   SOC i[63]  亮度 i[64]  锁屏亮度 i[65]  自动锁屏 i[66]
///   方向 i[67]>>3&3  充电模式 i[67]>>5&1  继电器 i[67]>>6&1
///   超温保护 i[68]  温度显示 i[69]>>2&3  电量显示 i[69]>>4&3  启动页 i[70]>>2&7
///   最高电压 i[135]<<8|i[134] ÷10 ... 最小电流 i[141]<<8|i[140] ÷10
/// TSL6 扩展区：i[24..34]（autoSportMode/KERS/lr/time/rand/ModeMDR/apAutoOpenType...）
library;

import 'dart:typed_data';

/// 参数表字段描述（用于 UI 生成设置项）
class ParamField {
  final String id;
  final String name;
  final int offset;
  final int bitShift;
  final int bitMask;
  final int length; // 字节长度（>1 表示多字节 LE ÷10）
  final bool signed;
  final int defaultValue;

  const ParamField(this.id, this.name, this.offset,
      {this.bitShift = 0,
      this.bitMask = 0xFF,
      this.length = 1,
      this.signed = false,
      this.defaultValue = 0});

  int read(List<int> i) {
    if (length == 2) {
      final v = (i[offset + 1] << 8) | i[offset];
      return v; // 原始值（÷10 由调用方处理）
    }
    final v = i[offset];
    if (bitMask == 0xFF) return v;
    return (v >> bitShift) & bitMask;
  }

  void write(List<int> i, int value) {
    if (length == 2) {
      final v = value & 0xFFFF;
      i[offset] = v & 0xFF;
      i[offset + 1] = (v >> 8) & 0xFF;
      return;
    }
    if (bitMask == 0xFF) {
      i[offset] = value & 0xFF;
    } else {
      i[offset] = (i[offset] & ~(bitMask << bitShift)) |
          ((value & bitMask) << bitShift);
    }
  }
}

class ParamTable {
  static const int size = 178;
  static const int tsl6Base = 24;

  static final List<ParamField> qdqFields = [
    // id, 名称, 偏移, 位, 掩码
    const ParamField('bleKey', '蓝牙密码', 18, length: 4),
    const ParamField('lcdKey', '锁屏密码', 22, length: 6),
    const ParamField('bleName', '蓝牙名称', 28, length: 18),
    const ParamField('vin', 'VIN', 46, length: 17),
    const ParamField('stopSoc', '停止SOC', 63),
    const ParamField('lcdBrightness', '屏幕亮度', 64),
    const ParamField('lockBrightness', '锁屏亮度', 65),
    const ParamField('autoLock', '自动锁屏(秒)', 66),
    const ParamField('lcdDir', '屏幕方向', 67, bitShift: 3, bitMask: 0x03),
    const ParamField('chargingMode', '充电模式', 67, bitShift: 5, bitMask: 0x01),
    const ParamField('relayEnable', '自动继电器', 67, bitShift: 6, bitMask: 0x01),
    const ParamField('tempProtection', '超温保护(°C)', 68),
    const ParamField('disTempIndex', '温度显示项', 69, bitShift: 2, bitMask: 0x03),
    const ParamField('disWhIndex', '电量显示项', 69, bitShift: 4, bitMask: 0x03),
    const ParamField('startPageTime', '启动页时长', 70, bitShift: 2, bitMask: 0x07),
    const ParamField('maxVol', '最高电压(V)', 134, length: 2),
    const ParamField('maxCur', '最大电流(A)', 136, length: 2),
    const ParamField('minVol', '最低电压(V)', 138, length: 2),
    const ParamField('minCur', '最小电流(A)', 140, length: 2),
  ];

  /// TSL6 滚轮/自动操作相关字段
  static final List<ParamField> tsl6WheelFields = [
    const ParamField('lr', '模块自动操作(滚轮)', 28, bitShift: 6, bitMask: 0x03),
    const ParamField('time', '滚轮操作时间', 27, bitShift: 0, bitMask: 0x0F),
    const ParamField('rand', '滚轮随机时间', 28, bitShift: 0, bitMask: 0x01),
    const ParamField('ModeMDR', 'AP辅助方式', 29, bitShift: 0, bitMask: 0x03),
    const ParamField('enableSave', '保存状态', 30, bitShift: 0, bitMask: 0x01),
    const ParamField('apAutoOpenType', 'AP恢复', 28, bitShift: 1, bitMask: 0x03),
    const ParamField('mianSwitch', '模块总开关', 28, bitShift: 3, bitMask: 0x01),
    const ParamField('oneClickOpenAP', '一键AP', 31, bitShift: 3, bitMask: 0x01),
  ];

  /// 全新参数表（默认值填充）
  static List<int> fresh() => List<int>.filled(size, 0);

  /// 从固件响应解析 178B 表
  static List<int> parse(Uint8List data) {
    final i = List<int>.filled(size, 0);
    for (var n = 0; n < size && n < data.length; n++) {
      i[n] = data[n];
    }
    return i;
  }

  /// 字符串读写（蓝牙密码/名称/VIN 等 ASCII 段）
  static String readString(List<int> i, int offset, int len) {
    final buf = StringBuffer();
    for (var n = 0; n < len; n++) {
      final c = i[offset + n];
      if (c == 0 || c == 0xFF) break;
      buf.writeCharCode(c);
    }
    return buf.toString();
  }

  static void writeString(List<int> i, int offset, int len, String value) {
    for (var n = 0; n < len; n++) {
      i[offset + n] = n < value.length ? value.codeUnitAt(n) : 0;
    }
  }
}
