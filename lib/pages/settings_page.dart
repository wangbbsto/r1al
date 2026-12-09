import 'package:flutter/material.dart';

import '../core/ui.dart';

import '../app.dart';
import '../core/app_theme.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';
import 'backup_page.dart';
import 'd933_page.dart';
import 'device_cmd_page.dart';
import 'tpms_page.dart';
import 'gauge_menu_page.dart';

/// 控制页（对应官方 4.0.2 `pages/set`「控制」）：
/// 顶部连接状态 + 通用设置（深色/跟随系统/自动深色/字体大小）+
/// 功能模块 6 宫格（显示与仪表/蓝牙配对/维护模式/参数配置/TPMS信息/恢复默认）。
///
/// 通用设置现在是真的生效：三个开关驱动 [AppTheme]（互斥关系同官方），
/// 字体滑杆驱动全局 textScaler。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _dark = AppTheme.manualDark;
  bool _follow = AppTheme.followSystem;
  bool _autoDark = AppTheme.autoDark;
  double _fontSize = AppTheme.fontSize;

  void _toast(String s) {
    R1Toast.show(context, s);
  }

  Future<void> _goMaintain() async {
    if (!ble.ble.isConnected) {
      _toast('请先连接模块');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('维护模式'),
        content: const Text('车辆必须处于安全静止状态。确定进入维护模式吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('进入'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await ble.ble.send(Op.vehicleCtrl, [VehicleCmd.goService]);
      _toast('维护模式指令已发送');
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  Future<void> _goReset() async {
    if (!ble.ble.isConnected) {
      _toast('请先连接模块');
      return;
    }
    final uid = ble.uid;
    if (uid == null) {
      _toast('未取得模块 UID，请先重新读取设备信息');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复默认'),
        content: const Text('确定要将所有参数恢复默认设置吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('恢复'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      // 官方 factoryReset：tx(164, getUid(deviceInfo))，必须带 14B UID
      await ble.ble.restoreDefault(uid);
      // 模块已恢复默认，App 本地指令开关状态同步归零；自定义配置页不删。
      await D933Page.clearSavedState();
      _toast('恢复默认指令已发送');
    } catch (e) {
      _toast('发送失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _statusBar(),
          const SizedBox(height: 12),
          _generalSettings(),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text('功能模块',
                style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
          ),
          _moduleGrid(),
        ],
      ),
    );
  }

  Widget _statusBar() {
    // 双监听：connected + authenticated 都变才刷新（认证由配置帧即时置位，
    // 只监听 connected 会一直显示「验证中…」）
    return ValueListenableBuilder<bool>(
      valueListenable: ble.ble.connected,
      builder: (_, ok, __) => ValueListenableBuilder<bool>(
        valueListenable: ble.ble.authenticated,
        builder: (_, authed, __) => Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: ok
                        ? (authed ? R1Theme.greenBright : R1Theme.warn)
                        : R1Theme.danger,
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  ok ? (authed ? '已连接' : '验证中…') : '未连接',
                  style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: R1Theme.main),
                ),
                const Spacer(),
                Text(
                  ble.ble.isConnected
                      ? ble.ble.deviceName.value
                      : '点击前往蓝牙页连接模块',
                  style: TextStyle(fontSize: 12, color: R1Theme.sub),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---- 通用设置（官方 set 页）----
  Widget _generalSettings() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: Column(
          children: [
            _switchRow('深色模式', '强制使用深色主题（会关闭下面两个自动模式）', _dark, (v) async {
              await AppTheme.setManualDark(v);
              if (!mounted) return;
              setState(() {
                _dark = AppTheme.manualDark;
                _follow = AppTheme.followSystem;
                _autoDark = AppTheme.autoDark;
              });
            }),
            const Divider(height: 1),
            _switchRow('跟随系统', '随手机深色/浅色自动切换（会关闭自动深色）', _follow, (v) async {
              await AppTheme.setFollowSystem(v);
              if (!mounted) return;
              setState(() {
                _dark = AppTheme.manualDark;
                _follow = AppTheme.followSystem;
                _autoDark = AppTheme.autoDark;
              });
            }),
            const Divider(height: 1),
            _switchRow('自动深色', '18:00 - 06:00 自动切换（会关闭跟随系统）', _autoDark,
                (v) async {
              await AppTheme.setAutoDark(v);
              if (!mounted) return;
              setState(() {
                _dark = AppTheme.manualDark;
                _follow = AppTheme.followSystem;
                _autoDark = AppTheme.autoDark;
              });
            }),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('字体大小',
                            style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: R1Theme.main)),
                        const SizedBox(height: 2),
                        Text('${_fontSize.round()} · 全局界面缩放',
                            style: TextStyle(fontSize: 11, color: R1Theme.sub)),
                      ],
                    ),
                  ),
                  SizedBox(
                    width: 170,
                    child: Slider(
                      value: _fontSize,
                      min: 14,
                      max: 28,
                      divisions: 14,
                      activeColor: R1Theme.pri,
                      onChanged: (v) {
                        setState(() => _fontSize = v);
                        AppTheme.setFontSize(v);
                      },
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _switchRow(
      String name, String desc, bool value, ValueChanged<bool> onChanged) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: R1Theme.main)),
                const SizedBox(height: 2),
                Text(desc, style: TextStyle(fontSize: 11, color: R1Theme.sub)),
              ],
            ),
          ),
          Switch(
            value: value,
            activeTrackColor: R1Theme.swon,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  // ---- 功能模块 6 宫格（官方 set 页）----
  Widget _moduleGrid() {
    final items = <(String, String, String, IconData, List<Color>)>[
      (
        'display',
        '显示与仪表',
        '显示与仪表盘的设置',
        Icons.speed,
        [const Color(0xFF0891B2), const Color(0xFF0EA5E9)]
      ),
      (
        'backup',
        '备份恢复',
        '模块配置备份与恢复',
        Icons.backup_outlined,
        [const Color(0xFFF59E0B), const Color(0xFFF43F5E)]
      ),
      (
        'maintain',
        '维护模式',
        '车辆进入维护模式',
        Icons.build,
        [const Color(0xFF6366F1), const Color(0xFF8B5CF6)]
      ),
      (
        'config',
        '参数配置',
        '模块基础参数',
        Icons.tune,
        [const Color(0xFF8B5CF6), const Color(0xFFD946EF)]
      ),
      (
        'tpms',
        'TPMS信息',
        '胎压与实时数据',
        Icons.sensors,
        [const Color(0xFF0EA5E9), const Color(0xFF22C55E)]
      ),
      (
        'reset',
        '恢复默认',
        '模块恢复出厂设置',
        Icons.restart_alt,
        [const Color(0xFFD946EF), const Color(0xFFF59E0B)]
      ),
    ];
    return GridView.count(
      crossAxisCount: 3,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 10,
      crossAxisSpacing: 10,
      childAspectRatio: 0.92,
      children: [
        for (final (id, title, desc, icon, colors) in items)
          _moduleTile(id, title, desc, icon, colors),
      ],
    );
  }

  Widget _moduleTile(
      String id, String title, String desc, IconData icon, List<Color> colors) {
    return R1Pressable(
      onTap: () => _onModule(id),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: R1Theme.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: R1Theme.line2),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: colors,
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, size: 22, color: Colors.white),
            ),
            const SizedBox(height: 8),
            Text(title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: R1Theme.main)),
            const SizedBox(height: 2),
            Text(desc,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: R1Theme.sub)),
          ],
        ),
      ),
    );
  }

  void _onModule(String id) {
    switch (id) {
      case 'display':
        // 官方「显示与仪表」→ pages/gaugeMenu（仪表设置）
        Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const GaugeMenuPage()));
      case 'backup':
        // 模块配置备份恢复（入口从「我的」迁到控制页，蓝牙配对入口上移到模块设置）
        Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const BackupPage()));
      case 'maintain':
        _goMaintain();
      case 'config':
        // 官方「参数配置」= 设备管理指令（激活/反激活/查询/解绑/服务器设置）
        Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const DeviceCmdPage()));
      case 'tpms':
        Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const TpmsPage()));
      case 'reset':
        _goReset();
    }
  }
}
