/// TSL 协议 opcode 全集。
///
/// 权威来源：官方 4.0.2 解包 `app-service.js`（`A59F3E47…js` 及其页面模块）
/// 的全量 `tx(opcode, …)` 扫描。官方 4.0.2 实际只发送下面这 16 个：
/// `A0 A3 A4 A5 A7 A8 AB AD AF B0 B9 BA BB C0 D0 F0`。
/// 1.2.7 时代的 `A1/A2/A6/A9/AE/C1` 在 4.0.2 中**一次都没有发送**，
/// 这里仅以 `legacy*` 形式保留备查，不要再用于新功能。
library;

abstract final class Op {
  /// 查询设备信息 / 参数表（0xA0，无载荷；回 76B/178B 配置帧）
  static const int queryInfo = 0xA0;

  /// 写参数表（0xA3，整帧回写：读 A0 → 改位域 → 整帧发 A3）
  static const int writeParams = 0xA3;

  /// 恢复默认参数（0xA4，**必须带 14B UID**）
  static const int restoreDefault = 0xA4;

  /// 重启模块（0xA5，14B UID）
  static const int reboot = 0xA5;

  /// 车辆控制（0xA7，单字节子命令，见 [VehicleCmd]）
  static const int vehicleCtrl = 0xA7;

  /// BLE 密码校验（0xA8，4×charCode）
  static const int bleKey = 0xA8;

  /// 快捷指令配置（0xAB）：读 `[2]` 回 256B；写 256B 整帧
  static const int shortcutCfg = 0xAB;

  /// 反激活模块并恢复出厂设置（0xAD，14B UID）
  static const int deactivate = 0xAD;

  /// 激活模块（0xAF，`[codeHi, codeLo]`；码 = CRC16(UID 前 12B)）
  static const int activate = 0xAF;

  /// 打开 UID 读取通道（0x53，payload `[0x00]`；回 `[0x00] + UID14B`）
  static const int uidChannel = 0x53;

  /// 读 UID 存储页（0x52，payload `[seqHi, seqLo] + UID14B`；回 1026B）
  /// 页基址 = 0x1000 + seq * 0x400；0x77000 → seq 472，四页 472~475
  static const int uidPage = 0x52;

  /// 车辆状态订阅（0xB0）：`[1]` 订阅、`[0]` 退订
  static const int gaugeSub = 0xB0;

  /// 兼容旧命名（= 0xB0）
  static const int gaugeOff = gaugeSub;

  /// 氛围灯（0xB9）：`[0,sel]` 读 / `[1,sel]+256B` 写 / `[2,sel,idx]` 测 / `[3,sel]` 清
  static const int rgb = 0xB9;

  /// 蓝牙按钮配置（0xBA）：读 `[2]` 回 256B；`[1]` 进入添加模式；写 256B 整帧
  static const int addBleBtn = 0xBA;

  /// 功能码执行（0xBB，单字节，见 [FunCmd]）
  static const int execFun = 0xBB;

  /// 调试通道（0xC0）：`[idHi, idLo, data…]` 发 CAN 数据；`[0]` 关闭调试通道
  static const int custom = 0xC0;

  /// 电池总览请求（0xD0）：`[1]` 起快照 / `[2]` 总览 / `[3]` 电芯 / `[4]` DC-DC / `[0]` 停。
  /// 三个页签的请求都走这条命令，只是子命令不同（官方 batteryInfo 页 `pollBatteryInfo`）。
  static const int gaugeDisp = 0xD0;

  /// 电芯电压帧（0xD1，回 3 串/帧，首字节为起始序号）
  static const int gaugeCell = 0xD1;

  /// DC-DC 帧（0xD2）
  static const int gaugeDcdc = 0xD2;

  /// BLE host 透传（0xF0）：14B UID + 子命令/数据
  static const int bleHost = 0xF0;

  /// 快捷指令执行（0xBB 同通道，保留旧名）
  static const int shortcutTest = execFun;

