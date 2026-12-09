import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import '../core/proto/opcodes.dart';
import '../core/theme.dart';
import '../core/ui.dart';

/// 安全带 CAN 采集实验（对齐官方 pages/seatbeltCanProbe + 11336D36）：
/// 监听 0xC0 CAN 帧 → 未系/已系打标（3s 稳定期）→ 候选位分析（可信度≥0.8）→ 复制报告。
class SeatbeltProbePage extends StatefulWidget {
  const SeatbeltProbePage({super.key});

  @override
  State<SeatbeltProbePage> createState() => _SeatbeltProbePageState();
}

class _SeatbeltProbePageState extends State<SeatbeltProbePage> {
  static const int _maxFrames = 2400;
  static const int _settleMs = 3000;
  static const int _maxCandidates = 20;

  _ProbeSession? _session;
  StreamSubscription? _rxSub;
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    ble.ble.connected.addListener(_onConn);
    _onConn();
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    ble.ble.connected.removeListener(_onConn);
    _rxSub?.cancel();
    super.dispose();
  }

  void _onConn() {
    if (!mounted) return;
    setState(() {});
  }

  void _handleCanFrame(({int type, Uint8List data}) f) {
    final s = _session;
    if (s == null || !s.listening) return;
    if (_addFrame(s, f.data) && mounted) {
      _refreshTimer ??= Timer(const Duration(milliseconds: 400), () {
        _refreshTimer = null;
        if (mounted) setState(() {});
      });
    }
  }

  // ---- 官方 decodeCanFrame ----
  _CanFrame? _decode(List<int> raw) {
    if (raw.length < 3) return null;
    final canId = (raw[0] << 8) | raw[1];
    return _CanFrame(
      canId: canId,
      canIdHex: '0x${canId.toRadixString(16).toUpperCase().padLeft(4, '0')}',
      data: raw.sublist(2),
      rawHex: _hex(raw),
    );
  }

  static String _hex(List<int> b) =>
      b.map((e) => e.toRadixString(16).toUpperCase().padLeft(2, '0')).join(' ');

  // ---- 官方 addFrame ----
  bool _addFrame(_ProbeSession t, List<int> raw) {
    final fr = _decode(raw);
    if (fr == null) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    final eligible = (t.stage == 'buckled' || t.stage == 'unbuckled') &&
        now >= t.settleUntil;
    final frame = _Frame(
      at: now,
      elapsedMs: max(0, now - t.startedAt),
      stage: t.stage,
      segmentNo: t.segmentNo,
      eligible: eligible,
      canIdHex: fr.canIdHex,
      data: fr.data,
      rawHex: fr.rawHex,
    );
    t.totalFrames += 1;
    t.frames.add(frame);
    if (t.frames.length > _maxFrames) t.frames.removeAt(0);
    if (t.stage == 'buckled' || t.stage == 'unbuckled') {
      final segKey =
          '${t.segmentNo}:${eligible ? 'stable' : 'transition'}:${fr.canIdHex}';
      final m = t.segmentSamples[segKey];
      if (m == null) {
        if (t.segOrder.length >= 1500) {
          final g = t.segOrder.removeAt(0);
          t.segmentSamples.remove(g);
        }
        t.segmentSamples[segKey] = (first: frame, last: frame);
        t.segOrder.add(segKey);
      } else {
        t.segmentSamples[segKey] = (first: m.first, last: frame);
      }
    }
    if (eligible) {
      fr.data.asMap().forEach((byteIndex, byte) {
        for (var bit = 0; bit < 8; bit++) {
          final key = '${fr.canIdHex}:$byteIndex:$bit';
          var r = t.bitStats[key];
          if (r == null) {
            if (t.bitStats.length >= 4096) return;
            r = _BitStat(
                canIdHex: fr.canIdHex,
                byteIndex: byteIndex,
                bit: bit,
                mask: 1 << bit);
            t.bitStats[key] = r;
          }
          final seg = t.activeSegmentStats[key] ?? (on: 0, total: 0);
          final on = (byte & r.mask) != 0;
          final cntKey =
              t.stage == 'buckled' ? 'buckledTotal' : 'unbuckledTotal';
          final onKey = t.stage == 'buckled' ? 'buckledOn' : 'unbuckledOn';
          r.buckledTotal =
              cntKey == 'buckledTotal' ? r.buckledTotal + 1 : r.buckledTotal;
          r.unbuckledTotal = cntKey == 'unbuckledTotal'
              ? r.unbuckledTotal + 1
              : r.unbuckledTotal;
          r.buckledOn =
              onKey == 'buckledOn' ? r.buckledOn + (on ? 1 : 0) : r.buckledOn;
          r.unbuckledOn = onKey == 'unbuckledOn'
              ? r.unbuckledOn + (on ? 1 : 0)
              : r.unbuckledOn;
          t.activeSegmentStats[key] =
              (on: seg.on + (on ? 1 : 0), total: seg.total + 1);
        }
      });
    }
    return true;
  }

  // ---- 官方 mark：切换阶段，3s 稳定期 ----
  void _mark(String stage, String label) {
    final t = _session;
    if (t == null || !t.listening) {
      _toast('请先开始采集');
      return;
    }
    _settleActive(t);
    final changed = t.stage != stage;
    t.stage = stage;
    if (changed) t.segmentNo += 1;
    t.settleUntil = DateTime.now().millisecondsSinceEpoch + _settleMs;
    t.activeSegmentStats = {};
    t.markers.add((
      at: DateTime.now().millisecondsSinceEpoch,
      stage: stage,
      label: label
    ));
    if (mounted) setState(() {});
    _toast('已标记：$label');
  }

  /// 官方 u()：当前段结算到 bitStats 的段统计
  void _settleActive(_ProbeSession t) {
    if (t.stage != 'buckled' && t.stage != 'unbuckled') return;
    final segKey =
        t.stage == 'buckled' ? 'buckledSegments' : 'unbuckledSegments';
    t.activeSegmentStats.forEach((key, v) {
      final r = t.bitStats[key];
      if (r == null) return;
      final segMap = r.segments[segKey];
      final st = v.total >= 2
          ? (v.on / v.total >= 0.9
              ? 'on'
              : v.on / v.total <= 0.1
                  ? 'off'
                  : 'unstable')
          : '';
      if (st.isNotEmpty && segMap != null) segMap[st] = (segMap[st] ?? 0) + 1;
    });
    t.activeSegmentStats = {};
  }

  void _start() {
    if (!ble.ble.isConnected) {
      _toast('请先连接蓝牙模块');
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    setState(() {
      _session = _ProbeSession(now);
      _rxSub ??= ble.ble.rxFrames.listen((f) {
        if (f.type == Op.custom) _handleCanFrame(f);
      });
    });
    _toast('已开始监听，请按步骤标记状态');
  }

  void _stop() {
    final t = _session;
    if (t == null || !t.listening) return;
    _settleActive(t);
    if (t.bitStats.isNotEmpty) {
      t.bitStatsSnapshot = t.bitStats;
      t.bitStats = {};
    }
    t.listening = false;
    t.markers.add((
      at: DateTime.now().millisecondsSinceEpoch,
      stage: t.stage,
      label: '停止采集'
    ));
    if (mounted) setState(() {});
    _toast('采集已停止，可以复制报告');
  }

  void _copyReport() {
    final t = _session;
    if (t == null) return;
    if (t.listening) _stop();
    final report = _formatReport(t);
    Clipboard.setData(ClipboardData(text: report));
    _toast('报告已复制到剪贴板');
  }

  // ---- 官方 rankCandidates + formatReport（精简保留核心字段）----
  List<_Candidate> _rankCandidates(_ProbeSession t) {
    final src = t.bitStatsSnapshot ?? t.bitStats;
    final out = <_Candidate>[];
    src.forEach((key, r0) {
      final r = _BitStat.clone(r0);
      if (t.stage == 'buckled' || t.stage == 'unbuckled') {
        final s = _segLabel(t.activeSegmentStats[key]);
        if (s.isNotEmpty) {
          final segMap = r.segments[
              t.stage == 'buckled' ? 'buckledSegments' : 'unbuckledSegments'];
          if (segMap != null) segMap[s] = (segMap[s] ?? 0) + 1;
        }
      }
      if (r.buckledTotal < 2 || r.unbuckledTotal < 2) return;
      if (_segCount(r.segments['buckledSegments']) < 2) return;
      if (_segCount(r.segments['unbuckledSegments']) < 2) return;
      final buckledRate =
          r.buckledTotal == 0 ? 0.0 : r.buckledOn / r.buckledTotal;
      final unbuckledRate =
          r.unbuckledTotal == 0 ? 0.0 : r.unbuckledOn / r.unbuckledTotal;
      final dir = buckledRate > unbuckledRate;
      final segMatch = dir
          ? (r.segments['buckledSegments']?['on'] ?? 0) +
              (r.segments['unbuckledSegments']?['off'] ?? 0)
          : (r.segments['buckledSegments']?['off'] ?? 0) +
              (r.segments['unbuckledSegments']?['on'] ?? 0);
      final segTotal = _segCount(r.segments['buckledSegments']) +
          _segCount(r.segments['unbuckledSegments']);
      final frameScore = (buckledRate - unbuckledRate).abs().toDouble();
      final segmentScore = segTotal == 0 ? 0.0 : segMatch / segTotal;
      final score = min(frameScore, segmentScore);
      if (score < 0.8) return;
      out.add(_Candidate(
        canIdHex: r.canIdHex,
        byteIndex: r.byteIndex,
        mask: r.mask,
        direction: dir ? '系上=1' : '未系=1',
        score: score,
        buckledTotal: r.buckledTotal,
        unbuckledTotal: r.unbuckledTotal,
        buckledSegmentTotal: _segCount(r.segments['buckledSegments']),
        unbuckledSegmentTotal: _segCount(r.segments['unbuckledSegments']),
      ));
    });
    out.sort((a, b) {
      final c = b.score.compareTo(a.score);
      if (c != 0) return c;
      return min(b.buckledTotal, b.unbuckledTotal)
          .compareTo(min(a.buckledTotal, a.unbuckledTotal));
    });
    return out.take(_maxCandidates).toList();
  }

  static String _segLabel(({int on, int total})? v) {
    if (v == null || v.total < 2) return '';
    final r = v.on / v.total;
    return r >= 0.9
        ? 'on'
        : r <= 0.1
            ? 'off'
            : 'unstable';
  }

  static int _segCount(Map<String, int>? m) =>
      (m?['on'] ?? 0) + (m?['off'] ?? 0) + (m?['unstable'] ?? 0);

  String _formatReport(_ProbeSession t) {
    final cands = _rankCandidates(t);
    final candIds = cands.map((e) => e.canIdHex).toSet();
    final buf = <String>[
      '安全带 CAN 采集实验报告',
      '生成时间: ${DateTime.now().toIso8601String()}',
      '设备: HW $_hwVer / $_deviceId',
      '总帧数: ${t.totalFrames}',
      '内存保留原始帧: ${t.frames.length} / 丢弃早期原始帧: ${max(0, t.totalFrames - t.frames.length)}',
      '阶段标记: ${t.markers.length}',
      '',
      '候选位（仅供分析，未经过真车反例验证）',
    ];
    if (cands.isEmpty) {
      buf.add('暂无稳定候选，请至少各保持已系/未系状态并重复多轮');
    } else {
      cands.asMap().forEach((i, e) {
        buf.add(
            '${i + 1}. ${e.canIdHex} data[${e.byteIndex}] mask=0x${e.mask.toRadixString(16).toUpperCase()} ${e.direction} score=${e.score.toStringAsFixed(3)} 帧=${e.buckledTotal}/${e.unbuckledTotal} 稳定段=${e.buckledSegmentTotal}/${e.unbuckledSegmentTotal}');
      });
    }
    buf.add('');
    buf.add('阶段标记');
    for (final m in t.markers) {
      buf.add(
          '[${((m.at - t.startedAt) / 1000).toStringAsFixed(3)}s] ${m.label}');
    }
    buf.add('');
    buf.add('候选相关原始帧（各轮过渡期/稳定期按 CAN ID 保留首尾样本，最多 1200 条）');
    final frames = <_Frame>[];
    final seen = <String>{};
    for (final sm in t.segmentSamples.values) {
      if (candIds.isNotEmpty && !candIds.contains(sm.first.canIdHex)) continue;
      for (final e in [sm.first, sm.last]) {
        final k = '${e.at}:${e.segmentNo}:${e.rawHex}';
        if (!seen.contains(k)) {
          seen.add(k);
          frames.add(e);
        }
      }
    }
    frames.sort((a, b) => a.at.compareTo(b.at));
    var sample = frames;
    if (sample.length > 1200) {
      final step = sample.length / 1200;
      sample = [for (var i = 0; i < 1200; i++) sample[(i * step).floor()]];
    }
    for (final e in sample) {
      buf.add(
          '[${(e.elapsedMs / 1000).toStringAsFixed(3)}s][$e.stage][${e.eligible ? '稳定' : '过渡'}] ${e.canIdHex} data=${_hex(e.data)} raw=${e.rawHex}');
    }
    return buf.join('\n');
  }

  // 设备行：硬件号（configBytes[0]）与设备 ID（uid 前 12 字节 hex）
  String get _hwVer {
    final cfg = ble.ble.configBytes;
    return cfg == null || cfg.isEmpty ? '0' : '${cfg[0]}';
  }

  String get _deviceId {
    final u = ble.ble.uid;
    if (u == null || u.isEmpty) return '未知';
    final b = u.take(12).map((e) => e.toRadixString(16).padLeft(2, '0'));
    return b.join();
  }

  void _toast(String msg) {
    R1Toast.show(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    final t = _session;
    final stageText = t == null || !t.listening
        ? '等待开始'
        : t.stage == 'baseline'
            ? '基线采集'
            : t.stage == 'buckled'
                ? '已系 · 采集中'
                : t.stage == 'unbuckled'
                    ? '未系 · 采集中'
                    : '等待开始';
    return Scaffold(
      backgroundColor: R1Theme.bg,
      appBar: AppBar(
        backgroundColor: R1Theme.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text('安全带采集实验',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                            stageText == '等待开始'
                                ? Icons.bluetooth_disabled
                                : t!.listening
                                    ? Icons.record_voice_over
                                    : Icons.check_circle,
                            color: t == null || !t.listening
                                ? Colors.grey
                                : t.listening
                                    ? Colors.redAccent
                                    : Colors.green),
                        const SizedBox(width: 8),
                        Text(stageText,
                            style: const TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w600)),
                        const Spacer(),
                        Text(
                            '帧 ${t?.totalFrames ?? 0} · 标记 ${t?.markers.length ?? 0}',
                            style: const TextStyle(
                                fontSize: 12, color: Colors.grey)),
                      ],
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '步骤：开始采集 → 保持安全带未系 5 秒并点"未系" → 系上安全带 5 秒并点"已系" → 重复 2-3 轮 → 停止后复制报告。',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: t == null || !t.listening ? _start : null,
                    icon: const Icon(Icons.play_arrow, size: 18),
                    label: Text(t == null || !t.listening ? '开始采集' : '采集中…'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: t != null && t.listening ? _stop : null,
                    icon: const Icon(Icons.stop, size: 18),
                    label: const Text('停止'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: FilledButton.tonal(
                    onPressed: t != null && t.listening
                        ? () => _mark('unbuckled', '主驾安全带未系')
                        : null,
                    child: const Text('标记未系'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.tonal(
                    onPressed: t != null && t.listening
                        ? () => _mark('buckled', '主驾安全带已系')
                        : null,
                    child: const Text('标记已系'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: t == null || t.totalFrames == 0 ? null : _copyReport,
              icon: const Icon(Icons.copy_all_outlined, size: 18),
              label: const Text('复制报告'),
            ),
            const SizedBox(height: 12),
            if (t != null) _candidatesCard(t),
            if (t != null && t.frames.isNotEmpty) _latestFramesCard(t),
          ],
        ),
      ),
    );
  }

  Widget _candidatesCard(_ProbeSession t) {
    final cands = _rankCandidates(t);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('候选位分析',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            if (cands.isEmpty)
              const Text('暂无稳定候选，请至少各保持已系/未系状态并重复多轮',
                  style: TextStyle(fontSize: 12, color: Colors.grey))
            else
              for (final c in cands.take(6))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(
                    '${c.canIdHex} data[${c.byteIndex}] bit${c.mask.bitLength - 1} ${c.direction} score=${c.score.toStringAsFixed(2)}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
          ],
        ),
      ),
    );
  }

  Widget _latestFramesCard(_ProbeSession t) {
    final frames = t.frames.reversed.take(5).toList().reversed.toList();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('最近帧',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            for (final f in frames)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 1),
                child: Text(
                  '[${f.stage}] ${f.canIdHex} ${_hex(f.data)}${f.eligible ? ' ✓' : ''}',
                  style: const TextStyle(fontSize: 11, color: Colors.grey),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ---- 数据结构（对齐官方 session）----
class _ProbeSession {
  final int startedAt;
  bool listening = true;
  String stage = 'baseline';
  int segmentNo = 0;
  int settleUntil = 0;
  int totalFrames = 0;
  Map<String, _BitStat> bitStats = {};
  Map<String, _BitStat>? bitStatsSnapshot;
  Map<String, ({int on, int total})> activeSegmentStats = {};
  Map<String, ({_Frame first, _Frame last})> segmentSamples = {};
  final List<String> segOrder = [];
  final List<_Frame> frames = [];
  final List<({int at, String stage, String label})> markers = [];

  _ProbeSession(this.startedAt) {
    markers.add((at: startedAt, stage: 'baseline', label: '开始采集'));
  }
}

class _CanFrame {
  final int canId;
  final String canIdHex;
  final List<int> data;
  final String rawHex;
  _CanFrame({
    required this.canId,
    required this.canIdHex,
    required this.data,
    required this.rawHex,
  });
}

class _Frame {
  final int at;
  final int elapsedMs;
  final String stage;
  final int segmentNo;
  final bool eligible;
  final String canIdHex;
  final List<int> data;
  final String rawHex;
  _Frame({
    required this.at,
    required this.elapsedMs,
    required this.stage,
    required this.segmentNo,
    required this.eligible,
    required this.canIdHex,
    required this.data,
    required this.rawHex,
  });
}

class _BitStat {
  final String canIdHex;
  final int byteIndex;
  final int bit;
  final int mask;
  int buckledOn = 0;
  int buckledTotal = 0;
  int unbuckledOn = 0;
  int unbuckledTotal = 0;
  final Map<String, Map<String, int>> segments = {
    'buckledSegments': {'on': 0, 'off': 0, 'unstable': 0},
    'unbuckledSegments': {'on': 0, 'off': 0, 'unstable': 0},
  };

  _BitStat({
    required this.canIdHex,
    required this.byteIndex,
    required this.bit,
    required this.mask,
  });

  static _BitStat clone(_BitStat o) {
    final n = _BitStat(
        canIdHex: o.canIdHex, byteIndex: o.byteIndex, bit: o.bit, mask: o.mask)
      ..buckledOn = o.buckledOn
      ..buckledTotal = o.buckledTotal
      ..unbuckledOn = o.unbuckledOn
      ..unbuckledTotal = o.unbuckledTotal;
    n.segments['buckledSegments']!['on'] =
        o.segments['buckledSegments']!['on']!;
    n.segments['buckledSegments']!['off'] =
        o.segments['buckledSegments']!['off']!;
    n.segments['buckledSegments']!['unstable'] =
        o.segments['buckledSegments']!['unstable']!;
    n.segments['unbuckledSegments']!['on'] =
        o.segments['unbuckledSegments']!['on']!;
    n.segments['unbuckledSegments']!['off'] =
        o.segments['unbuckledSegments']!['off']!;
    n.segments['unbuckledSegments']!['unstable'] =
        o.segments['unbuckledSegments']!['unstable']!;
    return n;
  }
}

class _Candidate {
  final String canIdHex;
  final int byteIndex;
  final int mask;
  final String direction;
  final double score;
  final int buckledTotal;
  final int unbuckledTotal;
  final int buckledSegmentTotal;
  final int unbuckledSegmentTotal;
  _Candidate({
    required this.canIdHex,
    required this.byteIndex,
    required this.mask,
    required this.direction,
    required this.score,
    required this.buckledTotal,
    required this.unbuckledTotal,
    required this.buckledSegmentTotal,
    required this.unbuckledSegmentTotal,
  });
}
