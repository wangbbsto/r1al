/// 精简定制版开关（编译期常量，lite 分支会被 tree-shake）
///
/// 构建精简版：
/// `flutter build apk --release --target-platform android-arm64 --dart-define=R1AL_LITE=true`
///
/// 精简版差异：不提供「高级功能」入口/页面，首页快捷功能不含 Tlssc 开关。
const bool kLite = bool.fromEnvironment('R1AL_LITE', defaultValue: false);

/// Tsl控制（独立 App）：只有连接 + 3 个 D9x 开关 + 双重密码，无其他入口
/// `--dart-define=R1AL_CONTROL=true`
const bool kControl = bool.fromEnvironment('R1AL_CONTROL', defaultValue: false);

/// 测试版：跳过启动密码（仅测试用，正式包切勿开启）
/// `--dart-define=R1AL_NOPWD=true`
const bool kNoPwd = bool.fromEnvironment('R1AL_NOPWD', defaultValue: false);

/// 品牌名：完整版 R1al / 精简版 Tsl模块 / 控制版 Tsl控制
const String kAppName =
    kControl ? 'Tsl控制' : (kLite ? 'Tsl模块' : 'R1al');

/// 版本号（不带 v 前缀）：可用 `--dart-define=APP_VER=2.0.0` 覆盖
const String kAppVer = String.fromEnvironment('APP_VER',
    defaultValue: kControl
        ? '2.2.10'
        : (kLite ? '2.2.10' : '2.2.10'));

/// 带 v 前缀的展示用版本
const String kAppVerText = 'v$kAppVer';
