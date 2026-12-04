import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/ota.dart';
import '../core/proto/ota_server.dart';
import '../core/theme.dart';
import '../core/flavor.dart';
import 'debug_page.dart';
import 'battery_page.dart';
import 'rgb_page.dart';
import 'backup_page.dart';
import 'scene_page.dart';

/// 更多页（参考官方小程序「我的」页）：设备信息 + 维护操作 + 固件刷写/帮助/关于
class MorePage extends StatefulWidget {
  const MorePage({super.key});

  @override
  State<MorePage> createState() => _MorePageState();
}

class _MorePageState extends State<MorePage> {
  String _uidHex = '--';
  String _mac = '--';
  String _name = '--';
  String _fwVer = '--';
  String _btVer = '--';
  String _vin = '--';
  StreamSubscription? _rxSub;

  @override
  void initState() {
    super.initState();
    // 订阅 0xA0 配置帧：页面打开时若 configBytes 尚未就绪（连接竞态），
    // 帧到达后立即刷新，避免"我的页 VIN/固件/MAC 全 --"（v1.44 修复）
    _rxSub = ble.ble.rxFrames.listen((f) {
      if (f.type == Op.queryInfo && f.data.length >= 18) _refresh();
    });
    _refresh();
    ble.ble.connected.addListener(_refresh);
  }

  @override
  void dispose() {
    _rxSub?.cancel();
    ble.ble.connected.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (!mounted) return;
    final cfg = ble.ble.configBytes;
    String uid = '--';
    setState(() {
      if (ble.ble.isConnected && cfg != null && cfg.length >= 18) {
        // 官方 0xA0 解析：id=byte4..15(12B→24hex)，mac=byte12..17 反序冒号，
        // 版本：帧 byte1/2 是 BCD 高字节；**0x10=官方特殊值(未知)**
        // （官方 A 函数 y=4096 分支 → 走 tsl_fwvers 缓存/服务器，离线无服务器）
        _uidHex = _fmtUid(cfg.sublist(4, 16));
        _mac = [for (var i = 17; i >= 12; i--) cfg[i]]
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(':');
        // 先占位：帧报 0x10 时等 tsl_fwvers 缓存读完再定值
        _fwVer = '--';
        _btVer = '--';
        // 官方 dispatchPacket 的 VIN 解析（app.js 实证）：
        //   len>=58：178B 帧 → byte46..62（byte46==255 视为空）；
        //            其他帧（含 TSL9 76B）→ byte40==1 时 byte41..57
        _vin = _parseVin(cfg);
        // 车型识别：VIN 第 4 位优先（韩文复刻 VehicleIdentity 同款，LRWY→Model Y 等）；
        // VIN 不可用时回退官方 getVehicleType(dat0) 表（模块 dat0=0 时官方同样未识别）
        _name = _vinModel(_vin) ??
            _vehicleType(cfg[0], cfg.length > 22 ? cfg[22] : 0,
                cfg.length > 3 ? cfg[3] : 0);
      }
      if (!ble.ble.isConnected || cfg == null || cfg.length < 18) {
        // 未连接/配置缺失：不显示设备信息（用户定制：未连接不显示）
        _vin = '--';
        _uidHex = '--';
        _mac = '';
        _fwVer = '--';
        _btVer = '--';
      }
      _mac = _mac.isEmpty ? '--' : _mac;
    });
    if (ble.ble.isConnected && cfg != null && cfg.length >= 18) {
      uid = _fmtUid(cfg.sublist(4, 16));
      _loadVersionCached(cfg[2], uid, true).then((v) {
        if (mounted) setState(() => _fwVer = v);
      });
      _loadVersionCached(cfg[1], uid, false).then((v) {
        if (mounted) setState(() => _btVer = v);
      });
    }
    // 未连接时不显示设备信息（保持 --）；已连接但配置帧缺失（竞态/未收到）时主动拉一次，
    // 帧到达后 _onFrame 再刷新
    if (cfg == null && ble.ble.isConnected) {
      unawaited(ble.ble.queryInfo());
    }
  }

  /// 官方 versionText：V{(n>>8)>>4}.{(n>>8)&15}.{10*((n&255)>>4)+(n&255)&15}
  static String _versionText(int n) {
    if (n <= 0) return '--';
    final e = (n >> 8) & 0xFF;
    final t = n & 0xFF;
    return 'V${e >> 4 & 15}.${e & 15}.${10 * ((t >> 4) & 15) + (t & 15)}';
  }