  // ------------------------------------------------------------ 1.2.7 遗留
  // 官方 4.0.2 从未发送，仅作历史对照保留。
  static const int legacyDnd = 0xA1; // 旧「免打扰开关」
  static const int legacyKeyEvent = 0xA2; // 旧「模拟滚轮按键」
  static const int legacyApAuto = 0xA6; // 旧「AP 自动状态」
  static const int legacyWl4 = 0xA9; // 官方 0xA9 实为「修改密码」响应
  static const int legacyUidInfo = 0xAE;
  static const int legacyVehicleType = 0xC1;
}

/// 车辆控制子命令（0xA7）。
///
/// 车门 0-3、座椅 12-15/26-29、停止 16、锁 22/23 来自 1.2.7 逆向；
/// 座椅记忆、电机、漂移、维护模式已用官方 4.0.2 源码逐条核对：
///   `pages/vehicleControl`（记忆/座椅）、`pages/advanced`（电机/漂移/重启/维护）。
abstract final class VehicleCmd {
  /// 车门（官方 vehicleControl WXML data-code 明文：
  /// 0=左前 1=右前 2=左后 3=右后；前备箱 8、后备箱 9）
  static const int doorFrontLeft = 0;
  static const int doorFrontRight = 1;
  static const int doorRearLeft = 2;
  static const int doorRearRight = 3;

  /// 副驾座椅调节（官方 vehicleControl `passengerSeatButtons` = 12/13/14/15）
  static const int seatFrontPassenger = 12;
  static const int seatRearPassenger = 13;
  static const int seatBackFrontPassenger = 14;
  static const int seatBackRearPassenger = 15;

  /// 座椅停止（松开按键时发，官方 `sendSeatStop` = 16）
  static const int seatStop = 16;

  /// 主驾座椅调节（官方 `driverSeatButtons` = 26/27/28/29）
  static const int seatFrontDriver = 26;
  static const int seatRearDriver = 27;
  static const int seatBackFrontDriver = 28;
  static const int seatBackRearDriver = 29;

  /// 座椅按摩（官方 `toggleSeatMassage`：`sendControl(code + (on?1:0))`，
  /// code 来自 vehicleControl WXML 的 data-code —— 主驾 18、副驾 20，
  /// 所以关=18/20、开=19/21。已用分包源码核实，勿再按 17/19 写。）
  static const int massageDriverOff = 18;
  static const int massageDriverOn = 19;
  static const int massagePassengerOff = 20;
  static const int massagePassengerOn = 21;

  /// 车锁（官方 `sendCarLock`：22=锁 23=解锁）
  static const int lock = 22;
  static const int unlock = 23;

  /// 关闭前电机 = 47（官方 `offMotor(47)`；开启 = 46）
  static const int offFrontMotor = 47;
  static const int onFrontMotor = 46;

  /// 关闭后电机 = 51（官方 `offMotor(51)`；开启 = 50）
  static const int offRearMotor = 51;
  static const int onRearMotor = 50;

  /// 漂移模式（官方 `advancedDrift`：48=关 49=开，需先挂 P 挡）
  static const int driftOff = 48;
  static const int driftOn = 49;

  /// 主驾座椅记忆（官方 `services/seatMemorySlots.js`：
  /// 记忆1/2/3 = 52/54/56、女王 = 58、露营 = 60）
  static const int memoryDriver1 = 52;
  static const int memoryDriver2 = 54;
  static const int memoryDriver3 = 56;
  static const int memoryDriverQueen = 58;
  static const int memoryDriverCamp = 60;

  /// 副驾座椅记忆（官方同表：记忆1/2/3 = 62/64/66、女王 = 68、露营 = 70）
  static const int memoryPassenger1 = 62;
  static const int memoryPassenger2 = 64;
  static const int memoryPassenger3 = 66;
  static const int memoryPassengerQueen = 68;
  static const int memoryPassengerCamp = 70;

