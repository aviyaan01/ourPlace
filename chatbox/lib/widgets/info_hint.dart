import 'package:flutter/material.dart';

/// A small tap-for-info icon. Keeps rows short; the explanation is one tap away.
class InfoHint extends StatelessWidget {
  final String message;
  const InfoHint(this.message, {super.key});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: message,
      triggerMode: TooltipTriggerMode.tap,
      showDuration: const Duration(seconds: 4),
      child: const Padding(
        padding: EdgeInsets.all(8),
        child: Icon(Icons.info_outline_rounded, size: 18, color: Colors.white38),
      ),
    );
  }
}