  /// 版本读取（对齐官方 A 函数）：
  ///   帧字节 != 0x10 → 直接 versionText(byte<<8)（官方 i!==4096 分支）
  ///   帧字节 == 0x10 → 官方 y=4096 特殊值（版本未知）→ 查 tsl_fwvers
  ///   （OTA 刷机时按文件名记录）→ 无记录 → 内置已知版本兜底
  ///   （用户模块实测：主控 4.1.6 / BOOT 1.0.0；注意 BOOT 1.0.0 的编码
  ///    0x1000 与官方"未知标志"同值，官方同样无法区分）
  static Future<String> _loadVersionCached(
      int frameByte, String uid, bool isFw) async {
    if (frameByte != 0x10) {
      return _versionText((frameByte << 8) & 0xFFFF);
    }
    if (uid.isEmpty || uid == '--') return '--';
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('tsl_fwvers');
      if (raw != null && raw.isNotEmpty) {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        final e = map[uid];
        if (e is Map<String, dynamic>) {
          final v = e['fw'];
          if (v is num && v > 0) return _versionText(v.toInt());
        }
      }
    } catch (_) {}
    // 内置已知版本兜底（该模块实测，个人离线工具场景）
    return _versionText(0x4106); // 主控 V4.1.6
  }

  /// 官方 0xA0 配置帧 VIN 解析（对齐 app.js dispatchPacket）：
  /// len>=58 才有 VIN；178B 帧取 byte46..62（byte46==255 空）；
  /// 其余帧 byte40==1 时取 byte41..57（17B，ASCII，0/255 截断）。
  static String _parseVin(Uint8List cfg) {
    final len = cfg.length;
    if (len < 58) return '';
    List<int> slice;
    if (len == 178) {
      if (cfg[46] == 255) return '';
      slice = cfg.sublist(46, 63);
    } else {
      if (len <= 40 || cfg[40] != 1) return '';
      slice = cfg.sublist(41, 58);
    }
    final sb = StringBuffer();
    for (final b in slice) {
      if (b == 0 || b == 255) break;
      if (b < 32 || b > 126) return ''; // 非可打印字符视为无 VIN
      sb.writeCharCode(b);
    }
    return sb.toString();
  }

  /// 官方 getVehicleType 逐字还原（app.js E 函数）：
  ///   hw==5 → 特斯拉型号表S；否则默认表Y（均按 dat0 低5位取）
  ///   hw∈{6,8,19} 且低5位==1 → 追加子型号表 e[esp>>4&15]；dat0>>7&1 → 'P' 后缀
  /// VIN 第 4 位识别车型（韩文复刻 VehicleIdentity.fromVin 同款）：
  /// 3/Y/S/X → Model 3/Y/S/X；无匹配返回 null（调用方回退官方 dat0 表）
  static String? _vinModel(String vin) {
    if (vin.isEmpty || vin.length < 4) return null;
    switch (vin[3].toUpperCase()) {
      case '3':
        return '特斯拉 Model 3';
      case 'Y':
        return '特斯拉 Model Y';
      case 'S':
        return '特斯拉 Model S';
      case 'X':
        return '特斯拉 Model X';
    }
    return null;
  }

  static String _vehicleType(int hw, int dat0, int esp) {
    const subtypes = ['', '老款3', '老款Y', '普通3', '普通Y', '焕新3', '焕新Y',
      '新S', '新X', '焕新YL', '其它'];
    const hw5Table = ['未识别', '特斯拉普通3Y', '特斯拉焕新3Y', '特斯拉老SX',
      '特斯拉新SX', '小鹏P7', '小鹏', '理想', '阿维塔', '奔驰', '小米SU7',
      '小米YU7', '智界R7/S7', '小鹏M03老款', '岚图-梦想家', '岚图-知音/FREE', '其它'];
    const defTable = ['未识别', '特斯拉', '问界M5新款', '问界M7老款', '问界M7新款',
      '问界/享界/尊界/尚界', '问界M5-ADS4.0+', '其它'];
    final i = dat0 & 31;
    final table = hw == 5 ? hw5Table : defTable;
    var l = i < table.length ? table[i] : '其它';
    if ((hw == 6 || hw == 8 || hw == 19) && i == 1) {
      final a = (esp >> 4) & 15;
      l += a < subtypes.length ? subtypes[a] : '其它';
      if (((dat0 >> 7) & 1) == 1) l += 'P';
    }
    return l;
  }
  static String _fmtUid(Uint8List u) {
    final hex = u.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return hex.isEmpty ? '--' : hex;
  }

  Future<void> _reboot() async {
    if (!ble.ble.isConnected) {
      _toast('未连接');
      return;
    }
    final uid = ble.uid;
    if (uid == null) {
      _toast('未取得 UID，先连接查询');
      return;
    }
    try {
      await ble.ble.reboot(uid);
      _toast('重启指令已发送');
    } catch (e) {
      _toast('发送失败: $e');
    }
  }

  void _toast(String msg) {    if (!mounted) return;
    R1Toast.show(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // ===== 设备信息面板（官方 pages/my）=====
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFFEAF2FE), Color(0xFFF0F9F6)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: R1Theme.line2),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(_name,
                          style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w800,
                              color: R1Theme.main)),
                    ),
                    _badge(
                        ble.ble.isConnected ? '已连接' : '未连接',
                        ble.ble.isConnected ? R1Theme.green : R1Theme.sub),
                  ],
                ),
                const SizedBox(height: 6),
                Text('车辆VIN:${_vin.isEmpty ? '--' : _vin}',
                    style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                const SizedBox(height: 3),
                Text('设备ID:$_uidHex',
                    style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                const SizedBox(height: 14),
                Row(
                  children: [
                    _infoCell('主控固件', _fwVer),
                    _infoCell('BOOT固件', _btVer),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('设备MAC',
                              style: TextStyle(
                                  fontSize: 11, color: R1Theme.sub)),
                          const SizedBox(height: 2),
                          Text(_mac,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: R1Theme.main)),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                  decoration: BoxDecoration(
                    color: ble.ble.isConnected
                        ? const Color(0xFFE8F8EF)
                        : const Color(0xFFF3F4F6),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: ble.ble.isConnected
                              ? R1Theme.green
                              : R1Theme.sub,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        ble.ble.isConnected ? '已连接·固件$_fwVer' : '未连接',
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: ble.ble.isConnected
                                ? R1Theme.green
                                : R1Theme.sub),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          // ===== 功能入口 6 宫格（官方 pages/my entries）=====
          const Text('功能入口',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
          const SizedBox(height: 10),
          GridView.count(
            crossAxisCount: 3,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 10,
            crossAxisSpacing: 10,
            childAspectRatio: 1.0,
            children: [
              _entry('固件刷写', '官方 OTA / 本地升级', Icons.system_update_alt,
                  [const Color(0xFFA855F7), const Color(0xFF6366F1)], () {
                Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const OtaPage()));
              }),
              _entry('备份恢复', '数据备份与恢复', Icons.backup_outlined,
                  [const Color(0xFFF59E0B), const Color(0xFFF43F5E)], () {
                Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const BackupPage()));
              }),
              _entry('清理缓存', '清理缓存并重启', Icons.cleaning_services_outlined,
                  [const Color(0xFF0EA5E9), const Color(0xFF22C55E)], _clearCache),
              _entry('调试模式', '模块与车辆的诊断', Icons.bug_report_outlined,
                  [const Color(0xFF8B5CF6), const Color(0xFFD946EF)], () {
                Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const DebugPage()));
              }),
              _entry('重启模块', '发送 0xA5 重启', Icons.power_settings_new,
                  [const Color(0xFF22D3EE), const Color(0xFF0EA5E9)],
                  _reboot),
              _entry('氛围灯', 'RGB 指令配置（0xB9）',
                  Icons.lightbulb_outline,
                  [const Color(0xFFA855F7), const Color(0xFF6366F1)],
                  () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const RgbPage()))),
              _entry('电池状态', 'BMS 总览（0xD0）',
                  Icons.battery_charging_full,
                  [const Color(0xFF0EA5E9), const Color(0xFF22C55E)],
                  () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const BatteryPage()))),
              _entry('场景开关', '一键启停快捷指令组', Icons.toggle_on_outlined,
                  [const Color(0xFF22D3EE), const Color(0xFFA855F7)], () {
                Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const ScenePage()));
              }),
              _entry('关于', 'APP信息', Icons.info_outline,
                  [const Color(0xFFD946EF), const Color(0xFFF59E0B)], _aboutTap),
            ],
          ),
        ],
      ),
    );
  }

  Widget _badge(String text, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(text,
            style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: color)),
      );

  Widget _infoCell(String label, String value) => Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label,
                style: TextStyle(fontSize: 11, color: R1Theme.sub)),
            const SizedBox(height: 2),
            Text(value,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
          ],
        ),
      );

  Widget _entry(String title, String desc, IconData icon,
      List<Color> colors, VoidCallback onTap) {
    return R1Pressable(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: R1Theme.card,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: R1Theme.line2),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: colors,
                ),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(icon, size: 20, color: Colors.white),
            ),
            const Spacer(),
            Text(title,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
            const SizedBox(height: 2),
            Text(desc,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: R1Theme.sub)),
          ],
        ),
      ),
    );
  }

  /// 清理缓存：清空本机偏好缓存
  Future<void> _clearCache() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清理缓存'),
        content: const Text('确定清除本机保存的缓存数据吗？\n'
            '（含设备信息、主题设置等本地偏好）'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('清理')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final p = await SharedPreferences.getInstance();
    await p.clear();
    if (!mounted) return;
    _toast('缓存已清除');
  }

  /// 关于：版本信息
  void _aboutTap() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('关于 $kAppName'),
        content: Text('$kAppName $kAppVerText'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('知道了')),
        ],
      ),
    );
  }
}

