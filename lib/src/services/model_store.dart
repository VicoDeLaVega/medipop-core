import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

/// Content-addressed files and atomic pointer replacement keep the last model usable.
/// Reports bytes written so far, the expected total when known, and whether
/// the transfer is done and the file is now being verified.
typedef InstallProgress =
    void Function(int receivedBytes, int? totalBytes, bool verifying);

class ModelStore {
  ModelStore(this.directory);
  final Directory directory;
  bool _installing = false;

  /// Path of the active model, or null if none is installed or it fails
  /// verification. Hashing ~1 GB can take minutes on a tablet, so a file is
  /// re-hashed only if its size or modification time changed since it was
  /// last verified (stamp kept in memory and next to the model on disk).
  /// [onVerifyProgress] is called only when a full re-hash actually runs.
  Future<String?> activePath({
    String? expectedHash,
    void Function(int doneBytes, int totalBytes)? onVerifyProgress,
  }) async {
    final pointer = File(p.join(directory.path, 'active.json'));
    if (!await pointer.exists()) return null;
    final j = jsonDecode(await pointer.readAsString()) as Map<String, dynamic>;
    final hash = j['sha256'] as String?;
    if (hash == null || !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash)) return null;
    if (expectedHash != null && hash != expectedHash.toLowerCase()) return null;
    final file = File(p.join(directory.path, '$hash.gguf'));
    if (!await file.exists()) return null;
    final stamp = await _stampOf(file);
    if (_verified[file.path] == stamp) return file.path;
    final stampFile = File('${file.path}.verified');
    if (await stampFile.exists() && await stampFile.readAsString() == stamp) {
      _verified[file.path] = stamp;
      return file.path;
    }
    if (await hashFile(file.path, onProgress: onVerifyProgress) != hash) {
      return null;
    }
    await _remember(file, stamp);
    return file.path;
  }

  static final Map<String, String> _verified = {};

  static Future<String> _stampOf(File file) async {
    final stat = await file.stat();
    return '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
  }

  Future<void> _remember(File file, String stamp) async {
    _verified[file.path] = stamp;
    await File('${file.path}.verified').writeAsString(stamp, flush: true);
  }

  Future<String> importFile(
    File source,
    String expectedHash, {
    InstallProgress? onProgress,
  }) async => install(
    source.openRead(),
    expectedHash,
    totalBytes: await source.length(),
    onProgress: onProgress,
  );
  Future<String> download(
    Uri uri,
    String expectedHash, {
    InstallProgress? onProgress,
  }) async {
    if (uri.scheme != 'https' || uri.host.isEmpty) {
      throw const FormatException('HTTPS model URL required.');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30);
    try {
      // Follow redirects (model hubs serve files from a CDN) but only to HTTPS.
      // The expected SHA-256 still guarantees the content.
      var target = uri;
      for (var hop = 0; ; hop++) {
        final request = await client.getUrl(target);
        request.followRedirects = false;
        final response = await request.close();
        if (response.isRedirect) {
          await response.drain<void>();
          final location = response.headers.value(HttpHeaders.locationHeader);
          final next = location == null ? null : target.resolve(location);
          if (hop >= 5 || next == null || next.scheme != 'https') {
            throw const HttpException('Unsafe or too many model redirects.');
          }
          target = next;
          continue;
        }
        if (response.statusCode != 200) {
          throw HttpException(
            'Model server returned ${response.statusCode}. Use a direct HTTPS download URL.',
          );
        }
        return await install(
          response.timeout(const Duration(seconds: 60)),
          expectedHash,
          totalBytes: response.contentLength > 0
              ? response.contentLength
              : null,
          onProgress: onProgress,
        );
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<String> install(
    Stream<List<int>> bytes,
    String expectedHash, {
    int? totalBytes,
    InstallProgress? onProgress,
  }) async {
    if (_installing) throw StateError('An installation is already running.');
    final hash = expectedHash.trim().toLowerCase();
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(hash)) {
      throw const FormatException('Enter the expected 64-character SHA-256.');
    }
    _installing = true;
    final part = File(p.join(directory.path, '${const Uuid().v4()}.part'));
    try {
      await directory.create(recursive: true);
      final sink = part.openWrite();
      var received = 0;
      try {
        await sink.addStream(
          bytes.map((chunk) {
            received += chunk.length;
            onProgress?.call(received, totalBytes, false);
            return chunk;
          }),
        );
        await sink.flush();
      } finally {
        await sink.close();
      }
      onProgress?.call(received, totalBytes, true);
      if (await hashFile(part.path) != hash) {
        throw const FormatException(
          'SHA-256 mismatch. Previous model retained.',
        );
      }
      final handle = await part.open();
      List<int> magic;
      try {
        magic = await handle.read(4);
      } finally {
        await handle.close();
      }
      if (ascii.decode(magic, allowInvalid: true) != 'GGUF') {
        throw const FormatException('Not a GGUF model.');
      }
      final target = p.join(directory.path, '$hash.gguf');
      await part.rename(target);
      await _remember(File(target), await _stampOf(File(target)));
      final pointer = File(p.join(directory.path, 'active.json.tmp'));
      await pointer.writeAsString(jsonEncode({'sha256': hash}), flush: true);
      await pointer.rename(p.join(directory.path, 'active.json'));
      return target;
    } finally {
      if (await part.exists()) await part.delete();
      _installing = false;
    }
  }
}

/// SHA-256 of a file, computed in a background isolate so the UI stays
/// responsive; [onProgress] receives bytes hashed so far.
Future<String> hashFile(
  String path, {
  void Function(int doneBytes, int totalBytes)? onProgress,
}) async {
  final port = ReceivePort();
  await Isolate.spawn(
    _hashWorker,
    [path, port.sendPort],
    onError: port.sendPort,
    onExit: port.sendPort,
  );
  try {
    await for (final msg in port) {
      if (msg is Map && msg['hash'] is String) return msg['hash'] as String;
      if (msg is Map && msg['done'] is int) {
        onProgress?.call(msg['done'] as int, msg['total'] as int);
      } else if (msg is Map && msg['error'] != null) {
        throw FileSystemException('Hashing failed: ${msg['error']}', path);
      } else if (msg is List) {
        throw FileSystemException('Hashing failed: ${msg.first}', path);
      } else if (msg == null) {
        break; // isolate exited without a result
      }
    }
  } finally {
    port.close();
  }
  throw FileSystemException('Hashing stopped unexpectedly.', path);
}

void _hashWorker(List<Object> args) {
  final path = args[0] as String;
  final out = args[1] as SendPort;
  try {
    final file = File(path).openSync();
    try {
      final total = file.lengthSync();
      final digest = _DigestSink();
      final input = sha256.startChunkedConversion(digest);
      final buffer = Uint8List(4 << 20);
      var done = 0, reported = 0;
      while (true) {
        final n = file.readIntoSync(buffer);
        if (n == 0) break;
        input.add(Uint8List.sublistView(buffer, 0, n));
        done += n;
        if (done - reported >= 32 << 20) {
          reported = done;
          out.send({'done': done, 'total': total});
        }
      }
      input.close();
      out.send({'done': done, 'total': total});
      out.send({'hash': digest.value.toString()});
    } finally {
      file.closeSync();
    }
  } catch (e) {
    out.send({'error': '$e'});
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
