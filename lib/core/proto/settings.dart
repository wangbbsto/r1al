/// 0xA3 高级设置字段表（对齐官方 app-service.js D58F9266 模块 + 韩文 OriginalConfig，76B）
/// 读：0xA0 [0] 回 76B 配置帧（TSL 模块；qdq 系才是 256B）
/// 写：0xA3 merge 后整帧（payload 76B，与韩文 FrameCodec.encode(0xA3, configBuffer) 一致）
library;

import 'dart:typed_data';

class SettingsField {
  final String id;
  final String name;
  final String group;
  final String section;
  final String desc;
  final bool isSwitch;
  final int swOn; // switch 开对应值
  final int swOff;
  final int offset, shift, mask;
  final int defaultValue;
  final List<(int, String)> options;
  /// 官方 labOnly：只有打开「实验室功能」后才显示
  final bool labOnly;
  /// 官方 localOnly：纯本地设置，不写进 0xA3 帧
  final bool localOnly;
  /// 官方 labToggle：这一项就是「实验室功能」总开关本身
  final bool labToggle;
  /// 官方 hideInSettings：设置页隐藏（在其它页面露出）
  final bool hideInSettings;
  /// 官方 hw_ver：仅这些硬件支持（空 = 全支持）
  final List<int> hwVer;
  const SettingsField({
    required this.id,
    required this.name,
    required this.group,
    required this.section,
    required this.desc,
    required this.isSwitch,
    required this.swOn,
    required this.swOff,
    required this.offset,
    required this.shift,
    required this.mask,
    required this.defaultValue,
    required this.options,
    this.labOnly = false,
    this.localOnly = false,
    this.labToggle = false,
    this.hideInSettings = false,
    this.hwVer = const [],
  });
}

class A3Settings {
  /// 配置帧长度（TSL9 76B）
  static const int frameLen = 76;

