import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:llamadart/llamadart.dart';
import 'package:path_provider/path_provider.dart';
import 'dart:io';
import 'diagnostic_log.dart';
import 'model_store.dart';
import '../runtime/providers.dart';

/// Removes `<think>…</think>` blocks (or an unterminated one) that some
/// reasoning models still emit, so braces inside them never reach JSON parsing.
String stripReasoning(String text) => text
    .replaceAll(RegExp(r'<think>[\s\S]*?</think>'), '')
    .replaceAll(RegExp(r'<think>[\s\S]*$'), '')
    .trim();

class LlmService {
  LlmService({this.expectedHash, this.modelName, DiagnosticLog? log})
    : _diagnostics = log;
  final String? expectedHash;

  /// Display name from the package's model pin, used for model-specific
  /// switches such as Qwen3's `/no_think`.
  final String? modelName;
  final DiagnosticLog? _diagnostics;
  void _log(String message) => _diagnostics?.add('LlmService', message);
  LlamaEngine? _engine;
  String? _loadedPath;
  static Future<ModelStore> modelStore() async {
    final dir = await getApplicationSupportDirectory();
    return ModelStore(Directory('${dir.path}/models'));
  }

  Future<String> complete(String prompt) async {
    final clock = Stopwatch()..start();
    String secs() =>
        '${(clock.elapsedMilliseconds / 1000).toStringAsFixed(1)} s';

    _log('Checking the model file…');
    var nextVerifyReport = 0;
    final path = await (await modelStore()).activePath(
      expectedHash: expectedHash,
      onVerifyProgress: (done, total) {
        if (done < nextVerifyReport && done < total) return;
        nextVerifyReport = done + (128 << 20);
        _log(
          'Verifying model (SHA-256, one-time): '
          '${done >> 20} / ${total >> 20} MB',
        );
      },
    );
    if (path == null) {
      _log('No verified model installed.');
      throw StateError('Install the configured AI model from Home first.');
    }
    _log('Model file OK (${secs()}).');
    if (_loadedPath != path) {
      await dispose();
      // Apple GPUs (Metal) are fast; Android's Vulkan path on common Mali GPUs
      // is far slower than the CPU for llama.cpp, so Android runs on the CPU.
      // There the weights are read fully into RAM and locked (no mmap), so a
      // busy system cannot evict them and force re-reads from storage, and
      // threads stay on the faster cores of big.LITTLE chips.
      final cpuOnly = Platform.isAndroid;
      _log(
        'Loading the model into memory '
        '(${cpuOnly ? 'CPU, $_androidThreads threads, locked in RAM' : 'GPU if available'})…',
      );
      final engine = LlamaEngine(LlamaBackend());
      await engine.loadModel(
        path,
        modelParams: cpuOnly
            ? const ModelParams(
                gpuLayers: 0,
                preferredBackend: GpuBackend.cpu,
                numberOfThreads: _androidThreads,
                numberOfThreadsBatch: _androidThreads,
                useMmap: false,
                useMlock: true,
                contextSize: 2048,
              )
            : const ModelParams(),
      );
      _engine = engine;
      _loadedPath = path;
      _log('Model loaded (${secs()}).');
    } else {
      _log('Model already in memory.');
    }

    _log('Generating (prompt ${prompt.length} chars, max $_maxTokens tokens)…');
    final genClock = Stopwatch()..start();
    var answerChars = 0, thinkingChars = 0;
    var firstOutputLogged = false;
    var lastReportMs = 0;
    // The GGUF's own chat template keeps packages model-agnostic: any instruct
    // model (Qwen, Gemma, Llama, Mistral…) receives the prompt in its native format.
    // Reasoning is disabled and reasoning deltas are dropped so only the answer is parsed.
    // Qwen3 can still reason with enableThinking: false; its documented
    // soft switch reliably turns that off.
    final noThink = (modelName ?? '').toLowerCase().contains('qwen3');
    final userText = noThink ? '$prompt\n/no_think' : prompt;
    final result = StringBuffer();
    await for (final chunk in _engine!.create(
      [LlamaChatMessage.fromText(role: LlamaChatRole.user, text: userText)],
      params: const GenerationParams(
        temp: 0.2,
        maxTokens: _maxTokens,
        topP: 0.9,
      ),
      enableThinking: false,
    )) {
      for (final choice in chunk.choices) {
        final content = choice.delta.content;
        if (content != null) {
          result.write(content);
          answerChars += content.length;
        }
        // Some models still "think" despite enableThinking: false; count it
        // so the log shows that output is being produced.
        thinkingChars += choice.delta.thinking?.length ?? 0;
      }
      final ms = genClock.elapsedMilliseconds;
      if (!firstOutputLogged && answerChars + thinkingChars > 0) {
        firstOutputLogged = true;
        _log(
          'First output after ${(ms / 1000).toStringAsFixed(1)} s '
          '(prompt read).',
        );
      }
      if (ms - lastReportMs >= 5000) {
        lastReportMs = ms;
        _log(
          '… answer $answerChars chars'
          '${thinkingChars > 0 ? ', thinking $thinkingChars chars' : ''}'
          ' (${(ms / 1000).toStringAsFixed(0)} s)',
        );
      }
    }
    _log(
      'Done: answer $answerChars chars'
      '${thinkingChars > 0 ? ', thinking $thinkingChars chars' : ''} in '
      '${(genClock.elapsedMilliseconds / 1000).toStringAsFixed(1)} s. '
      'Total ${secs()}.',
    );
    return stripReasoning(result.toString());
  }

  // A filled form is a short JSON object; a low cap bounds the worst case
  // on slow devices.
  static const _maxTokens = 768;
  static const _androidThreads = 2;

  Future<void> dispose() async {
    final old = _engine;
    _engine = null;
    _loadedPath = null;
    await old?.dispose();
  }
}

final llmServiceProvider = Provider.autoDispose<LlmService>((ref) {
  final hash =
      ref.watch(workspaceProvider).workspace?.package.model?['sha256']
          as String?;
  final service = LlmService(
    expectedHash: hash,
    modelName:
        ref.watch(workspaceProvider).workspace?.package.model?['name']
            as String?,
    log: ref.watch(diagnosticLogProvider),
  );
  ref.onDispose(service.dispose);
  return service;
});
