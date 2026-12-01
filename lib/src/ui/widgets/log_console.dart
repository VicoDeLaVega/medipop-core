import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/diagnostic_log.dart';

/// Small scrolling console with the session diagnostics (microphones,
/// recognizer status, model loading, extraction progress, errors), newest
/// line at the bottom.
class LogConsole extends StatefulWidget {
  const LogConsole({super.key, required this.log, this.height = 140});

  final DiagnosticLog log;
  final double height;

  @override
  State<LogConsole> createState() => _LogConsoleState();
}

class _LogConsoleState extends State<LogConsole> {
  late final List<String> _lines = [...widget.log.lines];
  final _scroll = ScrollController();
  StreamSubscription<String>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = widget.log.stream.listen((line) {
      if (!mounted) return;
      setState(() => _lines.add(line));
      _scrollToEnd();
    });
    _scrollToEnd();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      height: widget.height,
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(8),
      ),
      child: _lines.isEmpty
          ? const Text(
              'Log — tap the mic to start.',
              style: TextStyle(
                color: Color(0xFF8A8A8A),
                fontFamily: 'monospace',
                fontSize: 12,
              ),
            )
          : ListView.builder(
              controller: _scroll,
              itemCount: _lines.length,
              itemBuilder: (_, i) => Text(
                _lines[i],
                style: const TextStyle(
                  color: Color(0xFFB5E3B5),
                  fontFamily: 'monospace',
                  fontSize: 12,
                ),
              ),
            ),
    );
  }
}
