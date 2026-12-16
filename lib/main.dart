import 'package:flutter/material.dart';

import 'app.dart';
import 'core/app_theme.dart';
import 'core/diag_log.dart';
import 'core/license.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 诊断版：尽早开始落盘记录（内存 + 文件，杀进程不丢）
  await DiagLog.instance.init();
  // 先读外观设置（深色/跟随系统/自动深色/字体），避免启动闪一下浅色
  await AppTheme.load();
  // 读上次的启动验证结果（已验证过则直接进主界面）
  await License.init();
  runApp(const RealApp());
}
