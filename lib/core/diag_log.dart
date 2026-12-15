import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

/// 全局诊断时间线（3.0.2）。
///
/// 与 BleService 里 16 条原始 hex 的小日志不同，这里：
/// - 内存保留最近 [maxMemory] 行，诊断页实时看；
/// - 同步追加写入应用文档目录 `diag_logs/s_*.log`，**杀进程/崩溃后**
///   下次进诊断页仍可复制「上次启动」的日志；
/// - 同时记录 App 前后台生命周期。
///
/// 只记录协议类型、计数、关键状态与用户操作轨迹，不写密码/密钥。
class DiagLog with WidgetsBindingObserver {
  DiagLog._();

  static final DiagLog instance = DiagLog._();

  static const int maxMemory = 2000;
  static const int keepFiles = 5;

  final List<String> lines = <String>[];
  final StringBuffer _buffer = StringBuffer();

  Timer? _flushTimer;
  bool _flushing = false;

  String? sessionFile;
  String? previousFile;

  /// 进程启动时调用一次（main 中，ensureInitialized 之后）。
  Future<void> init() async {
    WidgetsBinding.instance.addObserver(this);
    try {
      final base = await getApplicationDocumentsDirectory();
      final dir = Directory('${base.path}/diag_logs');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.log'))
          .toList()
        ..sort((a, b) => b.path.compareTo(a.path));
      if (files.isNotEmpty) previousFile = files.first.path;
      // 仅保留最近 keepFiles 个会话文件
      if (files.length > keepFiles) {
        for (final f in files.sublist(keepFiles)) {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
      final now = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final name =
          's_${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}.log';
      sessionFile = '${dir.path}/$name';
      log('APP_START', 'pid=$pid');
    } catch (e) {
      // 文件不可用不影响内存日志
      sessionFile = null;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    log('LIFECYCLE', state.name);
    // 进后台/失活时尽快落盘，避免被系统杀掉丢日志
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(flush());
    }
  }

  /// 记一条事件。[event] 为大写下划线类型，[detail] 为键值明细。
  void log(String event, [String? detail]) {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final ts =
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}.${now.millisecond.toString().padLeft(3, '0')}';
    final line = '$ts $event${detail == null || detail.isEmpty ? '' : ' $detail'}';
    lines.add(line);
    if (lines.length > maxMemory) {
      lines.removeRange(0, lines.length - maxMemory);
    }
    _buffer.writeln(line);
    _scheduleFlush();
  }

  void _scheduleFlush() {
    _flushTimer ??= Timer(const Duration(seconds: 2), () => unawaited(flush()));
  }

  /// 立即把缓冲写入当前会话文件。
  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    final path = sessionFile;
    if (path == null || _buffer.isEmpty || _flushing) return;
    final content = _buffer.toString();
    _buffer.clear();
    _flushing = true;
    try {
      await File(path).writeAsString(content,
          mode: FileMode.append, flush: false);
    } catch (_) {
      // 落盘失败不影响内存诊断；不把内容塞回以免无限膨胀
    } finally {
      _flushing = false;
    }
  }

  /// 当前内存中的本次会话文本。
  String get text => lines.join('\n');

  /// 读取上一次进程的日志文件（没有则空串）。
  Future<String> readPrevious() async {
    final p = previousFile;
    if (p == null) return '';
    try {
      return await File(p).readAsString();
    } catch (_) {
      return '';
    }
  }
}

/// 便于不关心实例的调用点：`Diag.log('X')`。
// ignore: non_constant_identifier_names
DiagLog get Diag => DiagLog.instance;