/// 本地 OTA 刷写页（对齐官方 packageFirmware/pages/firmware/firmware.js）
///
/// - 双板块：运行固件（MAIN）+ BOOT 升级（慎重），内置官方固件清单
///   （assets/firmware/ 原样内置分包 Bin 目录）。
/// - 刷前守卫（官方 guardUpgrade + checkUpgradePreconditions）：
///   升级中/未连接/设备ID缺失拦截；hw∈[3,5,6,7,8,19] 且免打扰开 →
///   0xA1[0] 关免打扰；hw∈[4,10] 且 SIM 关 → 0xA1[1] 开 SIM。
/// - BOOT 刷写需长按卡片 5 秒解锁（官方 btLocked/btHoldLeft）。
/// - 官方 OTA 走 www.iffrc.com 服务器，离线版无网络权限 → 入口保留仅提示。

/// 固件刷写页（对齐官方最新固件分包 + forceBoot/官方OTA 模块）
class OtaPage extends StatefulWidget {
  const OtaPage({super.key});

  @override
  State<OtaPage> createState() => _OtaPageState();
}


class _OtaPageState extends State<OtaPage> {
  static const int _kPageSize = OtaBuilder.fixedPageSize; // 1026（官方固定）
  static const String _kSessionKey = 'tsl_ota_session'; // 官方断点续传 key
  static const int _kSessionTtlMs = 86400000; // 官方 F=864e5：24h
  static const int _kA1Preflight = 0xA1; // 免打扰/SIM 前置（官方 tx(161,…)）
  static const List<int> _dndHw = [3, 5, 6, 7, 8, 19]; // 免打扰硬件组
  static const List<int> _simHw = [4, 10]; // SIM 硬件组

