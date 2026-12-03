/// Tsl控制 唯一构建分支 — 无需任何 --dart-define
///
/// 身份：包名 com.tslcontrol，显示名「Tsl控制」，版本 2.0.0，20 页功能集。
/// 已删除：完整版(full flavor)、内置固件、D93x 高级功能、3 开关控制壳。
library;

const bool kLite = true;

/// 测试版跳过启动密码（仅供测试，正式包切勿开启）
const bool kNoPwd = bool.fromEnvironment('R1AL_NOPWD', defaultValue: false);

/// 品牌名
const String kAppName = 'Tsl控制';

/// 版本号（不带 v 前缀）：可用 --dart-define=APP_VER=2.0.1 覆盖
const String kAppVer = String.fromEnvironment('APP_VER', defaultValue: '2.0.0');

/// 带 v 前缀的展示用版本
const String kAppVerText = 'v$kAppVer';