  /// 旧命名（主驾露营/女王，保留兼容）
  static const int memoryCamp = memoryDriverCamp;
  static const int memoryQueen = memoryDriverQueen;

  /// 维护模式（官方 `serviceMode` = 255）
  static const int goService = 255;
}

/// 0xBB 功能码（官方「快捷功能码总表」逐条核对，`A59F…js:4793-4826`）。
///
/// 「开 / 关 / 开关(toggle)」是三套独立码值；首页快捷项用 toggle 码。
abstract final class FunCmd {
  // 电池预热
  static const int battHeatOff = 28;
  static const int battHeatOn = 29;
  static const int battHeatToggle = 30;

  // 充电盖板 / 充电枪
  static const int chargeDoorToggle = 31;
  static const int chargeGunUnlock = 32;
  static const int chargeDoorOff = 33;
  static const int chargeDoorOn = 34;

  // 脉冲喇叭
  static const int pulseHornOff = 45;
  static const int pulseHornOn = 46;
  static const int pulseHornToggle = 90;

  // 远光爆闪
  static const int highBeamStrobeOff = 47;
  static const int highBeamStrobeOn = 48;
  static const int highBeamStrobeToggle = 91;

  // 前雾灯爆闪
  static const int frontFogStrobeOff = 49;
  static const int frontFogStrobeOn = 50;
  static const int frontFogStrobeToggle = 92;

  // 前雾灯领航
  static const int frontFogLeadOff = 51;
  static const int frontFogLeadOn = 52;
  static const int frontFogLeadToggle = 93;

  // 后雾灯爆闪
  static const int rearFogStrobeOff = 53;
  static const int rearFogStrobeOn = 54;
  static const int rearFogStrobeToggle = 94;

  // 后雾灯领航
  static const int rearFogLeadOff = 55;
  static const int rearFogLeadOn = 56;
  static const int rearFogLeadToggle = 95;

  // 锁车 / 解锁
  static const int lockToggle = 60;
  static const int lockCar = 61;
  static const int unlockCar = 62;

  // 档位
  static const int gearD = 100;
  static const int gearR = 101;
  static const int gearP = 102;
  static const int gearDrToggle = 104;

  // 模块总开关（官方首页快捷第 5 项 `runModuleSwitch`：251=停用 252=启用）
  static const int moduleDisable = 251;
  static const int moduleEnable = 252;
  static const int moduleToggle = 250;

  // ---- 模拟滚轮（官方 `A1604D07.WHEEL_ACTIONS`，全部走 0xBB）----
  static const int wheelLeftUp = 141; // 音量 +1
  static const int wheelLeftDown = 142; // 音量 -1
  static const int wheelLeftLeft = 143; // 上一曲
  static const int wheelLeftRight = 144; // 下一曲
  static const int wheelLeftCenter = 140; // 播放/暂停
  static const int wheelRightUp = 146; // 车速 +1
  static const int wheelRightDown = 147; // 车速 -1
  static const int wheelRightLeft = 148; // 车距 +1
  static const int wheelRightRight = 149; // 车距 -1
  static const int wheelRightCenter = 24; // 一键最高限速

  // 前备箱 / 后备箱（官方 functionOptions「车门控制」：40/41，走 0xBB）
  static const int frunkToggle = 40; // 前备箱 开关
  static const int trunkToggle = 41; // 后备箱 开关
}

/// OTA 升级 5 段 opcode（官方 `A49AF6A6…js:2`：`[85,83,87,82,69]`）
abstract final class OpOta {
  /// 准备升级 [is_app, UID×14]
  static const int prepare = 0x55;

  /// 开始升级 [is_app, UID×14]
  static const int start = 0x53;

  /// 写数据页 [seqHi, seqLo, data...]（页大小 1024+2）
  static const int page = 0x57;

  /// 校验读取 [indexHi, indexLo, UID×14]
  static const int verify = 0x52;

  /// 升级完成 [is_app, UID×14]
  static const int done = 0x45;
}