  // 刷写源（本地升级选的文件名，用于版本记录）
  String _fileName = '';
  bool _running = false;
  bool _downloading = false; // 官方 downloading：服务器下载中
  double _progress = 0;
  String _status = '';
  StreamSubscription? _otaSub;
  OtaController? _ctrl;

  // 当前版本（官方 fwVer）与新版本提示（官方 fwVerNew）
  String _fwVer = '--';
  String _fwVerNew = '';

  @override
  void initState() {
    super.initState();
    // 官方 le()：订阅 [85,83,87,82,69] + 160(0xA0)。把 BLE 帧全部转发给状态机，
    // 0xA0 由 OtaController.onRx 处理（等待重连时触发 0x53）。
    _otaSub = ble.ble.rxFrames.listen((f) {
      _ctrl?.onRx(f.type, f.data);
    });
    ble.ble.connected.addListener(_onConn);
    _loadVersions();
    _promptResumeIfAny();
    _refreshServerInfo();
  }

  @override
  void dispose() {
    _otaSub?.cancel();
    ble.ble.connected.removeListener(_onConn);
    // 兜底：若页面被非 PopScope 路径销毁（如系统根导航），中止状态机并恢复 gauge，
    // 避免重试定时器孤儿化持续发帧、gauge 一直暂停。
    if (_running) _ctrl?.abort();
    ble.ble.resumeGauge();
    super.dispose();
  }

  void _onConn() {
    if (!mounted) return;
    _loadVersions();
  }

  /// 当前版本：帧 byte2=主控（BCD；0x10=官方未知值 → 查 tsl_fwvers）
  void _loadVersions() {
    final cfg = ble.ble.configBytes;
    if (cfg == null || cfg.length < 3) {
      setState(() {
        _fwVer = '--';
      });
      return;
    }
    final uid = ble.uid;
    _loadVersionCached(cfg[2], uid).then((v) {
      if (mounted) setState(() => _fwVer = v);
    });
  }

  /// 官方 versionText：V{(n>>8)>>4}.{(n>>8)&15}.{10*((n&255)>>4)+(n&255)&15}
  static String _versionText(int n) {
    if (n <= 0) return '--';
    final e = (n >> 8) & 0xFF;
    final t = n & 0xFF;
    return 'V${e >> 4 & 15}.${e & 15}.${10 * ((t >> 4) & 15) + (t & 15)}';
  }

