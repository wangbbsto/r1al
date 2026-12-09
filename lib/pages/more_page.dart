import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import '../core/ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app.dart';
import '../core/ble/ble_service.dart';
import '../core/proto/opcodes.dart';
import '../core/proto/ota.dart';
import '../core/proto/forceboot.dart';
import '../core/proto/ota_server.dart';
import '../core/theme.dart';
import '../core/flavor.dart';
import 'debug_page.dart';
import 'battery_page.dart';
import 'module_switch_page.dart';
import 'rgb_page.dart';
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

  /// 当前版本号归属的 UID；同一设备刷新不把版本清成 --
  String _verUid = '';

  /// 版本异步读取序号：旧请求晚到不能覆盖新值
  int _verSeq = 0;

  bool get _inBootMode =>
      ble.ble.deviceName.value.toUpperCase().endsWith('-BOOT');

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
        final nextUid = _fmtUid(cfg.sublist(4, 16));
        _uidHex = nextUid;
        if (_verUid != nextUid) {
          // 换设备才清一次；同一设备后续 0xA0 不再闪 --
          _verUid = nextUid;
          _fwVer = '--';
          _btVer = '--';
        }
        _mac = [for (var i = 17; i >= 12; i--) cfg[i]]
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(':');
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
        _verUid = '';
        _verSeq++;
      }
      _mac = _mac.isEmpty ? '--' : _mac;
    });
    if (ble.ble.isConnected && cfg != null && cfg.length >= 18) {
      uid = _fmtUid(cfg.sublist(4, 16));
      final seq = ++_verSeq;
      final verUid = uid;
      // 设备停在 -BOOT 时，0xA0 的主控字段会被 Boot 占用：
      // 主控只读缓存/云端，Boot 用当前帧的主控字（或 boot 字）显示。
      final inBoot = _inBootMode;
      _loadVersionCached(inBoot ? 0x1000 : _fwWord(cfg), uid, true).then((v) {
        if (mounted &&
            seq == _verSeq &&
            verUid == _verUid &&
            ble.ble.isConnected &&
            _fwVer != v) {
          setState(() => _fwVer = v);
        }
      });
      _loadVersionCached(
              inBoot ? _bootWordForFrame(cfg) : _btWord(cfg), uid, false)
          .then((v) {
        if (mounted &&
            seq == _verSeq &&
            verUid == _verUid &&
            ble.ble.isConnected &&
            _btVer != v) {
          setState(() => _btVer = v);
        }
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
    // 官方 i!==4096 分支：原始值 != 0x10xx 的未知标志就直接显示
    // 官方「4096 = 版本未知」判定；其余一律按模块上报值显示
    if (frameByte != 0x1000) {
      return _versionText(frameByte);
    }
    if (uid.isEmpty || uid == '--') return '--';
    final cached = await _readCachedVer(uid, isFw);
    if (cached > 0) return _versionText(cached);
    // 官方 fetchDeviceInfo 兜底：云端 getinfo 的 fw_ver / bt_ver（离线静默）
    final cloud = await _cloudVer(uid, isFw);
    if (cloud > 0) {
      await _writeCachedVer(uid, isFw, cloud);
      return _versionText(cloud);
    }
    // BOOT 1.0.0 的编码 0x1000 与官方“未知”标志同值，只能固定显示 V1.0.0；
    // 主控未知不编造，保持「未上报」。
    if (!isFw) return 'V1.0.0';
    return '未上报';
  }

  /// 读本地刷写版本缓存（tsl_fwvers）
  static Future<int> _readCachedVer(String uid, bool isFw) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('tsl_fwvers');
      if (raw == null || raw.isEmpty) return 0;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final e = map[uid];
      if (e is Map<String, dynamic>) {
        final v = e[isFw ? 'fw' : 'bt'];
        if (v is num && v > 0) return v.toInt();
      }
    } catch (_) {}
    return 0;
  }

  static Future<void> _writeCachedVer(String uid, bool isFw, int ver) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      Map<String, dynamic> map;
      try {
        map = jsonDecode(prefs.getString('tsl_fwvers') ?? '{}')
            as Map<String, dynamic>;
      } catch (_) {
        map = <String, dynamic>{};
      }
      final e = (map[uid] as Map<String, dynamic>?) ?? <String, dynamic>{};
      e[isFw ? 'fw' : 'bt'] = ver;
      map[uid] = e;
      await prefs.setString('tsl_fwvers', jsonEncode(map));
    } catch (_) {}
  }

  /// 云端版本（官方 getinfo：fw_ver / bt_ver，兼容 *_new）
  static Future<int> _cloudVer(String uid, bool isFw) async {
    try {
      final info = await OtaServer.fetchDeviceInfo(id: uid);
      final keys = isFw
          ? ['fw_ver', 'fwVer', 'fw_ver_new', 'fwVerNew']
          : ['bt_ver', 'btVer', 'bt_ver_new', 'btVerNew'];
      for (final k in keys) {
        final v = info[k];
        if (v is num && v.toInt() > 0 && v.toInt() != 0x1000) return v.toInt();
        if (v is String) {
          final n = int.tryParse(v);
          if (n != null && n > 0 && n != 0x1000) return n;
        }
      }
    } catch (_) {}
    return 0;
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
    const subtypes = [
      '',
      '老款3',
      '老款Y',
      '普通3',
      '普通Y',
      '焕新3',
      '焕新Y',
      '新S',
      '新X',
      '焕新YL',
      '其它'
    ];
    const hw5Table = [
      '未识别',
      '特斯拉普通3Y',
      '特斯拉焕新3Y',
      '特斯拉老SX',
      '特斯拉新SX',
      '小鹏P7',
      '小鹏',
      '理想',
      '阿维塔',
      '奔驰',
      '小米SU7',
      '小米YU7',
      '智界R7/S7',
      '小鹏M03老款',
      '岚图-梦想家',
      '岚图-知音/FREE',
      '其它'
    ];
    const defTable = [
      '未识别',
      '特斯拉',
      '问界M5新款',
      '问界M7老款',
      '问界M7新款',
      '问界/享界/尊界/尚界',
      '问界M5-ADS4.0+',
      '其它'
    ];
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

  void _toast(String msg) {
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
              gradient: LinearGradient(
                colors: R1Theme.isDark
                    ? const [Color(0xFF0B1220), Color(0xFF071A17)]
                    : const [Color(0xFFEAF2FE), Color(0xFFF0F9F6)],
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
                    _badge(ble.ble.isConnected ? '已连接' : '未连接',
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
                  ],
                ),
                const SizedBox(height: 10),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('设备MAC',
                        style: TextStyle(fontSize: 11, color: R1Theme.sub)),
                    const SizedBox(height: 2),
                    // 独占整行 + 等宽字体：MAC 17 字符在三分之一栏里必被 ellipsis 截成
                    // 「54:6c:50:75:83…」，这里改为整行显示并可长按复制。
                    SelectableText(
                      _mac,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: R1Theme.main,
                        fontFamily: 'monospace',
                        letterSpacing: 0.6,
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
                        ? R1Theme.green.withValues(alpha: .12)
                        : R1Theme.cardSoft,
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
                          color:
                              ble.ble.isConnected ? R1Theme.green : R1Theme.sub,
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
              _entry('固件刷写', '模块升降级与救砖', Icons.system_update_alt,
                  [const Color(0xFFA855F7), const Color(0xFF6366F1)], () {
                Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const OtaPage()));
              }),
              _entry(
                  '清理缓存',
                  '清理缓存并重启',
                  Icons.cleaning_services_outlined,
                  [const Color(0xFF0EA5E9), const Color(0xFF22C55E)],
                  _clearCache),
              _entry('调试模式', '模块与车辆的诊断', Icons.bug_report_outlined,
                  [const Color(0xFF8B5CF6), const Color(0xFFD946EF)], () {
                Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const DebugPage()));
              }),
              _entry(
                  '电池状态',
                  'BMS 总览',
                  Icons.battery_charging_full,
                  [const Color(0xFF0EA5E9), const Color(0xFF22C55E)],
                  () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const BatteryPage()))),
              _entry('场景开关', '一键启停快捷指令组', Icons.toggle_on_outlined,
                  [const Color(0xFF22D3EE), const Color(0xFFA855F7)], () {
                Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const ScenePage()));
              }),
              _entry(
                  '关于',
                  'APP信息',
                  Icons.info_outline,
                  [const Color(0xFFD946EF), const Color(0xFFF59E0B)],
                  _aboutTap),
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
                fontSize: 11, fontWeight: FontWeight.w700, color: color)),
      );

  Widget _infoCell(String label, String value) => Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(fontSize: 11, color: R1Theme.sub)),
            const SizedBox(height: 2),
            Text(value,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
          ],
        ),
      );

  Widget _entry(String title, String desc, IconData icon, List<Color> colors,
      VoidCallback onTap) {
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
    // 清理缓存：先断开蓝牙，再清偏好与运行时内存态，
    // 避免连接还挂着、页面却已无设备信息。
    await ble.ble.disconnect();
    final p = await SharedPreferences.getInstance();
    await p.clear();
    await ble.ble.resetSession();
    if (!mounted) return;
    _toast('缓存已清除，蓝牙已断开');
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
              onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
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

/// 内置固件（官方 packageFirmware/Bin 目录结构）
class _BuiltinModule {
  final String name;
  final List<String> fw; // 运行固件（.br）
  final List<String> bt; // BOOT 引导（.bin）
  const _BuiltinModule(this.name, this.fw, this.bt);
}

/// 内置固件兜底表：与官方小程序分包 packageFirmware/Bin 严格对齐（8 个裸 bin）。
/// 运行时以 assets/firmware/ 实际扫到的文件为准，本表只在扫目录失败时兜底。
const List<_BuiltinModule> _builtinFallback = [
  _BuiltinModule('TSL6-7', ['MAIN_4.1.7.bin'], ['BOOT_1.2.bin']),
  _BuiltinModule(
      'TSL8', ['MAIN_4.3.1.bin', 'MAIN_4.1.6.bin'], ['BOOT_1.2.bin']),
  _BuiltinModule(
      'TSL9', ['MAIN_4.3.1.bin', 'MAIN_4.1.6.bin'], ['BOOT_1.2.bin']),
];

/// 运行时内置固件表：由 [_scanBuiltinModules] 覆盖（官方 initBuiltinFirmware 等价物）
List<_BuiltinModule> _builtinModules = _builtinFallback;

const String _kFwRoot = 'assets/firmware';

/// 从文件名取版本号：MAIN_4.3.1.bin → [4,3,1] / BOOT_1.2.bin → [1,2]
List<int> _verOf(String file) {
  final m = RegExp(r'(\d+(?:\.\d+)*)').firstMatch(file);
  if (m == null) return const [];
  return m.group(1)!.split('.').map(int.tryParse).whereType<int>().toList();
}

/// 版本倒序（新在前），同版本按文件名稳定
int _cmpVerDesc(String a, String b) {
  final va = _verOf(a), vb = _verOf(b);
  for (var i = 0; i < va.length && i < vb.length; i++) {
    if (va[i] != vb[i]) return vb[i] - va[i];
  }
  if (va.length != vb.length) return vb.length - va.length;
  return a.compareTo(b);
}

/// 官方 initBuiltinFirmware 等价实现：扫 assets/firmware/<模块>/ → 合并兜底表去重 → 版本倒序。
/// 目录里丢新文件即可出现在列表里，不用改代码。
Future<List<_BuiltinModule>> _scanBuiltinModules() async {
  final found = <String, List<String>>{};
  try {
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    for (final key in manifest.listAssets()) {
      if (!key.startsWith('$_kFwRoot/')) continue;
      final rest = key.substring(_kFwRoot.length + 1);
      final slash = rest.indexOf('/');
      if (slash <= 0) continue;
      final mod = rest.substring(0, slash);
      final file = rest.substring(slash + 1);
      if (!file.toLowerCase().endsWith('.bin')) continue;
      (found[mod] ??= <String>[]).add(file);
    }
  } catch (_) {
    // 资源清单读不到（极老 SDK / 打包异常）：直接走兜底表
  }
  final names = <String>{
    ..._builtinFallback.map((m) => m.name),
    ...found.keys,
  }.toList()
    ..sort();
  final out = <_BuiltinModule>[];
  for (final name in names) {
    final fb = _builtinFallback.where((m) => m.name == name);
    final files = <String>{
      ...?found[name],
      if (fb.isNotEmpty) ...fb.first.fw,
      if (fb.isNotEmpty) ...fb.first.bt,
    }.toList();
    final fw = files.where((f) => f.toUpperCase().startsWith('MAIN')).toList()
      ..sort(_cmpVerDesc);
    final bt = files.where((f) => f.toUpperCase().startsWith('BOOT')).toList()
      ..sort(_cmpVerDesc);
    out.add(_BuiltinModule(name, fw, bt));
  }
  return out.isEmpty ? _builtinFallback : out;
}

class _OtaPageState extends State<OtaPage> {
  static const int _kPageSize = OtaBuilder.fixedPageSize; // 1026（官方固定）
  static const String _kSessionKey = 'tsl_ota_session'; // 官方断点续传 key
  static const int _kSessionTtlMs = 86400000; // 官方 F=864e5：24h
  static const int _kA1Preflight = 0xA1; // 免打扰/SIM 前置（官方 tx(161,…)）
  static const List<int> _dndHw = [3, 5, 6, 7, 8, 19]; // 免打扰硬件组
  static const List<int> _simHw = [4, 10]; // SIM 硬件组
  static const double _btHoldSec = 5; // 官方长按 5 秒解锁
  static const MethodChannel _native = MethodChannel('real_tsl/peripheral');

  // 刷写源（本地升级选的文件名，用于版本记录）
  String _fileName = '';
  bool _running = false;
  bool _downloading = false; // 官方 downloading：服务器下载中
  bool _forceBootActive = false;

  /// 原生外设广播通道自检：null=未探测/不可用，true=已注册可用
  bool? _peripheralReady;
  double _progress = 0;
  String _status = '';
  StreamSubscription? _otaSub;
  OtaController? _ctrl;

  // 双板块选择
  int _mainModuleIdx = 0;
  int _mainFwIdx = 0;
  int _btModuleIdx = 0;
  int _btFwIdx = 0;

  // BOOT 长按解锁
  bool _btUnlocked = false;
  double _btHoldLeft = 0;
  Timer? _btHoldTimer;

  // 当前版本（官方 fwVer/btVer）与新版本提示（官方 fwVerNew/btVerNew）
  String _fwVer = '--';
  String _btVer = '--';
  String _fwVerNew = '';
  String _btVerNew = '';
  int _hwCached = 0; // 模块 0xA0 帧 byte0 未上报硬件号时的兜底（刷写成功后按固件型号记录）
  String? _pendingTag; // 本次刷写识别到的固件型号（TSLx[-BOOT]）

  // 强制升级模式（官方 forceBootMode）
  bool _forceBootBusy = false;

  /// 扫描到的「-BOOT」广播名（设备停在升级模式时唯一可靠的型号来源）
  String _bootAdvName = '';

  // 固件读取 dump（官方 dump 状态机）
  bool _dumpVisible = true; // 固件提取默认展开（本次起不隐藏）
  String _dumpPhase = 'idle'; // idle/connected/ready/running/done
  String _dumpStartAddr = '01000';
  String _dumpEndAddr = '78000';
  bool _dumpRunning = false;
  int _dumpReceived = 0;
  int _dumpTotal = 0;
  int _dumpPercent = 0;
  String _dumpCurAddr = '';
  int _dumpSpeed = 0;
  final List<String> _dumpLogs = [];
  Uint8List? _dumpBuf;
  int _dumpPos = 0;
  int _dumpStartInt = 0;
  int _dumpSeq = 0;
  int _dumpSeqEnd = 0;
  bool _dumpSessionOpen = false;
  int _dumpEpoch = 0;
  Completer<Uint8List>? _dumpWait;

  @override
  void initState() {
    super.initState();
    // 官方 le()：订阅 [85,83,87,82,69] + 160(0xA0)。这里把 BLE 帧全部转发给状态机，
    // 0xA0 由 OtaController.onRx 处理（等待重连时触发 0x53）。
    _otaSub = ble.ble.rxFrames.listen((f) {
      if (_dumpRunning || _dumpWait != null) _onDumpFrame(f.type, f.data);
      _ctrl?.onRx(f.type, f.data);
    });
    ble.ble.connected.addListener(_onConn);
    ble.ble.deviceName.addListener(_onDevName);
    _loadBuiltinModules();
    _loadVersions();
    _autoSelectModule();
    _promptResumeIfAny();
    _refreshServerInfo();
    _probePeripheral();
  }

  /// 扫内置固件目录（官方 initBuiltinFirmware）→ 刷新列表并夹紧索引
  Future<void> _loadBuiltinModules() async {
    final mods = await _scanBuiltinModules();
    if (!mounted) return;
    setState(() {
      _builtinModules = mods;
      _mainModuleIdx = _clampIdx(_mainModuleIdx, mods.length);
      _btModuleIdx = _clampIdx(_btModuleIdx, mods.length);
      _mainFwIdx = _clampIdx(_mainFwIdx, mods[_mainModuleIdx].fw.length);
      _btFwIdx = _clampIdx(_btFwIdx, mods[_btModuleIdx].bt.length);
    });
  }

  static int _clampIdx(int i, int len) =>
      len <= 0 ? 0 : (i < 0 ? 0 : (i >= len ? len - 1 : i));

  Future<void> _probePeripheral() async {
    final ok = await ForceBoot.probe();
    if (!mounted) return;
    setState(() => _peripheralReady = ok == true);
  }

  @override
  void dispose() {
    _otaSub?.cancel();
    ble.ble.connected.removeListener(_onConn);
    ble.ble.deviceName.removeListener(_onDevName);
    _btHoldTimer?.cancel();
    _dumpEpoch++; // 停止 dump 请求
    // 兜底：若页面被非 PopScope 路径销毁（如系统根导航），中止状态机并恢复 gauge，
    // 避免重试定时器孤儿化持续发帧、gauge 一直暂停。
    if (_running) _ctrl?.abort();
    if (ForceBoot.isModeActive()) {
      // 页面销毁时若仍处于强制升级模式，不自动退出（广播继续，用户可在蓝牙页/固件页退出）
    }
    ble.ble.resumeGauge();
    super.dispose();
  }

  void _onConn() {
    if (!mounted) return;
    final name = ble.ble.deviceName.value;
    if (name.toUpperCase().endsWith('-BOOT')) _bootAdvName = name;
    _loadVersions();
    _autoSelectModule();
  }

  void _onDevName() {
    if (!mounted) return;
    final name = ble.ble.deviceName.value;
    final boot = name.toUpperCase().endsWith('-BOOT');
    if (boot != (_bootAdvName.isNotEmpty) || (boot && name != _bootAdvName)) {
      setState(() => _bootAdvName = boot ? name : '');
    }
  }

  /// 设备是否处于升级模式（Boot）
  ///   判据一：扫描/连接的广播名带 `-BOOT`（连接前即可判定，最可靠）
  ///   判据二：0xA0 帧 byte3 bit0 == 0（已连接时二次确认；0 是无效帧，排除）
  bool get _deviceInBoot {
    if (_bootAdvName.isNotEmpty) return true;
    final cfg = ble.ble.configBytes;
    if (!ble.ble.isConnected || cfg == null || cfg.length < 4) return false;
    return cfg[3] != 0 && (cfg[3] & 1) == 0;
  }

  /// 刷完运行固件后设备会自己重启进 Boot：3 秒内重扫，看到 -BOOT 立刻提示
  Future<void> _watchBootAfterFlash() async {
    for (var i = 0; i < 3; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!mounted) return;
      try {
        await ble.ble.startScan();
        await Future<void>.delayed(const Duration(seconds: 2));
        await ble.ble.stopScan();
      } catch (_) {
        continue;
      }
      if (!mounted) return;
      final hit = ble.ble.scanResults.value
          .where((d) => d.name.toUpperCase().endsWith('-BOOT'))
          .toList();
      if (hit.isNotEmpty) {
        setState(() => _bootAdvName = hit.first.name);
        _toast('设备已进入升级模式（${hit.first.name}）');
        return;
      }
    }
  }

  /// 官方 autoSelectModule：hw 19→9、7→6；按模块名 TSL\d 匹配自动选中
  void _autoSelectModule() {
    final cfg = ble.ble.configBytes;
    if (cfg == null || cfg.isEmpty) return;
    final target = switch (cfg[0]) {
      19 => 9,
      7 => 6,
      final v => v,
    };
    if (target <= 0) return;
    for (var i = 0; i < _builtinModules.length; i++) {
      if (_builtinModules[i].name.contains('$target')) {
        if (i != _mainModuleIdx || i != _btModuleIdx) {
          setState(() {
            _mainModuleIdx = i;
            _btModuleIdx = i;
            _mainFwIdx = 0;
            _btFwIdx = 0;
          });
        }
        return;
      }
    }
  }

  /// 当前版本：帧 byte1=BOOT / byte2=主控（BCD；0x10=官方未知值 → 查 tsl_fwvers）
  void _loadVersions() {
    SharedPreferences.getInstance()
        .then((p) => p.getInt('tsl_hw_ver'))
        .then((v) {
      if (mounted && v != null && v > 0) setState(() => _hwCached = v);
    });
    final cfg = ble.ble.configBytes;
    if (cfg == null || cfg.length < 3) {
      setState(() {
        _fwVer = '--';
        _btVer = '--';
      });
      return;
    }
    final uid = ble.uid;
    final inBoot = _deviceInBoot;
    _loadVersionCached(inBoot ? 0x1000 : _fwWord(cfg), uid, true).then((v) {
      if (mounted) setState(() => _fwVer = v);
    });
    _loadVersionCached(
            inBoot ? _bootWordForFrame(cfg) : _btWord(cfg), uid, false)
        .then((v) {
      if (mounted) setState(() => _btVer = v);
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
      int frameByte, Uint8List? uid, bool isFw) async {
    // 官方「4096 = 版本未知」判定；其余一律按模块上报值显示
    if (frameByte != 0x1000) {
      return _versionText(frameByte);
    }
    if (uid == null || uid.length < 12) return '--';
    final uidHex = uid
        .sublist(0, 12)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    final cached = await _readCachedVer(uidHex, isFw);
    if (cached > 0) return _versionText(cached);
    final cloud = await _cloudVer(uidHex, isFw);
    if (cloud > 0) {
      await _writeCachedVer(uidHex, isFw, cloud);
      return _versionText(cloud);
    }
    // BOOT 1.0.0 编码 0x1000 与官方“未知”同值 → 固定 V1.0.0；主控保持「未上报」
    if (!isFw) return 'V1.0.0';
    return '未上报';
  }

  static Future<int> _readCachedVer(String uid, bool isFw) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('tsl_fwvers');
      if (raw == null || raw.isEmpty) return 0;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final e = map[uid];
      if (e is Map<String, dynamic>) {
        final v = e[isFw ? 'fw' : 'bt'];
        if (v is num && v > 0) return v.toInt();
      }
    } catch (_) {}
    return 0;
  }

  static Future<void> _writeCachedVer(String uid, bool isFw, int ver) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      Map<String, dynamic> map;
      try {
        map = jsonDecode(prefs.getString('tsl_fwvers') ?? '{}')
            as Map<String, dynamic>;
      } catch (_) {
        map = <String, dynamic>{};
      }
      final e = (map[uid] as Map<String, dynamic>?) ?? <String, dynamic>{};
      e[isFw ? 'fw' : 'bt'] = ver;
      map[uid] = e;
      await prefs.setString('tsl_fwvers', jsonEncode(map));
    } catch (_) {}
  }

  static Future<int> _cloudVer(String uid, bool isFw) async {
    try {
      final info = await OtaServer.fetchDeviceInfo(id: uid);
      final keys = isFw
          ? ['fw_ver', 'fwVer', 'fw_ver_new', 'fwVerNew']
          : ['bt_ver', 'btVer', 'bt_ver_new', 'btVerNew'];
      for (final k in keys) {
        final v = info[k];
        if (v is num && v.toInt() > 0 && v.toInt() != 0x1000) return v.toInt();
        if (v is String) {
          final n = int.tryParse(v);
          if (n != null && n > 0 && n != 0x1000) return n;
        }
      }
    } catch (_) {}
    return 0;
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

      final fwNew =
          ver((info['fw_ver_new'] as num?) ?? (info['fwVerNew'] as num?));
      final btNew =
          ver((info['bt_ver_new'] as num?) ?? (info['btVerNew'] as num?));
      setState(() {
        _fwVerNew = fwNew;
        _btVerNew = btNew;
      });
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
              onPressed: () => Navigator.pop(ctx), child: const Text('继续升级')),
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
    if (ForceBoot.isModeActive()) {
      // 官方：设备正在重启进入升级模式
      _toast('设备正在重启进入升级模式，请稍候');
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
              onPressed: () => Navigator.pop(ctx, true), child: Text(confirm)),
        ],
      ),
    );
  }

  /// 刷入内置固件（isMain=true 运行固件 / false BOOT 引导）
  Future<void> _flashBuiltin(bool isMain,
      {int? moduleIdx, int? fwIndex}) async {
    if (!await _guardUpgrade()) return;
    if (!mounted) return;
    if (_builtinModules.isEmpty) {
      _toast('内置固件目录为空，请重新安装完整包');
      return;
    }
    final idx = _clampIdx(moduleIdx ?? (isMain ? _mainModuleIdx : _btModuleIdx),
        _builtinModules.length);
    final mod = _builtinModules[idx];
    final pick = fwIndex ?? (isMain ? _mainFwIdx : _btFwIdx);
    final file = isMain
        ? (mod.fw.isEmpty ? null : mod.fw[_clampIdx(pick, mod.fw.length)])
        : (mod.bt.isEmpty ? null : mod.bt[_clampIdx(pick, mod.bt.length)]);
    if (file == null) {
      _toast('该模块文件夹内没有可刷入的固件');
      return;
    }
    Uint8List bin;
    try {
      bin = await _readBuiltin(mod, file);
    } catch (e) {
      _toast('内置固件读取失败：$e');
      return;
    }
    setState(() => _fileName = file);
    await _otaWith(bin, isBoot: !isMain);
  }

  /// 当前硬件号：0xA0 帧 > 广播名
  int _hwNow() {
    final f = ble.ble.deviceInfoFrame;
    if (f != null && f.isNotEmpty && f[0] > 0) return f[0];
    return _hwFromName(ble.ble.deviceName.value);
  }

  /// 硬件号 → 内置固件目录序号；-1 表示匹配不到
  int _idxForHw(int hw) {
    final want = hw == 19
        ? 'TSL9'
        : (hw == 8 ? 'TSL8' : ((hw == 6 || hw == 7) ? 'TSL6-7' : ''));
    if (want.isEmpty) return -1;
    for (var i = 0; i < _builtinModules.length; i++) {
      if (_builtinModules[i].name == want) return i;
    }
    return -1;
  }

  /// 内置升级：进入即按硬件自动匹配；匹配不到弹窗手动选硬件 + 固件
  Future<void> _builtinUpgrade(bool isMain) async {
    if (_running || _downloading) {
      _toast('固件升级中，请勿操作');
      return;
    }
    if (_builtinModules.isEmpty) {
      _toast('内置固件目录为空，请重新安装完整包');
      return;
    }
    final hw = _hwNow();
    var auto = _idxForHw(hw);
    final matched = auto >= 0;
    if (!matched) auto = isMain ? _mainModuleIdx : _btModuleIdx;
    var mIdx = _clampIdx(auto, _builtinModules.length);
    var fIdx = 0;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setDlg) {
        final mod = _builtinModules[mIdx];
        final files = isMain ? mod.fw : mod.bt;
        if (fIdx >= files.length) fIdx = 0;
        return AlertDialog(
          title: Text(isMain ? '内置升级 · 运行固件' : '内置升级 · BOOT 引导'),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // 匹配成功不打扰（不显示「已自动匹配」），只在未匹配时提示手动选
                if (!matched) ...[
                  Text('未匹配到硬件，请手动选择模块与固件',
                      style: TextStyle(fontSize: 12, color: R1Theme.warn)),
                  const SizedBox(height: 10),
                ],
                Text('硬件模块',
                    style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (var i = 0; i < _builtinModules.length; i++)
                      ChoiceChip(
                        label: Text(_builtinModules[i].name),
                        selected: mIdx == i,
                        onSelected: (_) => setDlg(() {
                          mIdx = i;
                          fIdx = 0;
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Text('固件文件',
                    style: TextStyle(fontSize: 12, color: R1Theme.sub)),
                const SizedBox(height: 6),
                if (files.isEmpty)
                  Text('该模块没有${isMain ? '运行' : 'BOOT'}固件',
                      style: TextStyle(fontSize: 12, color: R1Theme.warn))
                else
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (var i = 0; i < files.length; i++)
                        ChoiceChip(
                          label: Text(files[i]),
                          selected: fIdx == i,
                          onSelected: (_) => setDlg(() => fIdx = i),
                        ),
                    ],
                  ),
                const SizedBox(height: 10),
                Text('刷写前请保证供电稳定，升级中断电会导致模块进入升级模式。',
                    style: TextStyle(fontSize: 11, color: R1Theme.sub)),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed:
                    files.isEmpty ? null : () => Navigator.pop(ctx, true),
                child: const Text('确认升级')),
          ],
        );
      }),
    );
    if (ok != true || !mounted) return;
    if (isMain) {
      _mainModuleIdx = mIdx;
      _mainFwIdx = fIdx;
    } else {
      _btModuleIdx = mIdx;
      _btFwIdx = fIdx;
    }
    await _flashBuiltin(isMain, moduleIdx: mIdx, fwIndex: fIdx);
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
  Future<void> _otaServerUpgrade(bool isBoot) async {
    if (!await _guardUpgrade()) return;
    if (!mounted) return;
    final uid = ble.uid;
    if (uid == null || uid.length < 12) return;
    final id24 = uid
        .sublist(0, 12)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    final isApp = isBoot ? 0 : 1;
    final kind = isBoot ? 'BOOT 引导固件' : '运行固件';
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
        final btNew = ver(info['bt_ver_new'] ?? info['btVerNew']);
        if (mounted) {
          setState(() {
            _fwVerNew = fwNew;
            _btVerNew = btNew;
          });
        }
      }
      // 分页下载 + ee() 校验（OtaServer.fetchFirmware 内完成）
      if (!mounted) return;
      setState(() => _status = '正在从官方服务器下载固件…');
      final bin = await OtaServer.fetchFirmware(
        id: id24,
        isapp: isApp,
        onProgress: (got, total) {
          if (mounted) {
            setState(() => _status = '官方服务器下载 $got/$total 页…');
          }
        },
      );
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _fileName = '官方OTA-${isBoot ? 'BOOT' : 'MAIN'}';
      });
      await _otaWith(bin, isBoot: isBoot);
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

  /// 导出内置固件（下载BIN）：.br 解压为 .bin，经系统文件对话框保存。
  /// 官方 onDownloadTap：运行固件优先选 4.1.6 开头的固件；文件名空则用时间戳兜底。
  Future<void> _exportFirmware(bool isMain) async {
    if (_running || _downloading) {
      _toast('固件升级中，请勿操作');
      return;
    }
    final mod = _builtinModules[isMain ? _mainModuleIdx : _btModuleIdx];
    var fwIdx = isMain ? _mainFwIdx : _btFwIdx;
    if (isMain) {
      // 官方：下载BIN 运行固件默认 4.1.6 优先（不跟随下拉）
      final m416 = mod.fw.indexWhere((f) => f.startsWith('4.1.6'));
      if (m416 >= 0) fwIdx = m416;
    }
    final file =
        isMain ? mod.fw[fwIdx] : (mod.bt.isEmpty ? null : mod.bt[_btFwIdx]);
    if (file == null) {
      _toast('该模块文件夹内没有可导出的固件');
      return;
    }
    Uint8List bin;
    try {
      bin = await _readBuiltin(mod, file);
    } catch (e) {
      _toast('固件读取失败：$e');
      return;
    }
    if (!mounted) return;
    var base = file.replaceAll(RegExp(r'\.[bB][iI][nN]$'), '');
    if (base.isEmpty) base = _stamp(); // 官方 p(m)||stamp()
    final path = await FilePicker.platform.saveFile(
      dialogTitle: '导出固件',
      fileName: 'TSL-${isMain ? 'MAIN' : 'BOOT'}-$base.bin',
      type: FileType.custom,
      allowedExtensions: ['bin'],
      bytes: bin,
    );
    if (path == null || !mounted) return;
    try {
      await File(path).writeAsBytes(bin);
      _toast('已导出：$path');
    } catch (e) {
      _toast('导出失败：$e');
    }
  }

  /// 发送固件（官方微信 shareFile 替代：Android 系统分享）
  Future<void> _shareFirmware(bool isMain) async {
    if (_running || _downloading) {
      _toast('固件升级中，请勿操作');
      return;
    }
    final mod = _builtinModules[isMain ? _mainModuleIdx : _btModuleIdx];
    final file = isMain
        ? mod.fw[_mainFwIdx]
        : (mod.bt.isEmpty ? null : mod.bt[_btFwIdx]);
    if (file == null) {
      _toast('该模块文件夹内没有可发送的固件');
      return;
    }
    Uint8List bin;
    try {
      bin = await _readBuiltin(mod, file);
    } catch (e) {
      _toast('固件读取失败：$e');
      return;
    }
    if (!mounted) return;
    try {
      final ok = await _native.invokeMethod<bool>('share', {
        'name': 'TSL-${isMain ? 'MAIN' : 'BOOT'}-$file',
        'bytes': bin,
      });
      if (ok != true) _toast('发送失败');
    } on PlatformException catch (e) {
      _toast('发送失败：${e.message}');
    }
  }

  /// 强制升级模式（救砖）：手机模拟 TSL-BOOT 外设广播（官方 B0813077）。
  /// 确认 → 断开连接 → 原生外设广播（62B5）→ 5 秒后自动退出并跳蓝牙页。
  Future<void> _forceBoot() async {
    if (_running || _downloading) {
      _toast('固件升级中，请勿操作');
      return;
    }
    if (ForceBoot.isModeActive()) {
      // 退出（官方 v()）
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('退出强制升级模式'),
          content: const Text('确定退出强制升级模式吗?\r\n'
              '退出后将恢复蓝牙\r\n请重新搜索连接设备'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('退出')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      await ForceBoot.exit();
      if (mounted) {
        setState(() {});
        _toast('已退出强制升级模式');
      }
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('强制升级模式'),
        content: const Text('强制升级模式将模拟 TSL-BOOT 广播\r\n'
            '设备检测到后强制重启进入升级模式\r\n\r\n'
            '确定进入吗?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确定')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _forceBootBusy = true);
    try {
      // 官方 start()：先断开已连接设备，再切外设广播
      if (ble.ble.isConnected) {
        await ble.ble.disconnect();
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      if (!mounted) return;
      final started = await ForceBoot.start();
      if (!mounted) return;
      if (!started) {
        _toast('开启强制升级模式失败');
        return;
      }
      _log('强制升级模式已开启（广播中）\n'
          '模块检测到后将强制重启进入升级模式（约 10 秒）\n'
          '广播不会自动停止，确认后手动点击「退出强制升级模式」');
      // 官方 forceBoot 无超时：广播一直保持，直到用户手动退出或离开页面。
      // 早期版本这里有个 5 秒定时器，模块重启还没走完广播就撤了，
      // 结果"设备重启了但没进升级模式"——已删除，勿再加回。
      setState(() {}); // 让按钮立即切换为「退出」
    } on MissingPluginException catch (_) {
      // 原生侧没注册 real_tsl/peripheral：只可能是安装包不含该实现
      // （旧包 / 其他 flavour 包）。直接给出可执行的结论，不再抛一串异常名。
      if (mounted) {
        _toast('当前安装包不含外设广播实现，请安装 v1.78 及以上版本');
      }
    } on PlatformException catch (e) {
      if (mounted) _toast(_mapForceBootError(e.code));
    } catch (e) {
      if (mounted) _toast('开启强制升级模式失败：$e');
    } finally {
      if (mounted) setState(() => _forceBootBusy = false);
    }
  }

  static String _mapForceBootError(String code) => switch (code) {
        'peripheral' => '当前系统不支持外设广播模式',
        'not_available' => '请先开启手机蓝牙',
        'advertise' => '请在系统设置里允许「附近的设备」权限（广播）',
        'location' => '请在系统设置中允许本应用使用蓝牙与定位',
        'already' => '蓝牙适配器未就绪，请稍后重试',
        _ => '开启强制升级模式失败（$code）',
      };

  /// 官方 confirmFirmware(ne)：固件 TSL\d vs 硬件 hw_ver。
  /// 允许 r===i 或（TSL6 固件 + TSL7 硬件）视为匹配；其余不匹配给警告弹窗。
  ({bool match, int r, int i})? _hardwareMatch(String tag) {
    final m = RegExp(r'TSL(\d)').firstMatch(tag);
    if (m == null) return null;
    final r = int.parse(m.group(1)!);
    final rHw = _hwFromTag(tag); // 固件型号 → 硬件码（TSL9→19），与设备侧同量纲
    final hw = _resolveHw();
    if (hw <= 0) return null;
    // 量纲修正：以前拿型号数字 9 直接比硬件码 19，导致每次刷 TSL9 都误报「不匹配」
    return (match: rHw == hw || (r == 6 && hw == 7), r: r, i: hw);
  }

  /// 设备硬件码（官方口径：只认「确认过的型号」）
  /// 优先级：0xA0 帧 byte0 上报 > 广播名（TSL9-BOOT → 19）> 刷写成功后写入的缓存。
  /// 本代模块 byte0 恒为 0，不进 Boot 时不广播型号，所以缓存是常态来源。
  int _resolveHw() {
    final cfg = ble.ble.configBytes;
    final raw = (cfg != null && cfg.isNotEmpty) ? cfg[0] : 0;
    if (raw > 0) return raw;
    final byName = _hwFromName(ble.ble.deviceName.value);
    if (byName > 0) return byName;
    return _hwCached;
  }

  /// 广播名 → 硬件码（TSL9-BOOT / TSL9 → 19；非 TSL 系不参与型号判定）
  static int _hwFromName(String? name) {
    if (name == null) return 0;
    final m = RegExp(r'^TSL\s*(\d)').firstMatch(name.trim().toUpperCase());
    if (m == null) return 0;
    final d = int.parse(m.group(1)!);
    return d == 9 ? 19 : d;
  }

  /// 固件型号 → 硬件号（官方映射：TSL9=19，其余同数字）
  static int _hwFromTag(String tag) {
    final m = RegExp(r'TSL(\d)').firstMatch(tag);
    if (m == null) return 0;
    final d = int.parse(m.group(1)!);
    return d == 9 ? 19 : d;
  }

  /// 官方 120 条指纹表（assets/registry/firmware_sha256.json），一次加载常驻
  static Map<String, Map<String, dynamic>>? _fwRegistry;

  /// 按 SHA256 查官方发布序列；返回 null = 不在表内
  Future<Map<String, dynamic>?> _lookupFirmware(Uint8List bin) async {
    if (_fwRegistry == null) {
      try {
        final raw =
            await rootBundle.loadString('assets/registry/firmware_sha256.json');
        final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
        _fwRegistry = {for (final e in list) (e['s'] as String): e};
      } catch (_) {
        _fwRegistry = const {};
      }
    }
    if (_fwRegistry!.isEmpty) return null;
    final digest = sha256.convert(bin).toString();
    return _fwRegistry![digest];
  }

  /// 官方 update()/flashBuiltin() 确认弹窗文案 + ne() 硬件匹配 + 指纹校验
  Future<bool?> _confirmFlash(String tag, bool isBoot, {Uint8List? bin}) async {
    final kind = isBoot ? 'BOOT引导' : '运行';
    final hw = _hardwareMatch(tag);
    // 刷前指纹校验（官方 firmware-registry：命中则显示版本/日期/页数）
    Map<String, dynamic>? reg;
    if (bin != null) reg = await _lookupFirmware(bin);
    if (!mounted) return null; // 异步查表后可能已经离开页面
    if (bin != null && reg == null) {
      // 未命中：官方同样允许刷，但要明确告诉用户「这不是官方发布的镜像」
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('未在官方发布序列'),
          content: Text('这个镜像的 SHA256 不在官方 120 条指纹表里。\r\n\r\n'
              '型号：$tag\r\n'
              '大小：${(bin.length / 1024).toStringAsFixed(1)} KB\r\n'
              'SHA256：${sha256.convert(bin).toString().substring(0, 12)}…\r\n\r\n'
              '可能是自制/修改版镜像。刷入失败会进 Boot，可再用官方固件救回，\r\n'
              '但自行确认风险。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('仍然继续')),
          ],
        ),
      );
      if (go != true) return false;
      if (!mounted) return false;
    }
    // BOOT 区写坏即变砖（只能 CH340+WCHISPStudio 重烧），不允许跨型号「确认继续」
    if (isBoot && hw != null && !hw.match) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('已阻止刷写'),
          content: Text('BOOT 引导固件与硬件不匹配\r\n\r\n'
              '固件：TSL_${hw.r}\r\n'
              '硬件：TSL_${hw.i}\r\n\r\n'
              'BOOT 区写坏后 App 无法恢复，\r\n'
              '只能拆机用 CH340 + WCHISPStudio 重烧。\r\n\r\n'
              '运行固件可跨型号试刷，BOOT 不可以。'),
          actions: [
            FilledButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
          ],
        ),
      );
      return false;
    }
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
    _pendingTag = tag;
    final tagBoot = tag.endsWith('-BOOT');
    if (isBoot != tagBoot) {
      _toast(tagBoot ? '这是 BOOT 引导固件，请用「BOOT升级」板块刷入' : '这是主程序固件，请用「运行固件」板块刷入');
      return;
    }
    // 官方 te() 大小限制：A=4096, S=15360（BOOT 4-15KB）；y=20480, T=262144（运行 20-256KB）
    if (isBoot && (bin.length < 4096 || bin.length > 15360)) {
      _toast(
          'BOOT 固件大小应为 4KB~15KB（当前 ${(bin.length / 1024).toStringAsFixed(1)}KB）');
      return;
    }
    if (!isBoot && (bin.length < 20480 || bin.length > 262144)) {
      _toast(
          '运行固件大小应为 20KB~256KB（当前 ${(bin.length / 1024).toStringAsFixed(1)}KB）');
      return;
    }
    // 官方 update()/flashBuiltin()：升级前确认（含 ne() 硬件匹配）
    final confirmed = await _confirmFlash(tag, isBoot, bin: bin);
    if (confirmed != true || !mounted) return;

    // 暂停 gauge 保活，避免 0xB0 帧在写页期间插入（尤其刷 BOOT 时 BLE 不断）
    ble.ble.suspendGauge();
    // 刷写独占链路：屏蔽 0xD0/0xB0 轮询帧（首页 500ms 电量轮询会插进页分包）
    BleService.otaBusy = true;

    final uid = ble.uid;
    if (uid == null || uid.length < 12) {
      _toast('未获取到设备ID，请重新连接设备');
      ble.ble.resumeGauge();
      return;
    }
    final isApp = isBoot ? 0 : 1;
    final cfg = ble.ble.configBytes;
    final hwVer = (cfg != null && cfg.isNotEmpty) ? cfg[0] : null;
    final builder = OtaBuilder(pageSize: _kPageSize, uid: uid, isApp: isApp);
    setState(() {
      _running = true;
      _progress = 0;
      _status = '开始刷写…';
      _forceBootActive = false;
    });
    _ctrl = OtaController(
      builder: builder,
      onSend: (type, data) => ble.ble.send(type, data),
      onLog: (m) => _log(m),
      onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      },
      onAwaitReconnect: () {
        setState(() => _forceBootActive = true);
        _waitReconnect();
      },
      // 官方 K()：刷 BOOT 同样先发 0x55(isApp=0) 探测——响应 [1] 直接写页；
      // 响应 [0] → 状态机报"模块处于升级模式，只能升级运行固件"。不跳过 prepare。
      // 官方 z()：每 5 页存断点进度（tsl_ota_session）
      onCheckpoint: (cp) => _saveCheckpoint(cp),
      hwVer: hwVer,
      onFinished: (ok, msg) async {
        if (ok) {
          unawaited(_watchBootAfterFlash()); // 刷完可能已进升级模式，2–5 秒内提示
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
        BleService.otaBusy = false;
        if (!mounted) return;
        setState(() {
          _running = false;
          _forceBootActive = false;
          _status = ok ? '刷写成功' : '刷写失败';
        });
        // 官方 onOtaState：done 且 forceBootMode → exit + 提示 + 跳蓝牙页
        if (ok && ForceBoot.isModeActive()) {
          await ForceBoot.exit();
          if (!mounted) return;
          _toast('升级完成，已退出强制升级模式');
          rootTab.value = 1;
          Navigator.of(context).popUntil((r) => r.isFirst);
          return;
        }
        showDialog(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(ok ? '成功' : '失败'),
            content: Text(msg),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx), child: const Text('好')),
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

  /// 内置固件读取：assets/firmware/<模块>/<文件>（.br=zip 内包同名 .bin）
  Future<Uint8List> _readBuiltin(_BuiltinModule mod, String file) async {
    final data = await rootBundle.load('assets/firmware/${mod.name}/$file');
    final bytes = data.buffer.asUint8List();
    final lower = file.toLowerCase();
    if (lower.endsWith('.bin')) return bytes;
    return _unpackBin(bytes, file);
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
      if (bin[start] != 0x54 ||
          bin[start + 1] != 0x53 ||
          bin[start + 2] != 0x4C) {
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
            '模块若停在 Boot 模式，官方只允许刷「运行固件」：\n'
            '重新连接后请用「运行固件」板块刷主程序固件恢复，\n'
            '不要在 Boot 模式下刷 BOOT 固件（会被模块拒绝）。');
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
    final m = RegExp(r'(\d{1,2})\.(\d{1,2})(?:\.(\d{1,2}))?').firstMatch(name);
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
      final e = (map[uidHex] as Map<String, dynamic>?) ??
          <String, dynamic>{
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
      // 记录硬件型号：下次 0xA0 未上报 hw 时用它做固件/硬件匹配
      final tag = _pendingTag;
      if (tag != null) {
        final hw = _hwFromTag(tag);
        if (hw > 0) {
          await prefs.setInt('tsl_hw_ver', hw);
          _hwCached = hw;
        }
      }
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

  // ===== 固件读取 dump（对齐官方 dumpOpenSession/dumpReadPage/dumpLoop） =====

  List<int> _dumpUid() {
    final uid = ble.uid;
    if (uid == null || uid.length < 12) return const [];
    return uid.sublist(0, 14).toList();
  }

  void _onDumpFrame(int type, Uint8List data) {
    final w = _dumpWait;
    if (w == null || w.isCompleted) return;
    if (type == 0x53) {
      if (data.isNotEmpty && data[0] == 0) {
        w.complete(data);
      } else {
        w.completeError(Exception('0x53 应答异常'));
      }
    } else if (type == 0x52) {
      w.complete(data);
    }
  }

  /// 官方 dumpRequest：3s 超时，重试 ≤6；epoch 变化即停止
  Future<Uint8List> _dumpRequest(List<int> payload, int op) async {
    final epoch = _dumpEpoch;
    for (var r = 0; r < 6; r++) {
      final w = Completer<Uint8List>();
      _dumpWait = w;
      unawaited(
          ble.ble.send(op, Uint8List.fromList(payload)).catchError((_) {}));
      try {
        final res = await w.future.timeout(const Duration(milliseconds: 3000));
        _dumpWait = null;
        return res;
      } on TimeoutException {
        _dumpWait = null;
        if (epoch != _dumpEpoch) throw Exception('已停止');
      } on Exception {
        _dumpWait = null;
        if (epoch != _dumpEpoch) throw Exception('已停止');
        rethrow;
      }
    }
    throw Exception('第 $_dumpSeq 页多次失败');
  }

  /// 0x53 打开读回通道（[0]+UID，只置标志不擦除不复位）
  Future<void> _dumpOpenSession() async {
    final uid = _dumpUid();
    if (uid.isEmpty) throw Exception('无设备 UID，请重连设备');
    final r = await _dumpRequest([0, ...uid], 0x53);
    if (r.isEmpty || r[0] != 0) throw Exception('0x53 应答异常');
    _dumpSessionOpen = true;
  }

  /// 0x52 读页（[seqHi,seqLo]+UID，回 1026B 校验 seq，数据 1024B）
  Future<Uint8List> _dumpReadPage(int seq) async {
    final uid = _dumpUid();
    if (uid.isEmpty) throw Exception('无设备 UID，请重连设备');
    final r = await _dumpRequest([(seq >> 8) & 0xFF, seq & 0xFF, ...uid], 0x52);
    if (r.length != 1026 ||
        r[0] != ((seq >> 8) & 0xFF) ||
        r[1] != (seq & 0xFF)) {
      throw Exception('0x52 页头/长度不符');
    }
    return Uint8List.sublistView(r, 2, 1026);
  }

  /// 自检：物理 0x8000 首字节 === 0x6F（seq=28）
  Future<bool> _dumpSelfCheck() async {
    final e = await _dumpReadPage(28);
    if (e[0] != 0x6F) {
      _dumpLog(
          '警告：物理 0x8000 首字节=0x${e[0].toRadixString(16)}（非 0x6F；读取结果请自行甄别）');
      return false;
    }
    _dumpLog('通道自检通过：物理 0x8000 首字节=0x6F（原厂固件，可读区间 0x1000 起）');
    return true;
  }

  static const int _dumpPageBytes = 1024; // 官方 _=1024
  static const int _dumpBase = 0x1000; // 官方 b=4096
  static const int _dumpMax = 0x78000; // 官方 491520

  void _dumpLog(String m) {
    if (!mounted) return;
    setState(() => _dumpLogs.add(m));
  }

  void _dumpSetRange(String s, String e) {
    _dumpPos = 0;
    _dumpBuf = null;
    if (mounted) {
      setState(() {
        _dumpStartAddr = s;
        _dumpEndAddr = e;
        _dumpReceived = 0;
        _dumpTotal = 0;
        _dumpPercent = 0;
        _dumpCurAddr = '';
        _dumpSpeed = 0;
        _dumpRunning = false;
        _dumpPhase = 'connected';
      });
    }
    _dumpLog(
        '已选区间 0x${int.parse(s, radix: 16).toRadixString(16)}~0x${int.parse(e, radix: 16).toRadixString(16)}');
  }

  Future<void> _dumpStart() async {
    if (_running || _downloading) {
      _toast('固件升级中，请勿操作');
      return;
    }
    if (ForceBoot.isModeActive()) {
      _toast('设备正在重启进入升级模式，请稍候');
      return;
    }
    if (!ble.ble.isConnected) {
      _toast('请先连接设备');
      return;
    }
    if (_dumpRunning) return;
    final a = int.tryParse(_dumpStartAddr.replaceFirst(RegExp(r'^0x'), ''),
        radix: 16);
    final r =
        int.tryParse(_dumpEndAddr.replaceFirst(RegExp(r'^0x'), ''), radix: 16);
    if (a == null || r == null || r <= a) {
      _toast('地址区间无效（16 进制）');
      return;
    }
    if (a < _dumpBase || r > _dumpMax) {
      _toast('原厂固件可读区间 0x1000~0x78000（前 4KB 引导页读不到）');
      return;
    }
    if ((a - _dumpBase) % _dumpPageBytes != 0 ||
        (r - a) % _dumpPageBytes != 0) {
      _toast('需按 0x400 对齐的 1KB 整页');
      return;
    }
    final resume = _dumpBuf != null &&
        _dumpStartInt == a &&
        _dumpTotal == r - a &&
        _dumpPos > 0 &&
        _dumpPos < _dumpTotal &&
        _dumpSessionOpen;
    if (!resume) {
      _dumpStartInt = a;
      _dumpTotal = r - a;
      _dumpPos = 0;
      _dumpBuf = Uint8List(_dumpTotal);
      _dumpSeq = (a - _dumpBase) ~/ _dumpPageBytes;
      _dumpSeqEnd = _dumpSeq + _dumpTotal ~/ _dumpPageBytes;
      _dumpLog(
          '区间 0x${a.toRadixString(16)}~0x${r.toRadixString(16)}，共 ${_dumpTotal ~/ _dumpPageBytes} 页 / $_dumpTotal 字节');
    } else {
      _dumpLog(
          '继续读取，断点 seq=$_dumpSeq（物理 0x${(_dumpBase + _dumpSeq * _dumpPageBytes).toRadixString(16)}）');
    }
    if (!mounted) return;
    setState(() {
      _dumpRunning = true;
      _dumpReceived = _dumpPos;
      _dumpTotal = _dumpTotal;
      _dumpPercent =
          (_dumpPos * 100 / (_dumpTotal == 0 ? 1 : _dumpTotal)).floor();
      _dumpPhase = 'running';
    });
    try {
      if (!resume) {
        await _dumpOpenSession();
        _dumpLog('打开原厂读回通道（0x53，只置标志不擦除不复位）...');
      }
      await _dumpSelfCheck();
      _dumpLoop();
    } catch (e) {
      if (!mounted) return;
      final msg = e.toString();
      if (msg.contains('已停止') || msg.contains('未连接') || msg.contains('无设备')) {
        _dumpLog(msg);
      } else {
        _dumpLog('读取失败: $msg');
        setState(() {
          _dumpRunning = false;
          _dumpPhase = _dumpSessionOpen ? 'ready' : 'connected';
        });
      }
    }
  }

  void _dumpLoop() {
    if (!_dumpRunning || !mounted) return;
    if (_dumpSeq >= _dumpSeqEnd) {
      _dumpFinish();
      return;
    }
    final e = _dumpSeq;
    _dumpReadPage(e).then((page) {
      if (!mounted || !_dumpRunning) return;
      _dumpBuf!.setRange(_dumpPos, _dumpPos + page.length, page);
      _dumpPos += _dumpPageBytes;
      _dumpSeq++;
      setState(() {
        _dumpReceived = _dumpPos;
        _dumpPercent =
            (_dumpPos * 100 / (_dumpTotal == 0 ? 1 : _dumpTotal)).floor();
        _dumpCurAddr = '0x${(_dumpStartInt + _dumpPos).toRadixString(16)}';
      });
      _dumpLoop();
    }).catchError((Object err) {
      if (!mounted) return;
      if (err.toString().contains('已停止')) return;
      _dumpLog('seq=$e 失败: $err，已暂停（可点「继续读取」重试）');
      setState(() {
        _dumpRunning = false;
        _dumpPhase = 'ready';
      });
    });
  }

  void _dumpFinish() {
    if (!mounted) return;
    setState(() {
      _dumpRunning = false;
      _dumpPhase = 'done';
      _dumpPercent = 100;
      _dumpReceived = _dumpTotal;
      _dumpCurAddr = '0x${(_dumpStartInt + _dumpTotal).toRadixString(16)}';
    });
    _dumpLog('读取完成！共 $_dumpTotal 字节，点「保存并导出」生成 BIN');
  }

  void _dumpPause() {
    if (!_dumpRunning) return;
    _dumpEpoch++;
    setState(() {
      _dumpRunning = false;
      _dumpPhase = _dumpSessionOpen ? 'ready' : 'connected';
    });
    _dumpLog('已暂停，进度已保留（可点「继续读取」）');
  }

  /// 官方 dumpGen：hw 8→8、9/19→9、其他 6。
  /// 以前只读 0xA0 帧 byte0（本代恒 0）→ 恒 return 6，所有备份都叫 TSL6_rd_…
  /// 现走 _resolveHw()：帧上报 → 广播名 → 刷写后缓存；真未知返回 0（文件名用 UNKNOWN）。
  int _dumpGen() {
    final hw = _resolveHw();
    if (hw == 8) return 8;
    if (hw == 9 || hw == 19) return 9;
    if (hw == 6 || hw == 7) return 6;
    return 0;
  }

  /// 官方 stamp()：时间戳文件名兜底
  static String _stamp() {
    final now = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${now.year}${p(now.month)}${p(now.day)}_${p(now.hour)}${p(now.minute)}${p(now.second)}';
  }

  /// 官方 onDumpExport：保存并导出 BIN
  Future<void> _dumpExport() async {
    if (_dumpBuf == null || _dumpPos <= 0) {
      _toast('还没有数据');
      return;
    }
    final n = _dumpStartInt;
    final gen = _dumpGen();
    final name =
        '${gen > 0 ? 'TSL$gen' : 'UNKNOWN'}_rd_${n.toRadixString(16).padLeft(5, '0')}-'
        '${(n + _dumpPos).toRadixString(16).padLeft(5, '0')}_${_stamp()}.bin';
    final data = _dumpPos == _dumpBuf!.length
        ? _dumpBuf!
        : Uint8List.sublistView(_dumpBuf!, 0, _dumpPos);
    if (!mounted) return;
    final path = await FilePicker.platform.saveFile(
      dialogTitle: '导出固件读取',
      fileName: name,
      type: FileType.custom,
      allowedExtensions: ['bin'],
      bytes: data,
    );
    if (path == null || !mounted) return;
    try {
      await File(path).writeAsBytes(data);
      _dumpLog('已生成文件：$name（${data.length} 字节，基址 0x${n.toRadixString(16)}）');
    } catch (e) {
      _dumpLog('写文件失败: $e');
    }
  }

  // ===== UI =====

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 刷写进行中禁止返回（防误退导致定时器孤儿、模块写一半中断变砖）
      canPop: !_running && !_downloading && !_forceBootBusy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && (_running || _downloading || _forceBootBusy)) {
          _toast('升级进行中，请勿离开本页；如需中止请等待失败/超时');
        }
      },
      child: Scaffold(
        backgroundColor: R1Theme.bg,
        appBar: AppBar(title: const Text('固件刷写')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_deviceInBoot) ...[
              _buildBootBanner(),
              const SizedBox(height: 12),
            ],
            _buildStatusBar(),
            const SizedBox(height: 12),
            _buildMainCard(),
            const SizedBox(height: 16),
            _buildBootCard(),
            if (_running || _downloading || _status.isNotEmpty) ...[
              const SizedBox(height: 20),
              LinearProgressIndicator(value: _downloading ? null : _progress),
              const SizedBox(height: 8),
              Text(
                _downloading
                    ? _status
                    : '进度 ${(_progress * 100).toStringAsFixed(0)}%\n$_status',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.grey, fontSize: 12),
              ),
            ],
            const SizedBox(height: 16),
            _buildRescueCard(),
            if (_dumpVisible) ...[
              const SizedBox(height: 16),
              _buildDumpCard(),
            ],
          ],
        ),
      ),
    );
  }

  /// 官方固件页 TOP 状态条：强制升级模式 / 已连接 / 引导模式 / 未连接 + ID
  Widget _buildStatusBar() {
    final forceBoot = ForceBoot.isModeActive();
    final connected = ble.ble.isConnected;
    final uid = ble.uid;
    final id = (uid == null || uid.length < 12)
        ? '--'
        : uid
            .sublist(0, 12)
            .map((x) => x.toRadixString(16).padLeft(2, '0'))
            .join();
    final (String label, Color color) = forceBoot
        ? ('强制升级模式', const Color(0xFFDC2626))
        : connected
            ? (_forceBootActive
                ? ('引导模式', Colors.orange)
                : ('已连接', Colors.green))
            : ('未连接', Colors.grey);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: R1Theme.card,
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
              style: TextStyle(color: R1Theme.sub, fontSize: 12)),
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
                    style: TextStyle(color: R1Theme.sub, fontSize: 12)),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: _ghostBtn('内置升级', Icons.inventory_2_outlined,
                      () => _builtinUpgrade(true)),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _ghostBtn('本地升级', Icons.folder_open, _localUpgrade),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _ghostBtn('固件读取', Icons.memory,
                      _dumpVisible ? () => _toast('固件读取区已在本页下方') : _toggleDump),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _toggleDump() {
    setState(() => _dumpVisible = !_dumpVisible);
    if (_dumpVisible) {
      _dumpLog('固件读取（实验性）：可读回模块原厂固件生成 BIN 备份');
      _dumpLog('区间 0x1000~0x78000，需按 0x400 对齐的 1KB 整页');
    }
  }

  /// 升级模式识别按钮：按广播名挑出对应模块（TSL9-BOOT → TSL9 目录）
  int _moduleIdxForBoot() {
    final hw = _hwFromName(
        _bootAdvName.isEmpty ? ble.ble.deviceName.value : _bootAdvName);
    final want = hw == 19 ? 9 : hw;
    if (want > 0) {
      for (var i = 0; i < _builtinModules.length; i++) {
        if (_builtinModules[i].name.contains('$want')) return i;
      }
    }
    return _clampIdx(_mainModuleIdx, _builtinModules.length);
  }

  /// 升级模式横幅：型号用广播名，直接给「继续升级 / 退出升级模式」
  Widget _buildBootBanner() {
    final label = _bootAdvName.isEmpty ? '设备处于升级模式' : '设备处于升级模式（$_bootAdvName）';
    final busy = _running || _downloading;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.orange.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.orange.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.system_update_alt,
                  size: 16, color: Colors.orange),
              const SizedBox(width: 6),
              Expanded(
                child: Text(label,
                    style: const TextStyle(
                        fontSize: 13, fontWeight: FontWeight.w700)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text('模块已重启进引导区。此时只能刷「运行固件」，BOOT 引导区不可写。',
              style: TextStyle(fontSize: 11, height: 1.5)),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: busy
                      ? null
                      : () =>
                          _flashBuiltin(true, moduleIdx: _moduleIdxForBoot()),
                  style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 10)),
                  child: const Text('继续升级', style: TextStyle(fontSize: 13)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton(
                  onPressed: busy ? null : _exitBootMode,
                  style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 10)),
                  child: const Text('退出升级模式', style: TextStyle(fontSize: 13)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 退出升级模式：先退手机广播；否则发 0xA5 让模块重启回运行态
  Future<void> _exitBootMode() async {
    if (ForceBoot.isModeActive()) {
      await ForceBoot.exit();
      if (!mounted) return;
      setState(() => _forceBootActive = false);
      _toast('已退出强制升级模式');
      return;
    }
    final uid = ble.uid;
    if (uid == null || uid.length < 14) {
      _toast('未获取到设备 UID，请重新连接模块后再试');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出升级模式'),
        content: const Text('将向模块发送重启命令（0xA5），让它回到运行态。\r\n\r\n'
            '若 30 秒内没有回到运行态，说明引导区不支持该命令，\r\n'
            '请改用「继续升级」刷入运行固件退出。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('发送重启')),
        ],
      ),
    );
    if (ok != true) return;
    await ble.ble.reboot(Uint8List.fromList(uid));
    _toast('已发送重启命令；若无反应请用「继续升级」刷运行固件');
  }

  Widget _buildBootCard() {
    final verNew = _btVerNew.isNotEmpty ? ' · 新版本 $_btVerNew' : '';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('BOOT升级（慎重）',
                style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: Colors.orange)),
            const SizedBox(height: 8),
            // 锁定区：长按 5 秒解锁（官方 btLocked/btHoldLeft）
            GestureDetector(
              onLongPressStart: (_) => _btHoldStart(),
              onLongPressEnd: (_) => _btHoldEnd(),
              onLongPressMoveUpdate: _btHoldMove,
              child: Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
                decoration: BoxDecoration(
                  color: _btUnlocked
                      ? Colors.green.withValues(alpha: .12)
                      : Colors.orange.withValues(alpha: .1),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                      color: _btUnlocked ? Colors.green : Colors.orange),
                ),
                child: Column(
                  children: [
                    Text(
                      _btUnlocked ? '已解锁 · 可直接执行 BOOT 升级' : '已锁定 · 长按 5 秒解锁',
                      style: TextStyle(
                        color: _btUnlocked ? Colors.green : Colors.orange,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (!_btUnlocked && _btHoldLeft > 0) ...[
                      const SizedBox(height: 4),
                      Text('继续按住 ${_btHoldLeft.ceil()}s',
                          style: const TextStyle(
                              color: Colors.orange, fontSize: 12)),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text('BOOT 引导固件 · 当前 $_btVer$verNew',
                style: TextStyle(color: R1Theme.sub, fontSize: 12)),
            if (_deviceInBoot) ...[
              const SizedBox(height: 6),
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: Colors.orange.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(8),
                  border:
                      Border.all(color: Colors.orange.withValues(alpha: 0.35)),
                ),
                child: const Text(
                    '设备处于升级模式：Boot 态下无法写引导区。\n'
                    '请先用上方「继续升级」刷运行固件退出升级模式。',
                    style: TextStyle(fontSize: 11, height: 1.6)),
              ),
            ],
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed:
                    (_running || _downloading || !_btUnlocked || _deviceInBoot)
                        ? null
                        : () => _builtinUpgrade(false),
                icon: const Icon(Icons.inventory_2_outlined),
                label: const Text('内置 BOOT 升级'),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed:
                    (_running || _downloading || !_btUnlocked || _deviceInBoot)
                        ? null
                        : _localUpgrade,
                icon: const Icon(Icons.folder_open),
                label: const Text('选择本地 BOOT 固件刷写'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 刷机救砖区（官方 WXML：硬件准备/软件/注意 + 强制升级模式入口 + 复制闲鱼链接）
  Widget _buildRescueCard() {
    final isForceBoot = ForceBoot.isModeActive();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.healing, color: Colors.redAccent),
                const SizedBox(width: 8),
                const Text('刷机救砖',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                const Spacer(),
                Text('强制升级模式',
                    style: TextStyle(
                        color: isForceBoot ? Colors.red : Colors.grey,
                        fontSize: 12,
                        fontWeight:
                            isForceBoot ? FontWeight.bold : FontWeight.normal)),
              ],
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: (_running || _downloading || _forceBootBusy)
                    ? null
                    : _forceBoot,
                icon: Icon(
                    isForceBoot
                        ? Icons.stop_circle
                        : Icons.radio_button_checked,
                    color: isForceBoot ? Colors.redAccent : Colors.orange),
                label: Text(
                    isForceBoot ? '退出强制升级模式' : '进入强制升级模式（模拟 TSL-BOOT 广播）',
                    style: const TextStyle(fontSize: 13)),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  side: BorderSide(
                      color: isForceBoot ? Colors.redAccent : Colors.orange),
                ),
              ),
            ),
            if (isForceBoot) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: Colors.redAccent.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: Colors.redAccent.withValues(alpha: 0.35)),
                ),
                child: const Text(
                    '广播中，不会自动停止。\n'
                    '请等待模块重启（约 10 秒）并确认是否进入升级模式，\n'
                    '再手动点上方按钮退出。',
                    style: TextStyle(fontSize: 11, height: 1.6)),
              ),
            ],
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(
                    _peripheralReady == true
                        ? Icons.check_circle_outline
                        : (_peripheralReady == false
                            ? Icons.error_outline
                            : Icons.help_outline),
                    size: 14,
                    color: _peripheralReady == true
                        ? Colors.green
                        : (_peripheralReady == false
                            ? Colors.redAccent
                            : Colors.grey)),
                const SizedBox(width: 5),
                Text(
                  _peripheralReady == true
                      ? '原生广播通道：可用'
                      : (_peripheralReady == false
                          ? '原生广播通道：不可用（当前安装包未注册，请装最新版）'
                          : '原生广播通道：检测中…'),
                  style: TextStyle(
                      fontSize: 11,
                      color: _peripheralReady == true
                          ? Colors.green
                          : (_peripheralReady == false
                              ? Colors.redAccent
                              : Colors.grey)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
                '硬件准备：CH340/CH343 串口模块 + WCH32V208 目标板\r\n'
                '软件：WCHISPStudio（烧录） / WCH-LinkUtility（读取）\r\n'
                '注意：地址 0x40000（40000）处为蓝牙库，勿擦除！',
                style:
                    TextStyle(fontSize: 12, color: Colors.grey, height: 1.5)),
          ],
        ),
      ),
    );
  }

  /// 固件读取区（dump）：区间预设 + 进度 + 暂停/继续 + 保存导出
  Widget _buildDumpCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('固件读取（实验性）',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 4),
            const Text(
                '可读回模块原厂固件生成 BIN 备份\r\n'
                '区间 0x1000~0x78000，前 4KB 引导页读不到',
                style: TextStyle(fontSize: 12, color: Colors.grey)),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              children: [
                _chip('全部', () => _dumpSetRange('01000', '78000')),
                _chip('APP区', () => _dumpSetRange('08000', '20000')),
                _chip('蓝牙库', () => _dumpSetRange('40000', '48000')),
                _chip('引导', () => _dumpSetRange('01000', '08000')),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: TextEditingController(text: _dumpStartAddr),
                    onChanged: (v) => _dumpStartAddr = v,
                    decoration: const InputDecoration(
                        labelText: '起始地址(hex)',
                        isDense: true,
                        border: OutlineInputBorder()),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: TextEditingController(text: _dumpEndAddr),
                    onChanged: (v) => _dumpEndAddr = v,
                    decoration: const InputDecoration(
                        labelText: '结束地址(hex)',
                        isDense: true,
                        border: OutlineInputBorder()),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _ghostBtn(
                      _dumpRunning
                          ? '暂停'
                          : (_dumpPhase == 'done' ? '重新读取' : '开始读取'),
                      _dumpRunning ? Icons.pause : Icons.play_arrow,
                      () => _dumpRunning ? _dumpPause() : _dumpStart()),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _ghostBtn('保存并导出', Icons.save_alt, _dumpExport),
                ),
              ],
            ),
            if (_dumpTotal > 0 || _dumpRunning) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(value: _dumpPercent / 100),
              const SizedBox(height: 4),
              Text(
                '$_dumpPercent% · $_dumpReceived/$_dumpTotal 字节'
                '${_dumpCurAddr.isEmpty ? '' : ' · 当前 $_dumpCurAddr'}'
                '${_dumpSpeed > 0 ? ' · ${_dumpSpeed}B/s' : ''}',
                style: const TextStyle(fontSize: 11, color: Colors.grey),
              ),
            ],
            if (_dumpLogs.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: R1Theme.cardSoft,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  _dumpLogs.join('\n'),
                  style: TextStyle(fontSize: 11, color: R1Theme.sub),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _chip(String label, VoidCallback onTap) {
    return ActionChip(
      label: Text(label, style: const TextStyle(fontSize: 12)),
      onPressed: _dumpRunning ? null : onTap,
    );
  }

  void _btHoldStart() {
    if (_deviceInBoot) {
      _toast('设备处于升级模式，BOOT 引导区不可写');
      return;
    }
    if (_btUnlocked || _running || _downloading) return;
    _btHoldTimer?.cancel();
    _btHoldLeft = _btHoldSec;
    setState(() {});
    _btHoldTimer = Timer.periodic(const Duration(milliseconds: 200), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      setState(() => _btHoldLeft -= 0.2);
      if (_btHoldLeft <= 0) {
        t.cancel();
        setState(() {
          _btUnlocked = true;
          _btHoldLeft = 0;
        });
        _toast('已解锁，可执行 BOOT 升级');
      }
    });
  }

  void _btHoldEnd() {
    _btHoldTimer?.cancel();
    // 官方 e0：按住不足 5 秒回弹
    if (!_btUnlocked && mounted) {
      setState(() => _btHoldLeft = 0);
    }
  }

  void _btHoldMove(LongPressMoveUpdateDetails d) {
    // 官方 t0：位移 ≥12px 取消解锁
    if (d.offsetFromOrigin.distance > 12) {
      _btHoldTimer?.cancel();
      setState(() => _btHoldLeft = 0);
    }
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

  Widget _comboRow({
    required int moduleIdx,
    required int fwIdx,
    required void Function(int) onModule,
    required void Function(int) onFw,
    required List<String> fwList,
  }) {
    return Row(
      children: [
        Expanded(
          child: DropdownButtonFormField<int>(
            initialValue: moduleIdx,
            decoration: const InputDecoration(
                labelText: '模块', isDense: true, border: OutlineInputBorder()),
            items: [
              for (var i = 0; i < _builtinModules.length; i++)
                DropdownMenuItem(
                    value: i, child: Text(_builtinModules[i].name)),
            ],
            onChanged:
                (_running || _downloading) ? null : (v) => onModule(v ?? 0),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: DropdownButtonFormField<int>(
            initialValue: fwIdx,
            decoration: const InputDecoration(
                labelText: '固件', isDense: true, border: OutlineInputBorder()),
            items: [
              for (var i = 0; i < fwList.length; i++)
                DropdownMenuItem(value: i, child: Text(fwList[i])),
            ],
            onChanged: (_running || _downloading || fwList.isEmpty)
                ? null
                : (v) => onFw(v ?? 0),
          ),
        ),
      ],
    );
  }
}

/// 主控/BOOT 版本字：byte2 为高字节，byte58 为低字节。
/// ⚠️ 178B 长帧里 byte46..62 是 VIN，byte58 已被 VIN 第 13 位占用，
/// 不能再当版本低字节（否则 VIN 里的 "3" 会把 4.1.x 显示成 4.1.33 / 1.0.33）。
/// 该长度下只取高字节（版本显示为 X.Y.0），与官方「版本未知」判定一致。
int _fwWord(Uint8List cfg) {
  final hi = cfg[2] << 8;
  if (cfg.length == 178) return hi;
  return hi | (cfg.length > 58 ? cfg[58] : 0);
}

int _btWord(Uint8List cfg) {
  final hi = cfg[1] << 8;
  if (cfg.length == 178) return hi;
  return hi | (cfg.length > 58 ? cfg[58] : 0);
}

/// 设备停在 -BOOT 时，当前 0xA0 的主控字可能被 Boot 占用。
/// 优先取有效的主控字，其次取 boot 字；都未知则交给 0x1000 缓存兜底。
int _bootWordForFrame(Uint8List cfg) {
  final main = _fwWord(cfg);
  if (main > 0 && main != 0x1000) return main;
  final boot = _btWord(cfg);
  if (boot > 0 && boot != 0x1000) return boot;
  return 0x1000;
}
