/// 电芯电压帧（0xD1）与 DC-DC 帧（0xD2）
///
/// 严格照官方 `services/batteryParser.js` 的 `parseCellFrame` / `parseDcdc`：
///
/// 电芯帧（0xD1）：
///   0     u8  : 帧序号（起始串号 = 3 × 该值，0/1/2/3…，本帧第 1 串编号 = 起始串号 + 1）
///   2..3  u16 : 第 1 串电压，0.1mV（×1e-4 V）
///   4..5  u16 : 第 2 串
///   6..7  u16 : 第 3 串
/// 一帧只带 3 串。**串数不是固定 12**：官方 `state.cells` 是不定长数组，
/// 按帧里的起始串号向后扩展（安全上限 300），持续订阅能一直往下累；
/// 渲染时 `list = cells.filter(Boolean)`，没读到的串不占位、不显示。
///
/// DC-DC 帧（0xD2）：
///   0..1  u16 : 输入电压 0.01V
///   2..3  u16 : 输出电压 0.1V
///   4..5  u16 : 输出电流 0.1A
///   输出功率 = 输出电压 × 输出电流（整数 W）
library;

import 'dart:typed_data';

/// 电芯累积状态：对应官方 `{maxVol, minVol, cells}`。
///
/// 官方 `cells` 是普通数组（`cells: []`），按串号动态增长；
/// 旧实现固定 12 槽，串号 ≥12 时整帧被丢弃——这是"电芯不止 12 个却只显示 12 格"的原因。
class CellState {
  CellState({this.maxSlots = defaultSlots})
      : cells = <double?>[],
        maxVol = 0,
        minVol = 255,
        lastIndex = -1;

  /// 官方安全上限：`s > 300 && (s = 300)`。
  /// 起始串号本身封顶 300，再加一帧 3 串 → 最多 303 个槽位。
  static const int maxStartIndex = 300;
  static const int defaultSlots = maxStartIndex + 3; // 一帧 3 串

  final int maxSlots;

  /// 按串号（0-based）累积；未读到的位置为 null，不参与渲染
  final List<double?> cells;
  double maxVol;
  double minVol;
  int lastIndex;

  /// 已读到的串数
  int get count {
    var n = 0;
    for (final v in cells) {
      if (v != null) n++;
    }
    return n;
  }

  /// 已读到的串，按串号升序，跳过中间没读到的空洞
  List<(int, double)> get filled {
    final out = <(int, double)>[];
    for (var i = 0; i < cells.length; i++) {
      final v = cells[i];
      if (v != null) out.add((i, v));
    }
    return out;
  }

  void reset() {
    cells.clear();
    maxVol = 0;
    minVol = 255;
    lastIndex = -1;
  }
}

/// 一帧解析结果（对应官方 `{state, list, index, maxVol, minVol, avgVol, imbVol}`）
class CellFrameResult {
  const CellFrameResult({
    required this.index,
    required this.maxVol,
    required this.minVol,
    required this.avgVol,
    required this.imbMv,
    required this.valid,
  });

  final int index;
  final double maxVol;
  final double minVol;
  final double avgVol;
  final double imbMv;
  final bool valid;
}

class BatteryCellCodec {
  /// 官方每帧固定 3 串
  static const int cellsPerFrame = 3;

  /// 官方 `s > 300 && (s = 300)`
  static const int maxStartIndex = CellState.maxStartIndex;

  static CellState createState({int maxSlots = CellState.defaultSlots}) =>
      CellState(maxSlots: maxSlots);

  /// 解析一帧电芯电压并写入 [state]；长度不足返回 null。
  static CellFrameResult? parse(Uint8List f, CellState state) {
    if (f.length < 4) return null;
    var start = cellsPerFrame * f[0];
    if (start > maxStartIndex) start = maxStartIndex;
    var maxVol = state.maxVol;
    var minVol = state.minVol <= 0 ? 255.0 : state.minVol;

    for (var b = 0; b < cellsPerFrame * 2; b += 2) {
      final at = b + 4;
      if (f.length < at) continue; // 官方 `u(t, b+4)`：len >= b+4 才算够
      final slot = start + b ~/ 2; // 0-based 串号，官方 f 从 s 起递增
      final raw = f[b + 2] | (f[b + 3] << 8);
      // 官方 `Number(p.toFixed(3))`：3 位取整，保证与最高/最低同值可直接比较
      final v = (1e-4 * raw * 1000).round() / 1000;
      if (v <= 0) continue;
      if (v > maxVol) maxVol = v;
      if (v < minVol) minVol = v;
      if (slot >= 0 && slot < state.maxSlots) {
        while (state.cells.length <= slot) {
          state.cells.add(null);
        }
        state.cells[slot] = v;
      }
    }
    state.maxVol = maxVol;
    state.minVol = minVol;
    state.lastIndex = start;

    final filled = <double>[];
    for (final v in state.cells) {
      if (v != null) filled.add(v);
    }
    final valid = filled.isNotEmpty && maxVol > 0 && minVol < 255;
    final avg = valid
        ? filled.reduce((a, b) => a + b) / filled.length
        : 0.0;
    return CellFrameResult(
      index: start,
      maxVol: maxVol,
      minVol: minVol,
      avgVol: avg,
      imbMv: valid ? 1000 * (maxVol - minVol) : 0,
      valid: valid,
    );
  }
}

/// DC-DC 一帧（0xD2）
class DcdcFrame {
  const DcdcFrame({
    required this.inputV,
    required this.outputV,
    required this.outputA,
    required this.outputW,
  });

  final double inputV;
  final double outputV;
  final double outputA;
  final double outputW;
}

class DcdcCodec {
  /// 长度不足 8 返回 null（官方返回空列表）。
  static DcdcFrame? parse(Uint8List f) {
    if (f.length < 8) return null;
    int u16(int o) => f[o] | (f[o + 1] << 8);
    final inputV = 0.01 * u16(0);
    final outputV = 0.1 * u16(2);
    final outputA = 0.1 * u16(4);
    return DcdcFrame(
      inputV: inputV,
      outputV: outputV,
      outputA: outputA,
      outputW: outputV * outputA,
    );
  }
}