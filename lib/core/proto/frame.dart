/// TSL 0x55 0x7F 帧协议编解码（纯 Dart，双端共用）
///
/// 帧格式：55 7F <type> <lenHi> <lenLo> <data...> <checksum>
/// 校验和 = 从 type 起累加（type + lenHi + lenLo + data）& 0xFF
/// 依据：官方 `2F5BDAB4…js` 的 `k(type, payload)` 与 packet 状态机。
library;

import 'dart:typed_data';

class TslFrame {
  static const int frameHead1 = 0x55;
  static const int frameHead2 = 0x7F;

  /// 官方 `w = 4096`：单帧 payload 上限
  static const int maxPayload = 4096;

  /// 编码一帧业务帧。
  /// [type] opcode（0xA0~0xF0），[data] 负载字节。
  static Uint8List encode(int type, List<int> data) {
    final out = <int>[frameHead1, frameHead2, type & 0xFF];
    final len = data.length;
    out.add((len >> 8) & 0xFF);
    out.add(len & 0xFF);
    out.addAll(data);
    // checksum：从 type 起累加 & 0xFF
    var sum = 0;
    for (var i = 2; i < out.length; i++) {
      sum = (sum + out[i]) & 0xFF;
    }
    out.add(sum);
    return Uint8List.fromList(out);
  }

  /// 尝试从缓冲中解析一帧。返回 (type, data, 消耗字节数)。
  /// 不完整返回 null（继续攒包），校验失败抛 [FrameChecksumError]。
  static ({int type, Uint8List data, int consumed})? tryParse(Uint8List buf) {
    if (buf.length < 5) return null; // 至少 55 7F type lenHi lenLo
    if (buf[0] != frameHead1 || buf[1] != frameHead2) return null;
    final type = buf[2];
    final len = (buf[3] << 8) | buf[4];
    if (len > maxPayload) return null; // 非法长度：交给上层重同步
    final total = 5 + len + 1; // +checksum
    if (buf.length < total) return null; // 未完包
    // 校验
    var sum = 0;
    for (var i = 2; i < total - 1; i++) {
      sum = (sum + buf[i]) & 0xFF;
    }
    if (sum != buf[total - 1]) {
      throw FrameChecksumError('校验失败: 计算 0x${sum.toRadixString(16)} '
          '收到 0x${buf[total - 1].toRadixString(16)}');
    }
    return (
      type: type,
      data: Uint8List.sublistView(buf, 5, 5 + len),
      consumed: total,
    );
  }

  /// 按分包负载大小切分（含帧头 5 字节 + 校验 1 字节）。
  /// [chunk] 必须是「协商 MTU - 3」（BLE 单次写上限），调用方负责传入。
  static List<Uint8List> split(Uint8List frame, int chunk) {
    final seg = chunk < 20 ? 20 : (chunk > 244 ? 244 : chunk);
    final out = <Uint8List>[];
    for (var i = 0; i < frame.length; i += seg) {
      final end = (i + seg < frame.length) ? i + seg : frame.length;
      out.add(Uint8List.sublistView(frame, i, end));
    }
    return out;
  }
}

/// 组包器：累积分包字节流，返回完整帧列表。
///
/// ⚠️ 必须支持「脏字节重同步」：调试通道（0xC0）与部分固件会回非 55 7F 的
/// 裸数据帧，若一次解析失败就原地卡住，后续所有合法帧都会解析不出来。
/// 官方做法是 500ms 空闲复位状态机；这里改为逐字节滑动窗口，效果更稳。
class FrameAccumulator {
  Uint8List _buf = Uint8List(0);

  /// 最近一次收到字节的时间：用于「残帧超时清理」。
  ///
  /// 大帧（0xAB/0xA3/0xBA 的 256B 配置）要 14 个连续 notify 才收得全。
  /// 中途如果被别的应答插进来，长度字段会把那段字节当成 payload 吞掉，
  /// 校验失败后残帧留在缓冲里，**继续吞掉后面进来的 0xD0 电池帧**。
  /// 之前只有重连才 `reset()`，所以一次读配置就可能让首页电池永久卡住。
  DateTime _lastPushAt = DateTime.now();

  /// 缓冲非空且超过 [idleMs] 没有新字节 → 判定残帧，直接丢弃。
  /// 首页心跳周期调用，不需要额外的定时器。
  void pruneIfIdle({int idleMs = 2000}) {
    if (_buf.isEmpty) return;
    if (DateTime.now().difference(_lastPushAt).inMilliseconds < idleMs) return;
    _buf = Uint8List(0);
  }

  /// 缓冲里是否压着半截帧（调试用）
  bool get hasPartial => _buf.isNotEmpty;

  /// 缓冲上限：正常帧最长 5+4096+1，超出说明是垃圾流，直接截断
  static const int _maxBuf = 4200;

  List<({int type, Uint8List data})> push(Uint8List chunk) {
    // 自洁：上一次 push 距今超过 2s 说明上一帧是半截，先丢掉再拼。
    // 2000ms 是给「0xB0 每 1.5s 推一次」留的安全边距（1500ms 会误清合法帧）。
    pruneIfIdle();
    _lastPushAt = DateTime.now();
    final merged = Uint8List(_buf.length + chunk.length)
      ..setAll(0, _buf)
      ..setAll(_buf.length, chunk);

    final frames = <({int type, Uint8List data})>[];
    var offset = 0;

    while (offset < merged.length) {
      // 1) 对齐帧头：不是 55 7F 的字节直接丢弃
      if (merged[offset] != TslFrame.frameHead1) {
        offset += 1;
        continue;
      }
      if (offset + 1 < merged.length &&
          merged[offset + 1] != TslFrame.frameHead2) {
        offset += 1;
        continue;
      }
      // 2) 长度字段非法（>4096）也视为伪帧头
      if (offset + 4 < merged.length) {
        final len = (merged[offset + 3] << 8) | merged[offset + 4];
        if (len > TslFrame.maxPayload) {
          offset += 1;
          continue;
        }
      }
      final view = Uint8List.sublistView(merged, offset);
      ({int type, Uint8List data, int consumed})? r;
      try {
        r = TslFrame.tryParse(view);
      } on FrameChecksumError {
        // 校验失败：大概率是伪帧头，跳过这 1 字节继续找
        offset += 1;
        continue;
      }
      if (r == null) {
        // 帧头对齐了但包未收齐 → 保留尾巴等下一批
        break;
      }
      frames.add((type: r.type, data: r.data));
      offset += r.consumed;
    }

    var rest = Uint8List.sublistView(merged, offset);
    if (rest.length > _maxBuf) {
      // 垃圾流兜底：只保留尾部，避免无限增长
      rest = Uint8List.sublistView(rest, rest.length - 8);
    }
    _buf = Uint8List.fromList(rest);
    return frames;
  }

  /// 清空（重连时调用）
  void reset() => _buf = Uint8List(0);
}

class FrameChecksumError implements Exception {
  final String message;
  FrameChecksumError(this.message);
  @override
  String toString() => 'FrameChecksumError: $message';
}
