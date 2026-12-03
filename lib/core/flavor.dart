/// Tsl控制（Lite 功能集）专用分支 — flavor 已固定，无需任何 --dart-define
///
/// 本工程只编译 Tsl控制：包名 com.tslmodule，显示名「Tsl控制」，版本 2.0.0。
/// 差异：不提供「高级功能」入口/页面，首页快捷功能不含 Tlssc 开关。
library;

const bool kLite = true;
const bool kControl = false;

/// 测试版跳过启动密码（仅供测试，正式包切勿开启）
const bool kNoPwd = bool.fromEnvironment('R1AL_NOPWD', defaultValue: false);

/// 品牌名
const String kAppName = 'Tsl控制';

/// 版本号（不带 v 前缀）：可用 --dart-define=APP_VER=2.0.1 覆盖
const String kAppVer = String.fromEnvironment('APP_VER', defaultValue: '2.0.0');

/// 带 v 前缀的展示用版本
const String kAppVerText = 'v$kAppVer';
