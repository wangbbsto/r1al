/// 电芯电压帧（0xD1）与 DC-DC 帧（0xD2）
///
/// 严格照官方 `services/batteryParser.js` 的 `parseCellFrame` / `parseDcdc`：
///
/// 电芯帧（0xD1）：
///   0     u8  : 起始序号（0/3/6/9…，本帧第 1 串的编号 = 该值 + 1）
///   2..3  u16 : 第 1 串电压，0.1mV（×1e-4 V）
///   4..5  u16 : 第 2 串
///   6..7  u16 : 第 3 串
/// 一帧只带 3 串，12 串需要 4 帧；官方在页面里累积成一整组再渲染。
///
/// DC-DC 帧（0xD2）：
///   0..1  u16 : 输入电压 0.01V
///   2..3  u16 : 输出电压 0.1V
///   4..5  u16 : 输出电流 0.1A
///   输出功率 = 输出电压 × 输出电流（整数 W）
library;

import 'dart:typed_data';

/// 电芯累积状态：多帧拼成一组 12 串。
class CellState {
  CellState({this.slots = 12})
      : cells = List<double?>.filled(slots, null),
        maxVol = 0,
        minVol = 255,
        lastIndex = -1;

  final int slots;
  final List<double?> cells;
  double maxVol;
  double minVol;
  int lastIndex;

  /// 是否已收满一组（渲染用）
  bool get complete => cells.every((c) => c != null);

  void reset() {
    for (var i = 0; i < cells.length; i++) {
      cells[i] = null;
    }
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

  static CellState createState({int slots = 12}) => CellState(slots: slots);

  /// 解析一帧电芯电压并写入 [state]；长度不足返回 null。
  static CellFrameResult? parse(Uint8List f, CellState state) {
    if (f.length < 4) return null;
    final start = cellsPerFrame * f[0];
    var maxVol = state.maxVol;
    var minVol = state.minVol == 0 ? 255.0 : state.minVol;

    for (var b = 0; b < cellsPerFrame * 2; b += 2) {
      final at = b + 4;
      if (f.length < at) continue; // 官方 `u(t, b+4)`：len >= b+4 才算够
      final slot = start + b ~/ 2 + 1;
      final raw = f[b + 2] | (f[b + 3] << 8);
      final v = 1e-4 * raw;
      if (v <= 0) continue;
      if (v > maxVol) maxVol = v;
      if (v < minVol) minVol = v;
      if (slot - 1 >= 0 && slot - 1 < state.cells.length) {
        state.cells[slot - 1] = v;
      }
    }
    state.maxVol = maxVol;
    state.minVol = minVol;
    state.lastIndex = start;

    final filled = state.cells.whereType<double>().toList();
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