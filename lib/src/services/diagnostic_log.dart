import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Session diagnostics (dictation, model loading, extraction) shown in the
/// on-screen console, so a user can see which step is running or stuck.
class DiagnosticLog {
  final _controller = StreamController<String>.broadcast();
  final List<String> _lines = [];

  List<String> get lines => List.unmodifiable(_lines);
  Stream<String> get stream => _controller.stream;

  void add(String tag, String message) {
    debugPrint('[$tag] $message');
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final line =
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}  $message';
    _lines.add(line);
    if (_lines.length > 300) _lines.removeAt(0);
    _controller.add(line);
  }

  void dispose() => _controller.close();
}

final diagnosticLogProvider = Provider<DiagnosticLog>((ref) {
  final log = DiagnosticLog();
  ref.onDispose(log.dispose);
  return log;
});
