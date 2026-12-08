import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme.dart';
import '../../core/ui.dart';

/// 激活设备弹窗（V1 信息卡）：标题 + 状态标签、UID 分区。
/// 对齐小程序：不再手填激活码，统一用 UID 计算。
Future<String?> showActivationDialog(
  BuildContext context, {
  required String uidHex,
}) {
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _ActivationDialog(uidHex: uidHex),
  );
}

class _ActivationDialog extends StatefulWidget {
  const _ActivationDialog({required this.uidHex});

  final String uidHex;

  @override
  State<_ActivationDialog> createState() => _ActivationDialogState();
}

class _ActivationDialogState extends State<_ActivationDialog> {
  /// UID 每 4 个字符分组，前 4 组一行，其余换行，避免一行过长被截断。
  String get _uidPretty {
    final clean = widget.uidHex.replaceAll(' ', '').toUpperCase();
    final groups = <String>[];
    for (var i = 0; i < clean.length; i += 4) {
      groups
          .add(clean.substring(i, i + 4 > clean.length ? clean.length : i + 4));
    }
    if (groups.length <= 4) return groups.join(' ');
    return '${groups.take(4).join(' ')}\n${groups.skip(4).join(' ')}';
  }

  Future<void> _copyUid() async {
    await Clipboard.setData(ClipboardData(text: widget.uidHex));
    if (mounted) R1Toast.show(context, 'UID 已复制');
  }

  void _submit() {
    Navigator.pop(context, '');
  }

  @override
  Widget build(BuildContext context) {
    final dark = R1Theme.isDark;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
      backgroundColor: Colors.transparent,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Material(
          color: R1Theme.card,
          borderRadius: BorderRadius.circular(20),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Text(
                        '激活设备',
                        style: TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w800,
                          color: R1Theme.main,
                          height: 1.25,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: R1Theme.warn.withValues(alpha: 0.12),
                        border: Border.all(
                          color: R1Theme.warn.withValues(alpha: 0.5),
                        ),
                        borderRadius: BorderRadius.circular(3),
                      ),
                      child: Text(
                        '手动激活',
                        style: TextStyle(
                          fontSize: 10,
                          color: R1Theme.warn,
                          height: 1.3,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
                  decoration: BoxDecoration(
                    color: R1Theme.cardSoft,
                    border: Border.all(color: R1Theme.line),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '设备 UID',
                              style: TextStyle(
                                fontSize: 10.5,
                                color: R1Theme.sub,
                                letterSpacing: 0.4,
                              ),
                            ),
                          ),
                          InkWell(
                            onTap: _copyUid,
                            borderRadius: BorderRadius.circular(4),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 4, vertical: 2),
                              child: Text(
                                '复制',
                                style: TextStyle(
                                    fontSize: 10.5, color: R1Theme.pri),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _uidPretty,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.65,
                          letterSpacing: 1.0,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: R1Theme.main,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  children: [
                    Expanded(
                      flex: 38,
                      child: SizedBox(
                        height: 46,
                        child: OutlinedButton(
                          onPressed: () => Navigator.pop(context),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: R1Theme.sub,
                            side: BorderSide(color: R1Theme.line),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: const Text('取消'),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 62,
                      child: SizedBox(
                        height: 46,
                        child: FilledButton(
                          onPressed: _submit,
                          style: FilledButton.styleFrom(
                            backgroundColor: R1Theme.pri,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: const Text('激活'),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
