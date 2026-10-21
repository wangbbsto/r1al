/// TSL 协议 opcode 全集（来自官方小程序 1.2.7 逆向）
library;

abstract final class Op {
  /// 查询设备信息 / 参数表（0xA0，无数据）
  static const int queryInfo = 0xA0;
  /// 免打扰开关 [1/0]
  static const int dnd = 0xA1;
  /// 按键事件（模拟滚轮等）[btn]；touchstart 发 1-5，touchend 发 6
  static const int keyEvent = 0xA2;
  /// 写 178B 参数表
  static const int writeParams = 0xA3;
  /// 恢复默认参数 [UID×14]
  static const int restoreDefault = 0xA4;
  /// 重启模块 [UID×14]
  static const int reboot = 0xA5;
  /// AP 自动状态 [1/0]
  static const int apAuto = 0xA6;
  /// 车辆控制 [cmd]：0-3 车门 / 4-5 电池加热 / 49/51 电机 / 255 服务模式 / 座椅记忆
  static const int vehicleCtrl = 0xA7;
  /// BLE 密码校验 [4×charCode]
  static const int bleKey = 0xA8;
  /// 白名单写入 [18B+2B]
  static const int wl4 = 0xA9;
  /// 快捷指令配置 [n×2B btn/fun]
  static const int shortcutCfg = 0xAB;
  /// 云端 reset（离线版不使用）[UID×14]
  static const int cloudReset = 0xAD;
  /// 设备信息确认 [UID×14]
  static const int uidInfo = 0xAE;
  /// 管理员 auth [authHi, authLo]（离线版本地化）
  static const int auth = 0xAF;
  /// 关闭仪表显示 [0]
  static const int gaugeOff = 0xB0;
  /// 氛围灯 [子命令,...]：0=查询 1=写入 2=测试 3=清空
  static const int rgb = 0xB9;
  /// 添加蓝牙按钮 [1]
  static const int addBleBtn = 0xBA;
  /// 快捷指令测试 [id]
  static const int shortcutTest = 0xBB;
  /// 自定义数据直发（调试页）
  static const int custom = 0xC0;
  /// 获取车辆类型（无数据）
  static const int vehicleType = 0xC1;
  /// 仪表显示 [sel+2] / [0]
  static const int gaugeDisp = 0xD0;
  /// BLE host 透传 [UID×14 + payload]
  static const int bleHost = 0xF0;
}

/// 车辆控制子命令（0xA7）
abstract final class VehicleCmd {
  static const int doorFrontLeft = 0;
  static const int doorFrontRight = 1;
  static const int doorRearLeft = 2;
  static const int doorRearRight = 3;
  static const int battHeatOff = 4;
  static const int battHeatOn = 5;
  static const int offFrontMotor = 49;
  static const int offRearMotor = 51;
  static const int goService = 255;
}

/// 模拟滚轮按键值（0xA2）
abstract final class WheelKey {
  /// 四向 + OK（按下时发送）
  static const int up = 1;
  static const int down = 2;
  static const int left = 3;
  static const int right = 4;
  static const int ok = 5;
  /// 释放（touchend 时发送）
  static const int release = 6;
}

/// OTA 升级 5 type
abstract final class OpOta {
  /// 准备升级 [is_app, UID×14]
  static const int prepare = 0x55;
  /// 开始升级 [is_app, UID×14]
  static const int start = 0x53;
  /// 写数据页 [seqHi, seqLo, data...]
  static const int page = 0x57;
  /// 校验读取 [indexHi, indexLo, UID×14]
  static const int verify = 0x52;
  /// 升级完成 [is_app, UID×14]
  static const int done = 0x45;
}