  static const List<SettingsField> fields = [
    SettingsField(id: "mianSwitch", name: "模块总开关", group: "快捷功能设置", section: "模块设置", desc: "启用或停用模块主功能", isSwitch: true, swOn: 0, swOff: 1, offset: 28, shift: 3, mask: 1, defaultValue: 0, options: [(0, "开启(默认)"), (1, "关闭")]),
    SettingsField(id: "apAutoOpenType", name: "AP 自动恢复", group: "AP设置", section: "AP设置", desc: "退出AP后自动恢复", isSwitch: false, swOn: 1, swOff: 0, offset: 28, shift: 1, mask: 3, defaultValue: 0, options: [(0, "关闭"), (1, "双击右滚轮"), (2, "下拉档杆"), (3, "跟随AP")]),
    SettingsField(id: "apAutoOpenTime", name: "AP 恢复延时", group: "AP设置", section: "AP设置", desc: "AP恢复触发后的等待时间", isSwitch: false, swOn: 1, swOff: 0, offset: 30, shift: 1, mask: 7, defaultValue: 0, options: [(0, "立即恢复"), (1, "延时1秒"), (2, "延时2秒"), (3, "延时3秒"), (4, "延时4秒"), (5, "延时5秒"), (6, "延时6秒"), (7, "延时7秒")]),
    SettingsField(id: "oneClickOpenAP", name: "一键AP", group: "AP设置", section: "AP设置", desc: "自动补一次下拉操作，实现变道时不降速", isSwitch: true, swOn: 1, swOff: 0, offset: 31, shift: 3, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "fsd", name: "EAP 增强", group: "AP设置", section: "EAP设置", desc: "开启自动打转向灯，打转向灯自动变道", isSwitch: true, swOn: 1, swOff: 0, offset: 28, shift: 5, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "OffAPAutoWiper", name: "关闭自动雨刮", group: "AP设置", section: "AP设置", desc: "AP模式下关闭自动雨刮", isSwitch: true, swOn: 1, swOff: 0, offset: 25, shift: 7, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "dynamicBrakeLight", name: "动态刹车灯", group: "快捷功能设置", section: "灯光提醒", desc: "按刹车力度触发动态灯效", isSwitch: false, swOn: 1, swOff: 0, offset: 33, shift: 6, mask: 3, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "轻踩刹车"), (2, "深踩刹车")]),
    SettingsField(id: "airAutoArid", name: "空调烘干", group: "快捷功能设置", section: "座舱便利", desc: "停车后自动干燥空调风道", isSwitch: false, swOn: 1, swOff: 0, offset: 33, shift: 4, mask: 3, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "烘干1分钟"), (2, "烘干5分钟"), (3, "烘干10分钟")], hideInSettings: true),
    SettingsField(id: "apHighBeam", name: "开启手动远光", group: "AP设置", section: "AP设置", desc: "AP模式下开启手动远光灯", isSwitch: false, swOn: 1, swOff: 0, offset: 31, shift: 4, mask: 3, defaultValue: 0, options: [(0, "关闭"), (1, "老款"), (2, "换新版")]),
    SettingsField(id: "blinkHighBeam", name: "远光闪3次", group: "快捷功能设置", section: "灯光提醒", desc: "触发远光闪烁 3 次", isSwitch: true, swOn: 1, swOff: 0, offset: 30, shift: 6, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "pluseHighBeam", name: "远光爆闪速度", group: "快捷功能设置", section: "灯光提醒", desc: "配置远光爆闪节奏", isSwitch: false, swOn: 1, swOff: 0, offset: 25, shift: 0, mask: 3, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "快"), (2, "中"), (3, "慢")]),
    SettingsField(id: "pluseHighBeamAndLowBeam", name: "近光跟随远光爆闪", group: "快捷功能设置", section: "灯光提醒", desc: "远光爆闪时同步闪烁近光灯", isSwitch: true, swOn: 1, swOff: 0, offset: 25, shift: 2, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "pluseFrontFogLight", name: "前雾灯爆闪", group: "快捷功能设置", section: "灯光提醒", desc: "启用前雾灯爆闪", isSwitch: true, swOn: 1, swOff: 0, offset: 30, shift: 5, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "pluseRearFogLight", name: "后雾灯爆闪", group: "快捷功能设置", section: "灯光提醒", desc: "启用后雾灯爆闪", isSwitch: true, swOn: 1, swOff: 0, offset: 31, shift: 6, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "gentryHorn", name: "低速轻鸣笛", group: "快捷功能设置", section: "鸣笛联动", desc: "低于设定车速时轻鸣笛", isSwitch: false, swOn: 1, swOff: 0, offset: 34, shift: 4, mask: 3, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "车速低于10时"), (2, "车速低于20时"), (3, "车速低于30时")]),
    SettingsField(id: "gentryHornCount", name: "轻鸣笛次数", group: "快捷功能设置", section: "鸣笛联动", desc: "设置低速轻鸣笛次数", isSwitch: false, swOn: 1, swOff: 0, offset: 34, shift: 6, mask: 3, defaultValue: 0, options: [(0, "轻鸣笛1次"), (1, "轻鸣笛2次"), (2, "轻鸣笛3次"), (3, "轻鸣笛4次")]),
    SettingsField(id: "pluseHorn", name: "脉冲喇叭速度", group: "快捷功能设置", section: "鸣笛联动", desc: "配置脉冲喇叭节奏", isSwitch: false, swOn: 1, swOff: 0, offset: 27, shift: 6, mask: 3, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "快"), (2, "中"), (3, "慢")]),
    SettingsField(id: "longPluseHorn", name: "长按喇叭开启脉冲喇叭", group: "快捷功能设置", section: "鸣笛联动", desc: "长按喇叭时切换为脉冲鸣笛", isSwitch: true, swOn: 1, swOff: 0, offset: 27, shift: 5, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "hornLinkedHighBeam", name: "喇叭联动远光", group: "快捷功能设置", section: "鸣笛联动", desc: "鸣笛时同步闪烁远光灯", isSwitch: true, swOn: 1, swOff: 0, offset: 32, shift: 5, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "highBeamLinkedHorn", name: "远光联动喇叭", group: "快捷功能设置", section: "鸣笛联动", desc: "闪烁远光灯时同步鸣笛", isSwitch: true, swOn: 1, swOff: 0, offset: 32, shift: 6, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "openDoorHazardLight", name: "开门双闪灯", group: "快捷功能设置", section: "灯光提醒", desc: "开门时联动双闪", isSwitch: true, swOn: 1, swOff: 0, offset: 30, shift: 4, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "backHazardLight", name: "倒车双闪灯", group: "快捷功能设置", section: "灯光提醒", desc: "倒车时联动双闪", isSwitch: true, swOn: 1, swOff: 0, offset: 30, shift: 7, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "KERS", name: "能量回收制动", group: "快捷功能设置", section: "驾驶偏好", desc: "调整能量回收力度", isSwitch: false, swOn: 1, swOff: 0, offset: 24, shift: 5, mask: 7, defaultValue: 0, options: [(0, "车机设置(默认)"), (1, "0%"), (2, "25%"), (3, "50%"), (4, "75%"), (5, "100%")]),
    SettingsField(id: "stoppingMode", name: "停止模式设置", group: "快捷功能设置", section: "驾驶偏好", desc: "车辆停止模式偏好", isSwitch: false, swOn: 1, swOff: 0, offset: 25, shift: 5, mask: 3, defaultValue: 0, options: [(0, "车机设置(默认)"), (1, "保持"), (2, "缓行"), (3, "转动")]),
    SettingsField(id: "autoSportMode", name: "自动运动模式", group: "快捷功能设置", section: "驾驶偏好", desc: "按电门开度自动切换运动模式", isSwitch: false, swOn: 1, swOff: 0, offset: 24, shift: 0, mask: 7, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "电门>=20%时"), (2, "电门>=30%时"), (3, "电门>=40%时"), (4, "电门>=50%时"), (5, "电门>=60%时"), (6, "电门>=70%时"), (7, "电门>=80%时")]),
    SettingsField(id: "autoParkBrake", name: "自动强驻车", group: "快捷功能设置", section: "驾驶偏好", desc: "自动触发强驻车制动", isSwitch: true, swOn: 1, swOff: 0, offset: 24, shift: 4, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")]),
    SettingsField(id: "frontRightEasyAccess", name: "副驾便利进出", group: "快捷功能设置", section: "座舱便利", desc: "副驾座椅便利进出条件", isSwitch: false, swOn: 1, swOff: 0, offset: 25, shift: 3, mask: 3, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "副驾安全带解系时"), (2, "副驾车门开关时")], hideInSettings: true),
    SettingsField(id: "TimeOpenFrontBox", name: "门把手开关前备箱", group: "快捷功能设置", section: "门盖联动", desc: "门把手长拉打开前备箱", isSwitch: false, swOn: 1, swOff: 0, offset: 29, shift: 2, mask: 7, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "长拉1秒"), (2, "长拉2秒"), (3, "长拉3秒"), (4, "长拉4秒"), (5, "长拉5秒"), (6, "长拉6秒"), (7, "长拉7秒")]),
    SettingsField(id: "TimeOpenChargeDoor", name: "门把手开关充电口", group: "快捷功能设置", section: "门盖联动", desc: "门把手长拉打开充电口", isSwitch: false, swOn: 1, swOff: 0, offset: 29, shift: 5, mask: 7, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "长拉1秒"), (2, "长拉2秒"), (3, "长拉3秒"), (4, "长拉4秒"), (5, "长拉5秒"), (6, "长拉6秒"), (7, "长拉7秒")]),
    SettingsField(id: "automdr", name: "方向盘提醒抑制", group: "AP设置", section: "免打扰设置", desc: "辅助驾驶时自动抑制向盘提醒", isSwitch: true, swOn: 1, swOff: 0, offset: 28, shift: 4, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")], hwVer: [6, 7, 8, 19]),
    SettingsField(id: "apOverspeedExit", name: "AP 超速退出", group: "AP设置", section: "AP设置", desc: "超速时退出 AP 辅助功能", isSwitch: true, swOn: 1, swOff: 0, offset: 34, shift: 0, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "ModeMDR", name: "方向盘抑制方式", group: "AP设置", section: "免打扰设置", desc: "方向盘提醒移植方式", isSwitch: false, swOn: 1, swOff: 0, offset: 29, shift: 0, mask: 3, defaultValue: 0, options: [(0, "滚轮"), (1, "无感"), (2, "滚轮+无感")], hwVer: [19]),
    SettingsField(id: "beep", name: "提示音音量", group: "快捷功能设置", section: "模块设置", desc: "模块提示音音量", isSwitch: false, swOn: 1, swOff: 0, offset: 26, shift: 0, mask: 255, defaultValue: 255, options: [(0, "0%"), (1, "5%"), (2, "10%"), (3, "15%"), (4, "20%"), (5, "25%"), (6, "30%"), (7, "35%"), (8, "40%"), (9, "45%"), (10, "50%"), (20, "55%"), (30, "60%"), (50, "65%"), (70, "70%"), (90, "75%"), (110, "80%"), (130, "85%"), (150, "90%"), (170, "95%"), (255, "100%(默认)")]),
    SettingsField(id: "led", name: "LED灯开关", group: "快捷功能设置", section: "模块设置", desc: "模块指示灯控制", isSwitch: true, swOn: 0, swOff: 1, offset: 27, shift: 4, mask: 1, defaultValue: 0, options: [(0, "开启(默认)"), (1, "关闭")]),
    SettingsField(id: "time", name: "滚轮操作时间", group: "AP设置", section: "免打扰设置", desc: "模块模拟滚轮动作间隔", isSwitch: false, swOn: 1, swOff: 0, offset: 27, shift: 0, mask: 15, defaultValue: 1, options: [(1, "2-3秒"), (2, "3-5秒"), (3, "5-10秒"), (4, "10-15秒"), (5, "15-20秒"), (6, "20-25秒"), (7, "25-30秒"), (8, "30-35秒"), (15, "定点免打扰")]),
    SettingsField(id: "rand", name: "时间随机", group: "AP设置", section: "免打扰设置", desc: "滚轮操作间隔随机化", isSwitch: true, swOn: 1, swOff: 0, offset: 28, shift: 0, mask: 1, defaultValue: 1, options: [(0, "关闭"), (1, "开启(默认)")]),
    SettingsField(id: "lr", name: "滚轮选择", group: "AP设置", section: "免打扰设置", desc: "操作滚轮选择", isSwitch: false, swOn: 1, swOff: 0, offset: 28, shift: 6, mask: 3, defaultValue: 0, options: [(0, "左滚轮"), (1, "右滚轮"), (2, "左右交替"), (3, "左右随机")], hwVer: [5, 6, 7, 8, 19]),
    SettingsField(id: "jg", name: "加减时间间隔", group: "AP设置", section: "免打扰设置", desc: "自动加减动作之间的间隔", isSwitch: false, swOn: 1, swOff: 0, offset: 32, shift: 0, mask: 15, defaultValue: 1, options: [(1, "0.1s"), (2, "0.2s"), (3, "0.3s"), (4, "0.4s"), (5, "0.5s"), (6, "0.6s"), (7, "0.7s"), (8, "0.8s"), (9, "0.9s"), (10, "1.0s")]),
    SettingsField(id: "jj", name: "加减类型", group: "AP设置", section: "免打扰设置", desc: "加减的执行顺序", isSwitch: false, swOn: 1, swOff: 0, offset: 33, shift: 0, mask: 3, defaultValue: 1, options: [(0, "先加后减"), (1, "先减后加"), (2, "加减交替"), (3, "加减随机")]),
    SettingsField(id: "labSwitch", name: "实验室功能", group: "快捷功能设置", section: "实验室功能", desc: "开启后显示测试中的受控配置", isSwitch: true, swOn: 1, swOff: 0, offset: -1, shift: 0, mask: 0, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")], localOnly: true, labToggle: true),
    SettingsField(id: "frontLeftBuckle", name: "主驾安全带提醒", group: "快捷功能设置", section: "安全带提醒", desc: "控制主驾安全带提醒", isSwitch: true, swOn: 0, swOff: 1, offset: 34, shift: 1, mask: 1, defaultValue: 0, options: [(0, "开启(默认)"), (1, "关闭提醒")], labOnly: true),
    SettingsField(id: "frontRightBuckle", name: "副驾安全带提醒", group: "快捷功能设置", section: "安全带提醒", desc: "控制副驾安全带提醒", isSwitch: true, swOn: 0, swOff: 1, offset: 34, shift: 2, mask: 1, defaultValue: 0, options: [(0, "开启(默认)"), (1, "关闭提醒")], labOnly: true),
    SettingsField(id: "rearBuckle", name: "后排安全带提醒", group: "快捷功能设置", section: "安全带提醒", desc: "控制后排安全带提醒", isSwitch: true, swOn: 0, swOff: 1, offset: 34, shift: 3, mask: 1, defaultValue: 0, options: [(0, "开启(默认)"), (1, "关闭提醒")], labOnly: true),
    SettingsField(id: "backHazardRearFogLight", name: "倒车后雾灯照明", group: "快捷功能设置", section: "灯光实验", desc: "倒车时联动后雾灯照明", isSwitch: true, swOn: 1, swOff: 0, offset: 24, shift: 3, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")], labOnly: true),
    SettingsField(id: "steerAssistanceLighting", name: "转向辅助照明", group: "快捷功能设置", section: "灯光实验", desc: "转向时联动辅助照明", isSwitch: true, swOn: 1, swOff: 0, offset: 31, shift: 7, mask: 1, defaultValue: 0, options: [(0, "关闭(默认)"), (1, "开启")], labOnly: true, hwVer: [6, 7, 8, 19]),
    SettingsField(id: "dmsCameraOff", name: "注视提醒抑制", group: "AP设置", section: "免打扰设置", desc: "辅助驾驶时自动抑制注意力提醒", isSwitch: true, swOn: 1, swOff: 0, offset: 35, shift: 1, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "isaSuppress", name: "限速提示抑制", group: "AP设置", section: "免打扰设置", desc: "抑制 ISA 限速提示音", isSwitch: true, swOn: 1, swOff: 0, offset: 35, shift: 3, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "visionSpeed", name: "禁用视觉限速", group: "AP设置", section: "免打扰设置", desc: "关闭视觉限速提醒", isSwitch: true, swOn: 1, swOff: 0, offset: 35, shift: 5, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "tlssc", name: "启用红绿灯识别", group: "AP设置", section: "AP设置", desc: "开启AP模式下红绿灯识别功能（需固件 4.3.0 以上）", isSwitch: true, swOn: 1, swOff: 0, offset: 35, shift: 0, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "hsGate", name: "高速停用", group: "AP设置", section: "AP设置", desc: "高速公路行驶时停用红绿灯识别", isSwitch: true, swOn: 1, swOff: 0, offset: 35, shift: 2, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "noaGate", name: "NOA 停用", group: "AP设置", section: "AP设置", desc: "导航辅助驾驶时停用红绿灯识别", isSwitch: true, swOn: 1, swOff: 0, offset: 35, shift: 4, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "greenLightGo", name: "绿灯自动起步", group: "AP设置", section: "AP设置", desc: "绿灯亮起时自动起步（暂不开放）", isSwitch: true, swOn: 1, swOff: 0, offset: 35, shift: 7, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "alcOffHighway", name: "开启自动变道", group: "AP设置", section: "AP设置", desc: "开启AP模式下打转向灯自动变道功能", isSwitch: true, swOn: 1, swOff: 0, offset: 35, shift: 6, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "youthEap", name: "青春版EAP", group: "AP设置", section: "AP设置", desc: "启用青春版EAP，需要车机设置下拉两次开启AP", isSwitch: true, swOn: 1, swOff: 0, offset: -1, shift: 0, mask: 0, defaultValue: 0, options: [(0, "关闭"), (1, "开启")], localOnly: true),
    SettingsField(id: "euSummon", name: "EU 召唤解锁", group: "AP设置", section: "EAP设置", desc: "关闭 / 模式二(保留bit18) / 模式一(清bit18)", isSwitch: false, swOn: 1, swOff: 0, offset: 59, shift: 2, mask: 3, defaultValue: 0, options: [(0, "关闭"), (2, "模式二"), (3, "模式一")]),
    SettingsField(id: "laneChangeAggressiveness", name: "变道激进度", group: "AP设置", section: "EAP设置", desc: "调整自动变道激进程度", isSwitch: false, swOn: 1, swOff: 0, offset: 59, shift: 0, mask: 3, defaultValue: 0, options: [(0, "温和(默认)"), (1, "适中"), (2, "激进"), (3, "保持原厂")]),
    SettingsField(id: "summonHeartbeatEnable", name: "召唤心跳(LAB)", group: "AP设置", section: "EAP设置", desc: "实验功能，手动覆盖召唤心跳值", isSwitch: true, swOn: 1, swOff: 0, offset: 60, shift: 0, mask: 1, defaultValue: 0, options: [(0, "关闭"), (1, "开启")]),
    SettingsField(id: "summonHeartbeatValue", name: "召唤心跳值(LAB)", group: "AP设置", section: "EAP设置", desc: "0/1/2/3，默认2", isSwitch: false, swOn: 1, swOff: 0, offset: 60, shift: 1, mask: 3, defaultValue: 2, options: [(0, "0"), (1, "1"), (2, "2(默认)"), (3, "3")]),
  ];

  /// 从 profile 解码字段值（位域）
  static int decodeField(Uint8List buf, SettingsField f) {
    if (f.offset < 0 || f.offset >= buf.length || f.mask == 0) return f.defaultValue;
    return (buf[f.offset] >> f.shift) & f.mask;
  }

  /// 把一组字段值合并进 profile（写 0xA3 用）
  static Uint8List merge(Uint8List base, Map<String, int> values) {
    final out = Uint8List.fromList(base);
    for (final f in fields) {
      if (f.offset < 0 || f.offset >= out.length || f.mask == 0) continue;
      final v = values[f.id] ?? ((out[f.offset] >> f.shift) & f.mask);
      final mask = f.mask << f.shift;
      out[f.offset] = ((out[f.offset] & ~mask) | ((v << f.shift) & mask)) & 0xFF;
    }
    return out;
  }

  /// 实验室功能总开关的字段 id（官方 `LAB_SWITCH_ID = "labSwitch"`）
  static const String labSwitchId = 'labSwitch';

  /// 官方 `hardwareAllows`：hwVer 为空或本机 hw_ver 未知（0）时一律支持
  static bool supportedByHardware(SettingsField f, int hwVer) {
    if (f.hwVer.isEmpty) return true;
    if (hwVer <= 0) return true; // 未识别硬件 → 官方也放行
    return f.hwVer.contains(hwVer);
  }

  /// 官方 `hidesInSettings` / `labOnly` / `hw_ver` 的综合可见性判定
  static bool visibleInSettings(
    SettingsField f, {
    required bool labOn,
    required int hwVer,
  }) {
    // 座舱便利（空调烘干/副驾便利进出）按用户要求回到参数设置页
    if (f.hideInSettings && f.section != '座舱便利') return false;
    if (f.labOnly && !labOn) return false;
    if (!supportedByHardware(f, hwVer)) return false;
    return true;
  }

  /// 模块总开关（byte28 bit3：0=启用 1=停用）
  static bool moduleEnabled(Uint8List buf) =>
      buf.length > 28 && 0 == ((buf[28] >> 3) & 1);
  static Uint8List setModuleEnabled(Uint8List base, bool enable) =>
      merge(base, {'mianSwitch': enable ? 0 : 1});
}

