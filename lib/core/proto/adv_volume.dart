/// 高级功能 · 提示音音量开关（4 路）
///
/// 音量是“一次性开/关信号”：
///   ① 开 5% / 关 10%
///   ② 开 15% / 关 20%
///   ③ 开 25% / 关 30%
///   ④ 开 35% / 关 40%
/// 同一个开档重复设置仍是同一个值，不会自动跳到关档；要关必须切到关档。
library;

import 'dart:typed_data';

class AdvVolumePreset {
  final String name;
  final String desc;
  final int on;
  final int off;

  const AdvVolumePreset(this.name, this.desc, this.on, this.off);
}

const List<AdvVolumePreset> advVolumePresets = [
  AdvVolumePreset('红绿灯感知', '绿灯丝滑起步 Pro', 5, 10),
  AdvVolumePreset('屏蔽道路限速', '含车内摄像头屏蔽', 15, 20),
  AdvVolumePreset('Eap', '', 25, 30),
  AdvVolumePreset('解锁 85 米召唤', '', 35, 40),
];

/// UI 百分比 → 模块设置 beep 的 raw 值（官方 settings.dart 的 beep options）
const Map<int, int> _rawByPercent = {
  0: 0,
  5: 1,
  10: 2,
  15: 3,
  20: 4,
  25: 5,
  30: 6,
  35: 7,
  40: 8,
  45: 9,
  50: 10,
  55: 20,
  60: 30,
  65: 50,
  70: 70,
  75: 90,
  80: 110,
  85: 130,
  90: 150,
  95: 170,
  100: 255,
};

int advBeepRaw(int percent) => _rawByPercent[percent] ?? 255;

int? advBeepPercent(int raw) {
  for (final e in _rawByPercent.entries) {
    if (e.value == raw) return e.key;
  }
  return null;
}

/// D9 状态查询固定帧：CAN ID 0xD93B，数据 `01 00 00 00 00 E3`
const int advD9QueryId = 0xD93B;
const List<int> advD9QueryData = [0x01, 0x00, 0x00, 0x00, 0x00, 0xE3];

/// 2.3.5 真机口径：先打开接收态，再给模块 300ms 稳定时间。
/// C0 调试接收态打开后到首发查询的间隔。
/// 3.0.14：模块在「数据调试模式」里停留越久越容易触发车机侧复位（实测 1.9s
/// 的 3 发窗口必掉 CAN，单发约 0.5s 窗口不复位）。这里压到 120ms，够模块进态。
const Duration advD9OpenDelay = Duration(milliseconds: 120);
const Duration advD9RetryDelay = Duration(milliseconds: 800);

/// 只发 1 条，不再 800ms×3 重发：多发不提高命中率，只拉长 C0 占用时长。
const int advD9MaxAttempts = 1;

Future<void> _advD9Delay(Duration duration) => Future<void>.delayed(duration);

/// 一次 D9 查询会话：开接收态后最多发 3 条，收到有效回包时
/// [shouldContinue] 变为 false，下一条不再发送。延迟可注入以便单元测试。
Future<void> runAdvD9Query({
  required Future<void> Function() openChannel,
  required Future<void> Function() sendQuery,
  required bool Function() shouldContinue,
  Future<void> Function(Duration) delay = _advD9Delay,
}) async {
  if (!shouldContinue()) return;
  await openChannel();
  await delay(advD9OpenDelay);
  for (var attempt = 0; attempt < advD9MaxAttempts; attempt++) {
    if (!shouldContinue()) return;
    await sendQuery();
    if (attempt + 1 < advD9MaxAttempts) {
      await delay(advD9RetryDelay);
    }
  }
}

/// D9 回包：实机 `D9 3B 01 S1 S2 S3 S4`，保留旧 `D9 38` 兼容。
/// S1–S4 依次为红绿灯感知、屏蔽道路限速、Eap、解锁85米召唤；00=关，01=开。
/// 不依赖末尾校验字节，也不依赖外层 07 FE。
class AdvD9Status {
  final bool s1;
  final bool s2;
  final bool s3;
  final bool s4;

  const AdvD9Status(this.s1, this.s2, this.s3, this.s4);

  List<bool> get values => [s1, s2, s3, s4];

  /// 在 0xC0 帧里找 `D9 3B 01`，兼容旧 `D9 38 01` 与前置 bus 字节。
  static AdvD9Status? parse(Uint8List data) {
    for (var i = 0; i + 7 <= data.length; i++) {
      if (data[i] != 0xD9 ||
          (data[i + 1] != 0x3B && data[i + 1] != 0x38) ||
          data[i + 2] != 0x01) {
        continue;
      }
      final s = [data[i + 3], data[i + 4], data[i + 5], data[i + 6]];
      if (s.any((v) => v != 0 && v != 1)) continue;
      return AdvD9Status(
        s[0] == 1,
        s[1] == 1,
        s[2] == 1,
        s[3] == 1,
      );
    }
    return null;
  }
}

/// 原始 BLE 分包的 D9 3B/38 拼包器。
/// 裸回包没有 55 7F 业务头，可能被拆在任意字节处；逐包直接解析会永久丢帧。
class AdvD9StreamParser {
  final List<int> _pending = <int>[];

  AdvD9Status? push(List<int> chunk) {
    if (chunk.isNotEmpty) _pending.addAll(chunk);
    final status = AdvD9Status.parse(Uint8List.fromList(_pending));
    if (status != null) {
      _pending.clear();
      return status;
    }
    // 无完整回包时只保留有限尾巴，足够覆盖 07 FE / D9 命令头跨包。
    if (_pending.length > 64) {
      _pending.removeRange(0, _pending.length - 16);
    }
    return null;
  }

  void reset() => _pending.clear();
}
