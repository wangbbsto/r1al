/// TSL 0x55 0x7F 帧协议编解码（纯 Dart，双端共用）
///
/// 帧格式：55 7F <type> <lenHi> <lenLo> <data...> <checksum>
/// 校验和 = 从 type 起累加全部字节（含 data）& 0xFF
library;

import 'dart:typed_data';

class TslFrame {
  static const int frameHead1 = 0x55;
  static const int frameHead2 = 0x7F;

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
  static ({int type, Uint8List data, int consumed})? tryParse(
      Uint8List buf) {
    if (buf.length < 5) return null; // 至少 55 7F type lenHi lenLo
    if (buf[0] != frameHead1 || buf[1] != frameHead2) return null;
    final type = buf[2];
    final len = (buf[3] << 8) | buf[4];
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

  /// 按 MTU 分包（含帧头 5 字节 + 校验 1 字节），返回分包序列。
  static List<Uint8List> split(Uint8List frame, int mtu) {
    final seg = mtu > 244 ? 244 : mtu;
    final out = <Uint8List>[];
    for (var i = 0; i < frame.length; i += seg) {
      final end = (i + seg < frame.length) ? i + seg : frame.length;
      out.add(Uint8List.sublistView(frame, i, end));
    }
    return out;
  }
}

/// 组包器：累积分包字节流，返回完整帧列表。
class FrameAccumulator {
  Uint8List _buf = Uint8List(0);

  List<({int type, Uint8List data})> push(Uint8List chunk) {
    final merged = Uint8List(_buf.length + chunk.length)
      ..setAll(0, _buf)
      ..setAll(_buf.length, chunk);
    final frames = <({int type, Uint8List data})>[];
    var offset = 0;
    while (true) {
      final view = Uint8List.sublistView(merged, offset);
      final r = TslFrame.tryParse(view);
      if (r == null) break;
      frames.add((type: r.type, data: r.data));
      offset += r.consumed;
    }
    // 保留残余
    _buf = Uint8List.sublistView(merged, offset);
    return frames;
  }
}

class FrameChecksumError implements Exception {
  final String message;
  FrameChecksumError(this.message);
  @override
  String toString() => 'FrameChecksumError: $message';
}
