import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../services/llm_service.dart';
import '../../services/model_store.dart';
import '../../runtime/providers.dart';

class ModelScreen extends ConsumerStatefulWidget {
  const ModelScreen({super.key});
  @override
  ConsumerState<ModelScreen> createState() => _ModelScreenState();
}

class _ModelScreenState extends ConsumerState<ModelScreen> {
  final url = TextEditingController(), hash = TextEditingController();
  bool busy = false;
  String? message;
  int _received = 0;
  int? _total;
  bool _verifying = false;
  final _clock = Stopwatch();
  DateTime _lastPaint = DateTime(0);

  void _onProgress(int received, int? total, bool verifying) {
    _received = received;
    _total = total;
    _verifying = verifying;
    final now = DateTime.now();
    // Repaint at most ~5 times a second; chunks arrive far more often.
    if (verifying || now.difference(_lastPaint).inMilliseconds >= 200) {
      _lastPaint = now;
      if (mounted) setState(() {});
    }
  }

  String _progressLabel() {
    String mb(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(0);
    if (_verifying) return 'Verifying the model (SHA-256)…';
    if (_received == 0) return 'Connecting…';
    final seconds = _clock.elapsedMilliseconds / 1000;
    final speed = seconds > 0 ? _received / seconds / (1024 * 1024) : 0.0;
    final total = _total;
    final done = total == null
        ? '${mb(_received)} MB'
        : '${mb(_received)} of ${mb(total)} MB '
              '(${(100 * _received / total).toStringAsFixed(0)}%)';
    return '$done · ${speed.toStringAsFixed(1)} MB/s';
  }

  late final Future<ModelStore> store = LlmService.modelStore();
  @override
  void initState() {
    super.initState();
    final config = ref.read(workspaceProvider).workspace!.package.model;
    url.text = config?['url'] as String? ?? '';
    hash.text = config?['sha256'] as String? ?? '';
  }

  @override
  void dispose() {
    url.dispose();
    hash.dispose();
    super.dispose();
  }

  Future<void> install(bool local) async {
    setState(() {
      busy = true;
      message = null;
      _received = 0;
      _total = null;
      _verifying = false;
    });
    _clock
      ..reset()
      ..start();
    try {
      final modelStore = await store;
      if (local) {
        final file = await openFile();
        if (file == null) return;
        await modelStore.importFile(
          File(file.path),
          hash.text,
          onProgress: _onProgress,
        );
      } else {
        await modelStore.download(
          Uri.parse(url.text.trim()),
          hash.text,
          onProgress: _onProgress,
        );
      }
      if (mounted) {
        setState(
          () => message =
              'Model verified and installed. Local extraction is ready.',
        );
      }
    } catch (e) {
      if (mounted) setState(() => message = 'Installation failed: $e');
    } finally {
      _clock.stop();
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final configuredHash = ref
        .watch(workspaceProvider)
        .workspace!
        .package
        .model?['sha256'];
    return Scaffold(
      appBar: AppBar(title: const Text('Local AI model')),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          const Text(
            'Install a GGUF model independently of the app. Get its SHA-256 from your trusted model publisher or administrator. Extraction works locally after installation.',
          ),
          const SizedBox(height: 16),
          TextField(
            controller: hash,
            readOnly: configuredHash != null || busy,
            decoration: const InputDecoration(labelText: 'Expected SHA-256'),
          ),
          TextField(
            controller: url,
            enabled: !busy,
            decoration: const InputDecoration(
              labelText: 'Direct HTTPS download URL',
            ),
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: busy ? null : () => install(false),
            child: const Text('Download & verify'),
          ),
          OutlinedButton(
            onPressed: busy ? null : () => install(true),
            child: const Text('Import local GGUF'),
          ),
          if (busy) ...[
            const SizedBox(height: 16),
            LinearProgressIndicator(
              // Determinate while bytes arrive with a known size;
              // indeterminate while connecting or verifying.
              value: !_verifying && _total != null && _received > 0
                  ? (_received / _total!).clamp(0.0, 1.0)
                  : null,
              minHeight: 8,
              borderRadius: BorderRadius.circular(4),
            ),
            const SizedBox(height: 8),
            Text(_progressLabel()),
          ],
          if (message != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(message!)),
        ],
      ),
    );
  }
}
