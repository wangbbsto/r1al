/// 认证类弹窗（密码 / 激活）互斥闸。
///
/// 设计目的：模块 0xAF=02 与 0xA8 密码请求可能同时到达；激活弹窗优先，
/// 需要先把已打开的密码弹窗关掉，避免两层 Dialog 叠在一起。
class AuthDialogGate {
  AuthDialogGate._();

  static bool passwordOpen = false;
  static bool activationOpen = false;

  /// 谁在等 0xAF 结果：'' 无 / 'app' 全局 / 'page' 参数配置页
  static String activationOwner = '';
}