  /// 版本读取（对齐官方 A 函数）：帧字节 !=0x10 → 直接 versionText；
  /// ==0x10（版本未知）→ tsl_fwvers 缓存（OTA 刷写时按文件名记录）→ 内置已知版本
  /// 兜底（该模块实测：主控 4.1.6 / BOOT 1.0.0；BOOT 1.0.0 编码 0x1000 与官方
  /// “未知标志”同值，官方同样无法区分）。
  static Future<String> _loadVersionCached(
      int frameByte, Uint8List? uid) async {
    if (frameByte != 0x10) {
      return _versionText((frameByte << 8) & 0xFFFF);
    }
    if (uid == null || uid.length < 12) return '--';
    final uidHex = uid
        .sublist(0, 12)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('tsl_fwvers');
      if (raw != null && raw.isNotEmpty) {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        final e = map[uidHex];
        if (e is Map<String, dynamic>) {
          final v = e['fw'];
          if (v is num && v > 0) return _versionText(v.toInt());
        }
      }
    } catch (_) {}
    return _versionText(0x4106); // 主控 V4.1.6
  }

  /// 官方 getinfo 新版本提示（fw_ver_new / bt_ver_new）。离线失败静默。
  Future<void> _refreshServerInfo() async {
    final uid = ble.uid;
    if (uid == null || uid.length < 12) return;
    final id24 = uid
        .sublist(0, 12)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    try {
      final info = await OtaServer.fetchDeviceInfo(id: id24);
      if (!mounted) return;
      String ver(num? v) {
        final n = v?.toInt() ?? 0;
        if (n <= 0) return '';
        final e = (n >> 8) & 0xFF;
        final t = n & 0xFF;
        return 'V${e >> 4 & 15}.${e & 15}.${10 * ((t >> 4) & 15) + (t & 15)}';
      }

      final fwNew = ver((info['fw_ver_new'] as num?) ?? (info['fwVerNew'] as num?));
      setState(() => _fwVerNew = fwNew);
    } catch (_) {
      // 离线/服务器不可达：静默，保持"暂无更新"
    }
  }

  /// 官方 V()：检测上次升级中断（24h 内）弹窗“是否继续升级”
  Future<void> _promptResumeIfAny() async {
    final prefs = await SharedPreferences.getInstance();
    final isApp = prefs.getInt('$_kSessionKey.isApp');
    final total = prefs.getInt('$_kSessionKey.totalPages');
    final done = prefs.getInt('$_kSessionKey.donePages');
    final ts = prefs.getInt('$_kSessionKey.ts');
    if (isApp == null || total == null || done == null || ts == null) return;
    if (DateTime.now().millisecondsSinceEpoch - ts > _kSessionTtlMs) {
      await _clearSession(prefs);
      return;
    }
    if (!mounted) return;
    final kind = isApp == 0 ? 'BOOT 引导固件' : '运行固件';
    final percent = done >= total ? 100 : (done / total * 100).floor();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('检测到上次升级中断'),
        content: Text('上次升级「$kind」已完成 $done/$total 页（$percent%）\r\n'
            '是否继续升级？\r\n（继续将重新开始刷写，请再次选择同一固件）'),
        actions: [
          TextButton(
              onPressed: () async {
                await _clearSession(prefs);
                if (ctx.mounted) Navigator.pop(ctx);
              },
              child: const Text('放弃')),
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('继续升级')),
        ],
      ),
    );
  }

  static Future<void> _clearSession(SharedPreferences prefs) async {
    await prefs.remove('$_kSessionKey.isApp');
    await prefs.remove('$_kSessionKey.totalPages');
    await prefs.remove('$_kSessionKey.donePages');
    await prefs.remove('$_kSessionKey.ts');
  }

  /// 官方 guardUpgrade：升级中/未连接/设备ID缺失（官方 24hex）拦截 → 前置检查
  Future<bool> _guardUpgrade() async {
    if (_running) {
      _toast('固件升级中，请勿操作');
      return false;
    }
    if (_downloading) {
      _toast('固件下载中，请稍候');
      return false;
    }
    if (!ble.ble.isConnected) {
      _toast('设备未连接，请先连接设备');
      return false;
    }
    final uid = ble.uid;
    if (uid == null || uid.length < 12) {
      _toast('未获取到设备ID，请重新连接设备');
      return false;
    }
    final id24 = uid
        .sublist(0, 12)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    if (id24.length != 24) {
      _toast('未获取到设备ID，请重新连接设备');
      return false;
    }
    return _checkUpgradePreconditions();
  }

  /// 官方 checkUpgradePreconditions：
  ///   hw∈[3,5,6,7,8,19] 且 on 位 bit0=1（免打扰开）→ 弹窗确认后 0xA1[0]；
  ///   hw∈[4,10] 且 on 位 bit0=0（SIM 关）→ 弹窗确认后 0xA1[1]；
  ///   均返回 false（用户需重新点击升级）。on=帧 byte19（hw∈[4,10] 时 byte18）。
  Future<bool> _checkUpgradePreconditions() async {
    final cfg = ble.ble.configBytes;
    if (cfg == null || cfg.length < 20) return true; // 无配置帧不拦截
    final hw = cfg[0];
    final on = (hw == 4 || hw == 10) ? cfg[18] : cfg[19];
    if (_dndHw.contains(hw) && (on & 1) == 1) {
      final ok = await _preflightDialog('升级前必须先关闭免打扰', '关闭');
      if (ok == true) {
        unawaited(ble.ble.send(_kA1Preflight, [0]).catchError((_) {}));
        _toast('已发送，请稍后重新点击升级');
      }
      return false;
    }
    if (_simHw.contains(hw) && (on & 1) == 0) {
      final ok = await _preflightDialog('升级前必须先打开SIM卡', '打开');
      if (ok == true) {
        unawaited(ble.ble.send(_kA1Preflight, [1]).catchError((_) {}));
        _toast('已发送，请稍后重新点击升级');
      }
      return false;
    }
    return true;
  }

  Future<bool?> _preflightDialog(String msg, String confirm) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('提示'),
        content: Text('$msg\r\n\r\n确定现在执行吗?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(confirm)),
        ],
      ),
    );
  }

  /// 本地升级：选择 .bin/.br/.zip（.br/.zip 自动解压取 .bin），按固件标识自动分板块
  Future<void> _localUpgrade() async {
    if (!await _guardUpgrade()) return;
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('本地升级'),
        content: const Text('请选择本地固件文件\r\n\r\n'
            '支持 BIN（固件镜像）/ ZIP（压缩包内为 BIN）\r\n\r\n'
            '运行固件要求：≥ 20KB\r\nBOOT 引导固件要求：≤ 15KB\r\n'
            '选择后将自动验证并升级'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('选择文件')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final res = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['bin', 'br', 'zip'], // 官方支持 .bin/.br/.zip
    );
    if (res == null || res.files.isEmpty || !mounted) return;
    final f = res.files.first;
    Uint8List bin;
    try {
      bin = await _readFirmware(f.path!);
    } catch (e) {
      _toast('文件验证失败：$e');
      return;
    }
    final tag = _detectTag(bin);
    if (tag == null) {
      _toast('未识别为 TSL 固件镜像（缺少 TSL 标识）');
      return;
    }
    setState(() {
      _fileName = f.name;
      _status = '';
      _progress = 0;
    });
    await _otaWith(bin, isBoot: tag.endsWith('-BOOT'));
  }

  /// 官方 OTA 服务器下载 + 升级（对齐 E65E1B95 + ready()）。
  /// 流程：getinfo（新版本提示）→ 分页下载 → ee() 校验 → 硬件匹配确认 → 刷写。
  Future<void> _otaServerUpgrade() async {
    if (!await _guardUpgrade()) return;
    if (!mounted) return;
    final uid = ble.uid;
    if (uid == null || uid.length < 12) return;
    final id24 = uid
        .sublist(0, 12)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    const isApp = 1; // 1=运行固件（BOOT 升级入口已移除）
    const kind = '运行固件';
    // 官方 downloadAll 确认弹窗
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('官方 OTA 下载'),
        content: Text('将从官方服务器（www.iffrc.com）\r\n下载并升级模块的\r\n<$kind>\r\n\r\n'
            '需要网络连接，请保持 App 在前台运行'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('下载并升级')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _downloading = true;
      _status = '正在查询服务器信息…';
    });
    try {
      // getinfo：设备信息 + 新版本（官方 refresh 同步 fwVerNew/btVerNew）
      final info = await OtaServer.fetchDeviceInfo(id: id24);
      if (mounted && info.isNotEmpty) {
        String ver(Object? v) {
          final n = (v is num) ? v.toInt() : 0;
          if (n <= 0) return '';
          final e = (n >> 8) & 0xFF;
          final t = n & 0xFF;
          return 'V${e >> 4 & 15}.${e & 15}.${10 * ((t >> 4) & 15) + (t & 15)}';
        }

        final fwNew = ver(info['fw_ver_new'] ?? info['fwVerNew']);
        if (mounted) setState(() => _fwVerNew = fwNew);
      }
      // 分页下载 + ee() 校验（OtaServer.fetchFirmware 内完成）
      if (!mounted) return;
      setState(() => _status = '正在从官方服务器下载固件…');
      final bin = await OtaServer.fetchFirmware(
        id: id24,
        isapp: isApp,
        onProgress: (got, total) {
          if (mounted) {
            setState(() =>
                _status = '官方服务器下载 $got/$total 页…');
          }
        },
      );
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _fileName = '官方OTA-MAIN';
      });
      await _otaWith(bin, isBoot: false);
    } on OtaServerException catch (e) {
      if (mounted) {
        setState(() => _downloading = false);
        _toast('官方 OTA 失败：${e.message}');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _downloading = false);
        _toast('官方 OTA 失败：$e');
      }
    }
  }


  /// 官方 confirmFirmware(ne)：固件 TSL\d vs 硬件 hw_ver。
  /// 允许 r===i 或（TSL6 固件 + TSL7 硬件）视为匹配；其余不匹配给警告弹窗。
  ({bool match, int r, int i})? _hardwareMatch(String tag) {
    final cfg = ble.ble.configBytes;
    if (cfg == null || cfg.isEmpty) return null;
    final hw = cfg[0];
    final m = RegExp(r'TSL(\d)').firstMatch(tag);
    if (m == null) return null;
    final r = int.parse(m.group(1)!);
    return (match: r == hw || (r == 6 && hw == 7), r: r, i: hw);
  }

  /// 官方 update()/flashBuiltin() 确认弹窗文案 + ne() 硬件匹配
  Future<bool?> _confirmFlash(String tag, bool isBoot) {
    final kind = isBoot ? 'BOOT引导' : '运行';
    final hw = _hardwareMatch(tag);
    if (hw != null && !hw.match) {
      // 官方：识别到固件与硬件不匹配 → 警告弹窗（仍允许确认）
      return showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('升级确认'),
          content: Text('识别到您的固件（TSL_${hw.r}）\r\n'
              '和您的硬件（TSL_${hw.i}）\r\n'
              '不匹配\r\n\r\n'
              '确定要执行刷机吗?\r\n\r\n'
              '升级过程中\r\n请保持 App 在前台运行'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确认升级')),
          ],
        ),
      );
    }
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('升级确认'),
        content: Text('确定要升级模块的\r\n<$kind固件>吗?\r\n\r\n'
            '升级过程中\r\n请保持 App 在前台运行\r\n耐心等待升级完成'
            '\r\n\r\n识别到固件：$tag'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('升级')),
        ],
      ),
    );
  }

  /// 核心刷写：tag/大小校验 → 确认弹窗 → OTA 状态机
  Future<void> _otaWith(Uint8List bin, {required bool isBoot}) async {
    final tag = _detectTag(bin);
    if (tag == null) {
      _toast('未识别为 TSL 固件镜像（缺少 TSL 标识）');
      return;
    }
    final tagBoot = tag.endsWith('-BOOT');
    if (isBoot != tagBoot) {
      _toast(tagBoot ? '这是 BOOT 引导固件，请用「BOOT升级」板块刷入'
          : '这是主程序固件，请用「运行固件」板块刷入');
      return;
    }
    // 官方 te() 大小限制：A=4096, S=15360（BOOT 4-15KB）；y=20480, T=262144（运行 20-256KB）
    if (isBoot && (bin.length < 4096 || bin.length > 15360)) {
      _toast('BOOT 固件大小应为 4KB~15KB（当前 ${(bin.length / 1024).toStringAsFixed(1)}KB）');
      return;
    }
    if (!isBoot && (bin.length < 20480 || bin.length > 262144)) {
      _toast('运行固件大小应为 20KB~256KB（当前 ${(bin.length / 1024).toStringAsFixed(1)}KB）');
      return;
    }
    // 官方 update()/flashBuiltin()：升级前确认（含 ne() 硬件匹配）
    final confirmed = await _confirmFlash(tag, isBoot);
    if (confirmed != true || !mounted) return;

    // 暂停 gauge 保活，避免 0xB0 帧在写页期间插入（尤其刷 BOOT 时 BLE 不断）
    ble.ble.suspendGauge();

    final uid = ble.uid;
    if (uid == null || uid.length < 12) {
      _toast('未获取到设备ID，请重新连接设备');
      ble.ble.resumeGauge();
      return;
    }
    final isApp = isBoot ? 0 : 1;
    final builder = OtaBuilder(pageSize: _kPageSize, uid: uid, isApp: isApp);
    setState(() {
      _running = true;
      _progress = 0;
      _status = '开始刷写…';
    });
    _ctrl = OtaController(
      builder: builder,
      onSend: (type, data) {
        ble.ble.send(type, data);
      },
      onLog: (m) => _log(m),
      onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      },
      onAwaitReconnect: _waitReconnect,
      // 官方 K()：刷 BOOT 同样先发 0x55(isApp=0) 探测——响应 [1] 直接写页；
      // 响应 [0] → 状态机报"模块处于升级模式，只能升级运行固件"。不跳过 prepare。
      // 官方 z()：每 5 页存断点进度（tsl_ota_session）
      onCheckpoint: (cp) => _saveCheckpoint(cp),
      onFinished: (ok, msg) async {
        if (ok) {
          await _clearSession(await SharedPreferences.getInstance());
          // 官方 saveModuleVer：刷写成功后按固件文件名记录真实版本
          await _recordFlashVersion();
          // 官方 updateok：升级完成上报服务器（尽力而为）
          if (!_fileName.startsWith('官方OTA')) {
            unawaited(_notifyUpdateOk(isApp));
          }
        }
        // 恢复 gauge 保活（刷运行固件时已断开→refs 清零，恢复为空操作）
        ble.ble.resumeGauge();
        if (!mounted) return;
        setState(() {
          _running = false;
          _status = ok ? '刷写成功' : '刷写失败';
        });
        showDialog(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(ok ? '成功' : '失败'),
            content: Text(msg),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('好')),
            ],
          ),
        );
      },
    );
    _ctrl!.start(bin);
  }

  /// 官方 notifyUpdateOk：升级完成上报服务器（fun=updateok）
  Future<void> _notifyUpdateOk(int isApp) async {
    final uid = ble.uid;
    if (uid == null || uid.length < 12) return;
    final id24 = uid
        .sublist(0, 12)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    try {
      await OtaServer.notifyUpdateOk(id: id24, isapp: isApp);
    } catch (_) {
      // 上报失败不影响本地结果
    }
  }

  /// 读取固件：.bin 直接读；.br/.zip 解压取 .bin（官方 unpackZipToCache + oe 选 .bin）
  Future<Uint8List> _readFirmware(String path) async {
    final lower = path.toLowerCase();
    if (lower.endsWith('.bin')) {
      final f = await File(path).readAsBytes();
      return f;
    }
    if (lower.endsWith('.br') || lower.endsWith('.zip')) {
      final raw = await File(path).readAsBytes();
      return _unpackBin(raw, path.split('/').last);
    }
    throw Exception('不支持的文件类型');
  }

  static Uint8List _unpackBin(List<int> raw, String name) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(raw);
    } catch (e) {
      throw Exception('不是有效的压缩包（$name）：$e');
    }
    final bins = archive.files
        .where((f) => f.isFile && f.name.toLowerCase().endsWith('.bin'))
        .toList()
      ..sort((a, b) => a.name.compareTo(b.name)); // 官方 oe()：排序取第一个
    if (bins.isEmpty) {
      throw Exception('压缩包内未找到固件镜像（.bin 文件）');
    }
    return Uint8List.fromList(bins.first.content as List<int>);
  }

  /// 官方 te()：扫描 TSL 标识（P=[2,1,6,3,2,240,255]）+ TSL\d(-BOOT) 标签
  String? _detectTag(Uint8List bin) {
    const marker = [2, 1, 6, 3, 2, 240, 255];
    for (var i = 0; i + marker.length + 2 <= bin.length; i++) {
      var hit = true;
      for (var j = 0; j < marker.length; j++) {
        if (bin[i + j] != marker[j]) {
          hit = false;
          break;
        }
      }
      if (!hit) continue;
      final len = bin[i + marker.length + 1];
      if (len < 4 || len > 12) continue;
      final start = i + marker.length + 2;
      if (start + len > bin.length) continue;
      if (bin[start] != 0x54 || bin[start + 1] != 0x53 || bin[start + 2] != 0x4C) {
        continue; // 'TSL'
      }
      final sb = StringBuffer();
      var ok = true;
      for (var k = 0; k < len; k++) {
        final c = bin[start + k];
        if (c == 0) break;
        if (c < 32 || c > 126) {
          ok = false;
          break;
        }
        sb.writeCharCode(c);
      }
      final tag = sb.toString();
      if (ok && RegExp(r'^TSL\d(-BOOT)?$').hasMatch(tag)) return tag;
    }
    return null;
  }

  /// 0x55 后固件自行复位进 Boot：等待同设备（同 MAC）重连后继续 0x53；
  /// 期间若收到 0xA0（模块已进 Boot）会由 OtaController.onRx 直接触发 0x53。
  Future<void> _waitReconnect() async {
    final target = ble.ble.deviceAddress.value;
    if (target.isEmpty) {
      _log('等待重连失败：无目标设备地址');
      _ctrl?.abort();
      return;
    }
    _log('模块重启中…正在等待同设备重新出现并重连（90s，官方等 0xA0）');
    try {
      final ok = await ble.ble.autoReconnect(
        target,
        timeout: const Duration(milliseconds: kOtaAwaitA0TimeoutMs),
      );
      if (!mounted) return;
      if (ok) {
        _log('已重连模块，继续升级…');
        _ctrl?.resumeAfterReconnect();
      } else {
        _log('${kOtaAwaitA0TimeoutMs ~/ 1000}s 内未发现模块重新广播，升级中止。\n'
            '若模块已停在 Boot，可长按解锁后从「BOOT升级」用 1.2.bin 恢复');
        _ctrl?.abort();
      }
    } catch (e) {
      if (!mounted) return;
      _log('自动重连失败：$e');
      _ctrl?.abort();
    }
  }

  /// 官方 saveModuleVer 对齐：刷写成功后按固件文件名记录真实版本
  ///   存 SharedPreferences 'tsl_fwvers' = {uid: {fw: ver, bt: ver}}
  ///   （key 与官方 w='tsl_fwvers' 一致；主程序→fw、BOOT→bt）
  Future<void> _recordFlashVersion() async {
    final uid = ble.uid;
    if (uid == null || uid.length < 12) return;
    final name = _fileName;
    final m =
        RegExp(r'(\d{1,2})\.(\d{1,2})(?:\.(\d{1,2}))?').firstMatch(name);
    if (m == null) return;
    int n(String g) {
      final v = int.tryParse(g) ?? 0;
      return ((v ~/ 10) << 4) | (v % 10);
    }

    final a = n(m.group(1)!);
    final b = n(m.group(2)!);
    final c = m.group(3) == null ? 0 : n(m.group(3)!);
    final ver = (((a << 4) | (b & 15)) << 8) | (c & 255);
    if (ver <= 0) return;
    // 官方 deviceInfo.id = byte4..15（12B → 24hex）。ble.uid 是帧 byte4..17（14B），
    // 取前 12B，与 _loadVersionCached 里生成的 key 一致，
    // 保证刷写后版本记录能命中。
    final uidHex = uid
        .sublist(0, 12)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('tsl_fwvers');
      Map<String, dynamic> map;
      try {
        map = jsonDecode(raw ?? '{}') as Map<String, dynamic>;
      } catch (_) {
        map = <String, dynamic>{};
      }
      final e = (map[uidHex] as Map<String, dynamic>?) ?? <String, dynamic>{
        'fw': 0,
        'bt': 0,
      };
      if (_status.contains('BOOT') || _fileName.endsWith('-BOOT')) {
        e['bt'] = ver; // BOOT 引导固件
      } else {
        e['fw'] = ver; // 主程序固件
      }
      map[uidHex] = e;
      await prefs.setString('tsl_fwvers', jsonEncode(map));
    } catch (_) {}
  }

  Future<void> _saveCheckpoint(OtaCheckpoint cp) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('$_kSessionKey.isApp', cp.isApp);
    await prefs.setInt('$_kSessionKey.totalPages', cp.totalPages);
    await prefs.setInt('$_kSessionKey.donePages', cp.donePages);
    await prefs.setInt('$_kSessionKey.ts', cp.ts);
  }

  void _log(String m) {
    if (!mounted) return;
    setState(() => _status = m);
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(msg, style: const TextStyle(fontSize: 13)),
        duration: const Duration(milliseconds: 2600),
      ));
  }


  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 刷写进行中禁止返回（防误退导致定时器孤儿、模块写一半中断变砖）
      canPop: !_running && !_downloading,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && (_running || _downloading)) {
          _toast('升级进行中，请勿离开本页；如需中止请等待失败/超时');
        }
      },
      child: Scaffold(
        backgroundColor: R1Theme.bg,
        appBar: AppBar(title: const Text('固件刷写')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _buildStatusBar(),
            const SizedBox(height: 12),
            _buildMainCard(),
            if (_running || _downloading || _status.isNotEmpty) ...[
              const SizedBox(height: 20),
              LinearProgressIndicator(
                  value: _downloading ? null : _progress),
              const SizedBox(height: 8),
              Text(
                _downloading
                    ? _status
                    : '进度 ${(_progress * 100).toStringAsFixed(0)}%\n$_status',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.grey, fontSize: 12),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 官方固件页 TOP 状态条：已连接 / 未连接 + ID
  Widget _buildStatusBar() {
    final connected = ble.ble.isConnected;
    final uid = ble.uid;
    final id = (uid == null || uid.length < 12)
        ? '--'
        : uid.sublist(0, 12).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    final (String label, Color color) =
        connected ? ('已连接', Colors.green) : ('未连接', Colors.grey);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: .5)),
      ),
      child: Row(
        children: [
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 8),
          Text(label,
              style: TextStyle(
                  color: color, fontWeight: FontWeight.w700, fontSize: 13)),
          const Spacer(),
          Text('ID $id',
              style: const TextStyle(color: Colors.grey, fontSize: 12)),
        ],
      ),
    );
  }

  Widget _buildMainCard() {
    final verNew = _fwVerNew.isNotEmpty ? ' · 新版本 $_fwVerNew' : '';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.system_update_alt, color: Colors.cyan),
                const SizedBox(width: 8),
                const Text('运行固件',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                const Spacer(),
                Text('当前 $_fwVer$verNew',
                    style: const TextStyle(color: Colors.grey, fontSize: 12)),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: _ghostBtn('官方OTA', Icons.cloud_download,
                      () => _otaServerUpgrade()),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child:
                      _ghostBtn('本地升级', Icons.folder_open, _localUpgrade),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }


  Widget _ghostBtn(String label, IconData icon, VoidCallback onTap) {
    return OutlinedButton.icon(
      onPressed: (_running || _downloading) ? null : onTap,
      icon: Icon(icon, size: 18),
      label: Text(label, style: const TextStyle(fontSize: 13)),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(vertical: 10),
      ),
    );
  }

}
