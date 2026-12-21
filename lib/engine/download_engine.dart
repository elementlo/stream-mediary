/// The core download engine.
///
/// Pure Dart (no Flutter dependency). Orchestrates the full pipeline:
/// parse playlist -> schedule segment downloads -> decrypt -> merge.
/// Emits [EngineEvent]s on [events] and persists state via [EngineTaskStore].
library;

// The public constructor keeps the named `store` and `config` API while
// assigning them to private fields.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../core/utils/dio_proxy.dart';
import 'crypto/aes_decryptor.dart';
import 'disk_space.dart';
import 'engine_config.dart';
import 'engine_events.dart';
import 'engine_store.dart';
import 'm3u8/m3u8_parser.dart';
import 'm3u8/playlist.dart';
import 'merge/ffmpeg_remuxer.dart';
import 'merge/ts_merger.dart';
import 'net/request_headers.dart';
import 'net/segment_downloader.dart';
import 'net/roud_decoder.dart';
import 'scheduler/segment_scheduler.dart';
import 'task/task_runtime.dart';
import 'task/task_state.dart';

final Logger _log = Logger('DownloadEngine');

/// Decrypts a segment file in place (synchronous; runs on a worker isolate).
///
/// Reads the whole file, applies AES-CBC with PKCS7 stripping and atomically
/// replaces it via a `.dec` temp file. Segments are bounded in size (a few
/// MB each), so holding one in memory is fine and far simpler than piping
/// streams across the isolate boundary.
void _decryptFileSync(String path, Uint8List key, Uint8List iv) {
  final file = File(path);
  final cipher = AesCbcDecryptor(key: key, iv: iv);
  final data = file.readAsBytesSync();
  final decrypted = BytesBuilder(copy: false)
    ..add(cipher.process(data))
    ..add(cipher.finalize());
  final tmp = File('$path.dec');
  tmp.writeAsBytesSync(decrypted.takeBytes(), flush: true);
  tmp.renameSync(path);
}

class DownloadEngine {
  DownloadEngine({
    required EngineTaskStore store,
    EngineConfig config = const EngineConfig(),
    Dio? dio,
    this.defaultSaveDir,
    this.freeSpaceQuery,
  }) : _store = store,
       _config = config,
       _dio = dio ?? Dio() {
    _applyProxy(config);
  }

  final EngineTaskStore _store;
  EngineConfig _config;
  final Dio _dio;

  /// Directory used when a request does not specify one.
  String? defaultSaveDir;

  /// Injected free-space lookup (bytes) used to pre-flight the merge. Null on
  /// platforms/tests without a provider, in which case the pre-flight is
  /// skipped and disk-full is detected only from write failures.
  final FreeSpaceQuery? freeSpaceQuery;

  final M3u8Parser _parser = const M3u8Parser();
  late final SegmentDownloader _downloader = SegmentDownloader(dio: _dio);
  final TsMerger _merger = const TsMerger();
  final FfmpegRemuxer _remuxer = const FfmpegRemuxer();

  final Map<String, TaskRuntime> _runtimes = {};
  final StreamController<EngineEvent> _events =
      StreamController<EngineEvent>.broadcast();

  /// Referer that actually worked when a playlist was fetched (including a
  /// 401/403 retry). Preview uses this to parse; [startTask] reuses it so the
  /// key/segment requests carry the exact same header instead of falling back
  /// to a default that the host may reject.
  final Map<String, String> _probeReferers = {};
  bool _disposed = false;

  /// Task-level concurrency limiter.
  final _TaskSemaphore _taskSemaphore = _TaskSemaphore(3);

  /// Monotonic queue counter backing [EngineTaskRecord.queueOrder].
  ///
  /// Wall-clock milliseconds collide when tasks are created in the same
  /// millisecond (batch import), which makes the queue order depend on map
  /// iteration instead of insertion. Seeded from the highest persisted order
  /// so a restart keeps existing tasks ahead of new ones.
  int _queueSeq = 0;

  int _nextQueueOrder() => ++_queueSeq;

  void setQueueAllowed(bool allowed) {
    _taskSemaphore.allowed = allowed;
  }

  /// Broadcast stream of engine events.
  Stream<EngineEvent> get events => _events.stream;

  EngineConfig get config => _config;

  /// Applies new configuration (from settings).
  void updateConfig(EngineConfig config) {
    _config = config;
    _taskSemaphore.limit = config.taskConcurrency;
    _applyProxy(config);
  }

  /// Routes all engine HTTP traffic through the configured proxy, or clears
  /// the proxy when none is set. The segment downloader shares [_dio], so
  /// playlist, key and segment requests all follow this setting.
  void _applyProxy(EngineConfig config) {
    final proxy = normalizeProxy(config.proxyHost, config.proxyPort);
    if (proxy == _appliedProxy) return;
    _appliedProxy = proxy;
    applyDioProxy(_dio, proxy);
  }

  String? _appliedProxy;

  void _emit(EngineEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  // ---------------------------------------------------------------------------
  // Parsing / preview
  // ---------------------------------------------------------------------------

  /// Fetches and parses [url], returning the parse result for preview.
  ///
  /// Does not create a persisted task. Used by the "new download" flow.
  Future<ParseResult> parseForPreview(
    String url, {
    Map<String, String> headers = const {},
  }) async {
    final (content, finalUrl, wrapped) = await _fetchPlaylistText(url, headers);
    return _parser.parse(content, playlistUrl: finalUrl, inheritQuery: wrapped);
  }

  /// Best-effort estimate. A byte-range playlist is exact; otherwise sample
  /// three segment response lengths and scale by the playlist duration.
  Future<int?> estimateMediaBytes(
    MediaPlaylist playlist, {
    Map<String, String> headers = const {},
  }) async {
    if (playlist.segments.isEmpty) return null;
    if (playlist.segments.every((s) => s.byteRange != null)) {
      return playlist.segments.fold<int>(
        0,
        (sum, s) => sum + s.byteRange!.length,
      );
    }
    final segments = playlist.segments;
    final indexes = {0, segments.length ~/ 2, segments.length - 1};
    var sampledBytes = 0;
    var sampledDuration = 0.0;
    for (final index in indexes) {
      final segment = segments[index];
      try {
        final response = await _dio.head<void>(
          segment.url,
          options: Options(
            headers: effectiveHeaders(segment.url, headers),
            connectTimeout: const Duration(seconds: 8),
            receiveTimeout: const Duration(seconds: 8),
          ),
        );
        final length = int.tryParse(
          response.headers.value(Headers.contentLengthHeader) ?? '',
        );
        if (length == null || length <= 0 || segment.duration <= 0) continue;
        sampledBytes += length;
        sampledDuration += segment.duration;
      } catch (_) {
        // Some hosts reject HEAD; the estimate simply remains unavailable.
      }
    }
    if (sampledDuration <= 0) return null;
    return (sampledBytes * playlist.totalDuration / sampledDuration).round();
  }

  Future<(String, String, bool)> _fetchPlaylistText(
    String url,
    Map<String, String> headers,
  ) async {
    final response = await _fetchPlaylistBytes(url, headers);
    final bytes = response.data ?? const <int>[];
    final wrapped = isPng(bytes);
    final decoded = unwrapRoud(bytes);
    // Dio's `realUri` can be a relative path after a redirect (e.g. a
    // Location of `/sub/index.m3u8`), so resolve it against the original
    // request URI to get an absolute base for relative segment URLs.
    final finalUri = response.requestOptions.uri.resolveUri(response.realUri);
    return (
      utf8.decode(decoded, allowMalformed: true).replaceFirst('\uFEFF', ''),
      finalUri.toString(),
      wrapped,
    );
  }

  /// Fetches a playlist with browser-like defaults and retries with
  /// alternative same-site Referers when the host rejects the first attempt.
  Future<Response<List<int>>> _fetchPlaylistBytes(
    String url,
    Map<String, String> headers,
  ) async {
    Future<Response<List<int>>> fetch(Map<String, String> requestHeaders) async {
      final response = await _dio.get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          headers: requestHeaders,
          followRedirects: true,
          connectTimeout: const Duration(seconds: 30),
          receiveTimeout: const Duration(seconds: 60),
        ),
      );
      final used = requestHeaders['Referer'];
      if (used != null) _probeReferers[url] = used;
      return response;
    }

    final effective = effectiveHeaders(url, headers);
    try {
      return await fetch(effective);
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status != 401 && status != 403) rethrow;
      for (final referer in refererCandidates(url)) {
        if (referer == effective['Referer']) continue;
        try {
          return await fetch({...effective, 'Referer': referer});
        } on DioException {
          // Host rejected this variant too; try the next candidate.
        }
      }
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // Task lifecycle
  // ---------------------------------------------------------------------------

  /// Builds the headers persisted for a task. When preview discovered a
  /// Referer that actually worked for this URL, reuse it for key/segments;
  /// never override a Referer the caller explicitly supplied.
  Map<String, String> _taskHeaders(DownloadRequest request) {
    final hasExplicitReferer = request.headers.keys.any(
      (k) => k.toLowerCase() == 'referer',
    );
    final probe = hasExplicitReferer ? null : _probeReferers[request.url];
    final merged = <String, String>{
      ...request.headers,
      if (probe != null) 'Referer': probe,
    };
    return effectiveHeaders(request.url, merged);
  }

  /// Creates and starts a download task from a confirmed request.
  ///
  /// [playlist] is the already-parsed media playlist (from preview). The task
  /// is persisted and immediately scheduled.
  Future<String> startTask({
    required String id,
    required DownloadRequest request,
    required MediaPlaylist playlist,
  }) async {
    if (playlist.isLive) {
      throw const M3u8ParseException('Live recording is not supported');
    }
    final saveDir = await _resolveSaveDir(request.saveDir);
    final now = DateTime.now().millisecondsSinceEpoch;
    final title = await _uniqueTitle(request.effectiveTitle);

    final record = EngineTaskRecord(
      id: id,
      url: request.url,
      sourceUrl: request.sourceUrl ?? request.url,
      refererUrl: request.refererUrl,
      title: title,
      state: TaskState.queued,
      headers: _taskHeaders(request),
      customKeyHex: request.customKeyHex,
      customIvHex: request.customIvHex,
      playlistSnapshot: jsonEncode(playlist.toJson()),
      saveDir: saveDir,
      totalSegments: playlist.segmentCount,
      queueOrder: _nextQueueOrder(),
      createdAt: now,
      updatedAt: now,
    );
    await _store.saveTask(record);

    final segmentRecords = playlist.segments
        .map((s) => EngineSegmentRecord(taskId: id, seq: s.seq, url: s.url))
        .toList();
    await _store.saveSegments(segmentRecords);

    final runtime = TaskRuntime(taskId: id)
      ..record = record
      ..playlist = playlist
      ..state = TaskState.queued
      ..totalSegments = playlist.segmentCount;
    _runtimes[id] = runtime;

    _emit(TaskStateChangedEvent(taskId: id, state: TaskState.queued));
    unawaited(_runTask(record, runtime));
    return id;
  }

  Future<void> _runTask(EngineTaskRecord record, TaskRuntime runtime) async {
    // Acquire a task-level concurrency slot before downloading.
    final admitted = await _taskSemaphore.acquire(record.id, record.queueOrder);
    if (!admitted) return;
    if (runtime.state == TaskState.paused ||
        runtime.state == TaskState.canceled) {
      _taskSemaphore.release();
      return;
    }
    try {
      await _setState(record, runtime, TaskState.downloading);
      await _downloadAllSegments(record, runtime);

      if (runtime.state == TaskState.canceled ||
          runtime.state == TaskState.paused) {
        return;
      }

      await _setState(record, runtime, TaskState.merging);
      final output = await _merge(record, runtime);

      record.outputPath = output.path;
      await _setState(record, runtime, TaskState.completed);
      _emit(TaskCompletedEvent(taskId: record.id, outputPath: output.path));
    } on DiskFullException catch (e) {
      // Disk full is recoverable: pause (keeping progress) instead of failing
      // so the user can free space and resume from where it stopped.
      _log.warning('Task ${record.id} paused: disk full ($e)');
      runtime.diskFull = true;
      record.errorMsg = e.message;
      await _setState(record, runtime, TaskState.paused, diskFull: true);
    } catch (e, st) {
      _log.severe('Task ${record.id} failed', e, st);
      record.errorMsg = '$e';
      await _setState(record, runtime, TaskState.failed, error: '$e');
      _emit(ErrorOccurredEvent(taskId: record.id, message: '$e'));
    } finally {
      _taskSemaphore.release();
    }
  }

  Future<void> _setState(
    EngineTaskRecord record,
    TaskRuntime runtime,
    TaskState to, {
    String? error,
    bool diskFull = false,
  }) async {
    if (!canTransition(runtime.state, to)) {
      _log.warning('Illegal transition ${runtime.state} -> $to (ignored)');
      return;
    }
    runtime.state = to;
    record.state = to;
    record.errorMsg = error;
    // Carry the live progress into the persisted record so a state change
    // (e.g. pause) never writes stale zeros over the real progress.
    record.doneSegments = runtime.doneSegments;
    record.downloadedBytes = runtime.downloadedBytes;
    record.totalBytes = runtime.totalBytes;
    record.updatedAt = DateTime.now().millisecondsSinceEpoch;
    await _store.saveTask(record);
    _emit(
      TaskStateChangedEvent(
        taskId: record.id,
        state: to,
        error: error,
        diskFull: diskFull,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Segment downloading
  // ---------------------------------------------------------------------------

  Future<void> _downloadAllSegments(
    EngineTaskRecord record,
    TaskRuntime runtime,
  ) async {
    final playlist = runtime.playlist!;
    final taskDir = _taskDir(record);
    final segmentsDir = Directory(p.join(taskDir, 'segments'));
    await segmentsDir.create(recursive: true);

    // Restore: mark already-downloaded segments as done.
    final existing = await _store.loadSegments(record.id);
    final doneSeqs = <int>{};
    for (final seg in existing) {
      final file = _segmentFile(segmentsDir, seg.seq);
      if (seg.status == SegmentStatus.done &&
          file.existsSync() &&
          file.lengthSync() == seg.byteSize &&
          seg.byteSize > 0) {
        doneSeqs.add(seg.seq);
        runtime.doneSegments++;
        runtime.downloadedBytes += seg.byteSize;
      }
    }
    runtime.totalBytes = await _estimateTotalBytes(playlist, existing);
    // A byte-range playlist declares every segment's exact length, so the
    // total is known up front and must not be overwritten by the running
    // average estimate below.
    if (playlist.segments.isNotEmpty &&
        playlist.segments.every((s) => s.byteRange != null)) {
      runtime.totalBytes = playlist.segments.fold<int>(
        0,
        (sum, s) => sum + s.byteRange!.length,
      );
      runtime.totalBytesExact = true;
    }

    final pending = playlist.segments
        .where((s) => !doneSeqs.contains(s.seq))
        .toList();
    final failures = <int, String>{};

    final scheduler = SegmentScheduler(concurrency: _config.segmentConcurrency);
    runtime.scheduler = scheduler;

    scheduler.onJobDone = (seq, success, wasCanceled) {
      if (success) {
        runtime.doneSegments++;
        final file = _segmentFile(segmentsDir, seq);
        final size = file.existsSync() ? file.lengthSync() : 0;
        runtime.downloadedBytes += size;
        // Estimate total size from the average of completed segments so the
        // progress bar and speed are meaningful before all sizes are known.
        // Skip when the total is already exact (byte-range playlist).
        if (!runtime.totalBytesExact &&
            runtime.doneSegments > 0 &&
            runtime.totalSegments > 0) {
          runtime.totalBytes =
              runtime.downloadedBytes *
              runtime.totalSegments ~/
              runtime.doneSegments;
        }
        runtime.sampleSpeed();
        _emitProgress(record, runtime);
        unawaited(_markSegment(record.id, seq, SegmentStatus.done, size));
      } else if (!wasCanceled) {
        unawaited(_markSegment(record.id, seq, SegmentStatus.failed, 0));
      }
    };

    final jobs = pending.map((segment) {
      return SchedulerJob(
        seq: segment.seq,
        run: (token) async {
          final target = _segmentFile(segmentsDir, segment.seq);
          final result = await _downloader.download(
            segment.url,
            targetFile: target,
            headers: record.headers,
            cancelToken: token,
            byteRange: segment.byteRange,
            onCongestion: scheduler.reportCongestion,
          );
          if (!result.success) {
            // A full disk is not a per-segment failure to retry: flag it so
            // the task pauses after the scheduler drains, instead of being
            // reported as a generic download error.
            if (result.diskFull) runtime.diskFull = true;
            failures[segment.seq] = result.error ?? 'download failed';
            return false;
          }

          // Decrypt in place if needed. Pass the job token so pausing the
          // scheduler also cancels an in-flight key fetch; otherwise a hung
          // key request keeps its scheduler slot forever and the task stalls.
          if (segment.keyInfo?.encrypted == true) {
            await _decryptSegmentFile(
              record,
              runtime,
              segment,
              target,
              cancelToken: token,
            );
          }
          return true;
        },
      );
    }).toList();

    scheduler.submit(jobs);
    await scheduler.drained;

    if (scheduler.isPaused ||
        runtime.state == TaskState.paused ||
        runtime.state == TaskState.canceled) {
      return;
    }

    // A segment write hit a full disk: pause the task so the user can free
    // space and resume, rather than reporting a generic download failure.
    if (runtime.diskFull) {
      throw const DiskFullException();
    }

    // Verify all segments present.
    final missing = playlist.segments
        .where((s) => !_segmentFile(segmentsDir, s.seq).existsSync())
        .toList();
    if (missing.isNotEmpty) {
      final cause = failures[missing.first.seq] ?? 'unknown';
      throw StateError('${missing.length} segments failed to download: $cause');
    }
  }

  Future<int> _estimateTotalBytes(
    MediaPlaylist playlist,
    List<EngineSegmentRecord> existing,
  ) async {
    var total = 0;
    for (final seg in existing) {
      total += seg.byteSize;
    }
    return total;
  }

  File _segmentFile(Directory segmentsDir, int seq) =>
      File(p.join(segmentsDir.path, '${seq.toString().padLeft(6, '0')}.ts'));

  String _taskDir(EngineTaskRecord record) => record.outputPath != null
      ? p.dirname(record.outputPath!)
      : p.join(record.saveDir, _sanitize(record.title));

  /// Resolves a writable save directory.
  ///
  /// Prefers the user-chosen directory, falling back to the configured
  /// default and finally the app documents directory when the chosen path
  /// cannot be created/written (e.g. a SAF URI without write permission).
  Future<String> _resolveSaveDir(String? requested) async {
    final candidates = <String>[
      if (requested != null && requested.isNotEmpty) requested,
      if (defaultSaveDir != null && defaultSaveDir!.isNotEmpty) defaultSaveDir!,
    ];
    for (final dir in candidates) {
      try {
        final d = Directory(dir);
        await d.create(recursive: true);
        final probe = File(p.join(d.path, '.write_probe'));
        await probe.writeAsString('ok');
        await probe.delete();
        return dir;
      } catch (_) {
        _log.warning('Save dir not writable, trying next: $dir');
      }
    }
    throw const FileSystemException('No writable save directory');
  }

  String _sanitize(String name) =>
      name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();

  /// Ensures the task title maps to a unique on-disk directory.
  ///
  /// Two downloads of the same playlist would otherwise share one folder
  /// (`saveDir/<title>`) and overwrite each other's output. When a title is
  /// already taken by another task, a ` (2)`, ` (3)` … suffix is appended.
  Future<String> _uniqueTitle(String base) async {
    final sanitizedBase = _sanitize(base);
    final existing = await _store.loadAllTasks();
    final taken = existing.map((t) => _sanitize(t.title)).toSet();
    if (!taken.contains(sanitizedBase)) return sanitizedBase;

    var n = 2;
    var candidate = '$sanitizedBase ($n)';
    while (taken.contains(candidate)) {
      n++;
      candidate = '$sanitizedBase ($n)';
    }
    return candidate;
  }

  Future<void> _markSegment(
    String taskId,
    int seq,
    SegmentStatus status,
    int size,
  ) async {
    final segments = await _store.loadSegments(taskId);
    for (final seg in segments) {
      if (seg.seq == seq) {
        seg.status = status;
        if (size > 0) seg.byteSize = size;
        await _store.saveSegments([seg]);
        break;
      }
    }
  }

  void _emitProgress(EngineTaskRecord record, TaskRuntime runtime) {
    record.doneSegments = runtime.doneSegments;
    record.downloadedBytes = runtime.downloadedBytes;
    record.totalBytes = runtime.totalBytes;
    _emit(
      ProgressEvent(
        taskId: record.id,
        doneSegments: runtime.doneSegments,
        totalSegments: runtime.totalSegments,
        downloadedBytes: runtime.downloadedBytes,
        totalBytes: runtime.totalBytes,
        bytesPerSecond: runtime.bytesPerSecond,
      ),
    );
    // Throttled persistence so progress survives an app kill: without it the
    // database only ever holds the zeros written when the task started.
    final now = DateTime.now();
    if (now.difference(runtime.lastProgressPersist) >=
        const Duration(seconds: 2)) {
      runtime.lastProgressPersist = now;
      record.updatedAt = now.millisecondsSinceEpoch;
      unawaited(_store.saveTask(record));
    }
  }

  // ---------------------------------------------------------------------------
  // Decryption
  // ---------------------------------------------------------------------------

  Future<void> _decryptSegmentFile(
    EngineTaskRecord record,
    TaskRuntime runtime,
    Segment segment,
    File file, {
    CancelToken? cancelToken,
  }) async {
    final keyInfo = segment.keyInfo!;
    final key = await _resolveKey(
      record,
      runtime,
      keyInfo,
      cancelToken: cancelToken,
    );
    final iv = _resolveIv(record, keyInfo, segment.seq);

    // AES-CBC over a whole segment is CPU-bound; run it on a worker isolate
    // so the event loop keeps servicing other concurrent downloads. The
    // closure captures only plain data (paths and key bytes).
    final path = file.path;
    await Isolate.run(() => _decryptFileSync(path, key, iv));
  }

  Future<Uint8List> _resolveKey(
    EngineTaskRecord record,
    TaskRuntime runtime,
    KeyInfo keyInfo, {
    CancelToken? cancelToken,
  }) async {
    // User-provided key takes precedence.
    if (record.customKeyHex != null && record.customKeyHex!.isNotEmpty) {
      return hexToBytes(record.customKeyHex!);
    }

    final uri = keyInfo.uri;
    if (uri == null) {
      throw const AesDecryptException('Encrypted segment has no key URI');
    }

    final cached = runtime.keyCache[uri];
    if (cached != null) return Uint8List.fromList(cached);

    final response = await _dio.get<List<int>>(
      uri,
      options: Options(
        responseType: ResponseType.bytes,
        headers: effectiveHeaders(uri, record.headers),
        // Bound the key fetch: a hung key server would otherwise block this
        // segment's scheduler slot indefinitely and freeze the whole task.
        connectTimeout: const Duration(seconds: 30),
        receiveTimeout: const Duration(seconds: 60),
      ),
      // Prefer the per-segment job token so pausing cancels the fetch; fall
      // back to the runtime token when called outside a scheduled job.
      cancelToken: cancelToken ?? runtime.cancelToken,
    );
    final keyBytes = unwrapRoud(response.data ?? const <int>[]);
    runtime.keyCache[uri] = keyBytes;
    return Uint8List.fromList(keyBytes);
  }

  Uint8List _resolveIv(EngineTaskRecord record, KeyInfo keyInfo, int seq) {
    if (record.customIvHex != null && record.customIvHex!.isNotEmpty) {
      return hexToBytes(record.customIvHex!);
    }
    if (keyInfo.ivHex != null && keyInfo.ivHex!.isNotEmpty) {
      return hexToBytes(keyInfo.ivHex!);
    }
    return defaultIvForSequence(seq);
  }

  // ---------------------------------------------------------------------------
  // Merging
  // ---------------------------------------------------------------------------

  Future<File> _merge(EngineTaskRecord record, TaskRuntime runtime) async {
    final playlist = runtime.playlist!;
    final taskDir = _taskDir(record);
    final segmentsDir = Directory(p.join(taskDir, 'segments'));

    final segmentFiles = playlist.segments
        .map((s) => _segmentFile(segmentsDir, s.seq))
        .toList();

    final init = playlist.initializationSection;
    if (init != null) {
      final initFile = File(p.join(taskDir, 'initialization.part.media'));
      final downloaded = await _downloader.download(
        init.url,
        targetFile: initFile,
        headers: record.headers,
        byteRange: init.byteRange,
      );
      if (!downloaded.success) {
        throw StateError(
          'Initialization section download failed: ${downloaded.error}',
        );
      }
      segmentFiles.insert(0, initFile);
    }

    final tsOutput = File(
      p.join(
        taskDir,
        '${_sanitize(record.title)}.${init == null ? 'ts' : 'mp4'}',
      ),
    );

    // Pre-flight: merging needs room for the output on top of the segments
    // already on disk (and, when remuxing to MP4, briefly both the .ts and
    // the .mp4). Bail out before writing a truncated file.
    await _ensureMergeSpace(taskDir, segmentFiles);

    try {
      await _merger.merge(
        segmentFiles,
        outputFile: tsOutput,
        onProgress: (written, total) {
          _emit(
            MergeProgressEvent(
              taskId: record.id,
              writtenBytes: written,
              totalBytes: total,
            ),
          );
        },
      );
    } catch (e) {
      if (isDiskFull(e)) {
        await _deleteQuietly(tsOutput);
        throw const DiskFullException();
      }
      rethrow;
    }

    File finalOutput = tsOutput;
    if (_config.preferMp4 && init == null) {
      final mp4 = await _remuxer.remuxToMp4(
        tsOutput,
        ffmpegPath: _config.ffmpegPath,
      );
      if (mp4 != null) {
        finalOutput = mp4;
        // Keep the .ts as well? Remove to save space.
        try {
          await tsOutput.delete();
        } on FileSystemException {
          // Ignore.
        }
      }
    }

    // Segments are fully merged; free the disk space.
    try {
      await segmentsDir.delete(recursive: true);
    } on FileSystemException {
      // Ignore.
    }

    return finalOutput;
  }

  /// Safety margin added on top of the estimated output size, so a merge is
  /// not attempted when the volume has only just enough room (filesystem
  /// overhead, the temporary `.ts` during remux, etc.).
  static const int _mergeSpaceMargin = 64 * 1024 * 1024;

  /// Pre-flight free-space check before merging.
  ///
  /// The output roughly equals the sum of the segment sizes; when remuxing to
  /// MP4 the `.ts` and `.mp4` briefly coexist, so require 2x in that case.
  /// Skipped when no [freeSpaceQuery] is available or it reports null (the
  /// platform cannot answer), in which case a write failure is the fallback.
  Future<void> _ensureMergeSpace(String taskDir, List<File> segmentFiles) async {
    final query = freeSpaceQuery;
    if (query == null) return;
    final int? free;
    try {
      free = await query(taskDir);
    } catch (_) {
      return; // Cannot determine free space; rely on write-failure detection.
    }
    if (free == null) return;

    var segmentsBytes = 0;
    for (final f in segmentFiles) {
      try {
        if (f.existsSync()) segmentsBytes += f.lengthSync();
      } on FileSystemException {
        // Ignore unreadable segments; the merge itself will report them.
      }
    }
    final multiplier = _config.preferMp4 ? 2 : 1;
    final required = segmentsBytes * multiplier + _mergeSpaceMargin;
    if (free < required) {
      throw const DiskFullException(
        'Not enough free space to merge the download',
      );
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (file.existsSync()) await file.delete();
    } on FileSystemException {
      // Ignore cleanup failures.
    }
  }

  // ---------------------------------------------------------------------------
  // Controls
  // ---------------------------------------------------------------------------

  /// Pauses an active task.
  Future<void> pauseTask(String id) async {
    final runtime = _runtimes[id];
    if (runtime == null) return;
    runtime.scheduler?.cancel();
    runtime.scheduler = null;
    _taskSemaphore.cancel(id);
    // Prefer the in-memory record: it carries the live progress. Reloading
    // from the store would persist a stale snapshot and reset the UI to 0.
    final record = runtime.record ?? await _store.loadTask(id);
    if (record != null) {
      await _setState(record, runtime, TaskState.paused);
    }
  }

  /// Resumes a paused task.
  Future<void> resumeTask(String id) async {
    final record = await _store.loadTask(id);
    if (record == null) return;

    // Rebuild a scheduler so the paused task does not occupy a concurrency slot.
    await _coldResume(record);
  }

  /// Cancels a task and cleans up its files.
  Future<void> cancelTask(String id, {bool deleteFiles = true}) async {
    _taskSemaphore.cancel(id);
    final runtime = _runtimes[id];
    runtime?.scheduler?.cancel();
    runtime?.cancelToken.cancel('canceled');

    final record = runtime?.record ?? await _store.loadTask(id);
    if (record != null) {
      if (runtime != null) {
        runtime.state = TaskState.canceled;
      }
      record.state = TaskState.canceled;
      record.updatedAt = DateTime.now().millisecondsSinceEpoch;
      await _store.saveTask(record);
      _emit(TaskStateChangedEvent(taskId: id, state: TaskState.canceled));

      if (deleteFiles) {
        final dir = Directory(_taskDir(record));
        if (await dir.exists()) {
          try {
            await dir.delete(recursive: true);
          } on FileSystemException {
            // Ignore.
          }
        }
      }
    }
    _runtimes.remove(id);
  }

  /// Deletes a task record and, optionally, its files on disk.
  ///
  /// Used by the history page. When [deleteFiles] is true the whole task
  /// directory (`saveDir/<title>`, containing the merged output and any
  /// leftover segments) is removed.
  Future<void> removeTask(String id, {bool deleteFiles = false}) async {
    final record = await _store.loadTask(id);
    if (record != null && deleteFiles) {
      final dir = Directory(_taskDir(record));
      if (await dir.exists()) {
        try {
          await dir.delete(recursive: true);
        } on FileSystemException {
          // Ignore: the record is removed regardless.
        }
      }
    }
    await _store.deleteTask(id);
    _runtimes.remove(id);
  }

  /// Retries a failed or canceled task from scratch (reuses done segments).
  Future<void> retryTask(String id) async {
    final record = await _store.loadTask(id);
    if (record == null) return;
    if (record.state != TaskState.failed &&
        record.state != TaskState.canceled) {
      return;
    }

    // Signed (e.g. PNG-disguised) sources expire: refresh the snapshot so
    // the retry does not immediately fail again on stale URLs.
    await _refreshSource(record);

    final snapshot = record.playlistSnapshot;
    if (snapshot == null) return;
    final playlist = MediaPlaylist.fromJson(
      jsonDecode(snapshot) as Map<String, dynamic>,
    );

    final runtime = TaskRuntime(taskId: id)
      ..record = record
      ..playlist = playlist
      ..state = TaskState.queued
      ..totalSegments = playlist.segmentCount;
    _runtimes[id] = runtime;

    record.state = TaskState.queued;
    record.queueOrder = _nextQueueOrder();
    record.errorMsg = null;
    await _store.saveTask(record);
    _emit(TaskStateChangedEvent(taskId: id, state: TaskState.queued));
    unawaited(_runTask(record, runtime));
  }

  /// Creates a separate task for an already completed download.
  Future<String> redownloadTask(String id, String newId) async {
    final record = await _store.loadTask(id);
    if (record == null) {
      throw StateError('The original download cannot be recreated');
    }
    // Re-parse the source instead of replaying the stored snapshot: signed
    // URLs in an old snapshot are almost certainly expired by now. Falls
    // back to the snapshot when the source cannot be re-parsed (offline or
    // the source page is gone) so the redownload still has a chance.
    MediaPlaylist? playlist;
    try {
      (playlist, _) = await _resolveFreshPlaylist(record);
    } catch (e) {
      _log.warning('Redownload re-parse failed for $id: $e');
    }
    playlist ??= record.playlistSnapshot == null
        ? null
        : MediaPlaylist.fromJson(
            jsonDecode(record.playlistSnapshot!) as Map<String, dynamic>,
          );
    if (playlist == null) {
      throw StateError('The original download cannot be recreated');
    }
    return startTask(
      id: newId,
      request: DownloadRequest(
        url: record.url,
        sourceUrl: record.sourceUrl,
        refererUrl: record.refererUrl,
        title: record.title,
        headers: record.headers,
        customKeyHex: record.customKeyHex,
        customIvHex: record.customIvHex,
        saveDir: record.saveDir,
      ),
      playlist: playlist,
    );
  }

  /// Re-parses [record]'s source into a fresh media playlist.
  ///
  /// Returns the playlist and its media URL. For master sources the variant
  /// matching the stored media URL (path compared without query, since
  /// signatures rotate) is selected; falls back to the highest-bandwidth
  /// variant. Throws when the source cannot be parsed or is not a finite
  /// media playlist.
  Future<(MediaPlaylist, String)> _resolveFreshPlaylist(
    EngineTaskRecord record,
  ) async {
    final source = record.sourceUrl ?? record.url;
    final parsed = await parseForPreview(source, headers: record.headers);
    if (parsed is MediaParseResult) {
      if (parsed.media.isLive) {
        throw const M3u8ParseException('Live recording is not supported');
      }
      return (parsed.media, source);
    }
    final master = (parsed as MasterParseResult).master;
    final oldPath = Uri.tryParse(record.url)?.path;
    var variant = master.variants.first;
    if (oldPath != null) {
      for (final candidate in master.variants) {
        if (Uri.tryParse(candidate.url)?.path == oldPath) {
          variant = candidate;
          break;
        }
      }
    }
    final child = await parseForPreview(
      variant.url,
      headers: record.headers,
    );
    if (child is! MediaParseResult) {
      throw const M3u8ParseException(
        'Selected variant is not a media playlist',
      );
    }
    if (child.media.isLive) {
      throw const M3u8ParseException('Live recording is not supported');
    }
    return (child.media, variant.url);
  }

  /// Refreshes expired signed URLs before resuming or retrying.
  ///
  /// PNG-disguised sources (e.g. rou.video) sign every playlist, segment
  /// and key URL with a short-lived token. A paused or failed task holds a
  /// stale snapshot; replaying it verbatim fails with 403 on every segment.
  /// When the re-parsed playlist describes the same media (paths, ranges
  /// and keys identical once queries are ignored), the snapshot, record URL
  /// and segment URLs are replaced with the fresh ones while completed
  /// segment files stay reusable. Returns true when refreshed.
  Future<bool> _refreshSource(EngineTaskRecord record) async {
    if (record.playlistSnapshot == null) return false;
    try {
      final (fresh, mediaUrl) = await _resolveFreshPlaylist(record);
      final old = MediaPlaylist.fromJson(
        jsonDecode(record.playlistSnapshot!) as Map<String, dynamic>,
      );
      if (!_sameMediaIgnoringQuery(old, fresh)) return false;

      record.playlistSnapshot = jsonEncode(fresh.toJson());
      record.url = mediaUrl;
      record.updatedAt = DateTime.now().millisecondsSinceEpoch;
      await _store.saveTask(record);

      // Point persisted segment rows at the new signed URLs, keeping their
      // status/byteSize so already-downloaded files are still reused.
      final bySeq = {for (final s in fresh.segments) s.seq: s.url};
      final existing = await _store.loadSegments(record.id);
      final updated = <EngineSegmentRecord>[];
      for (final seg in existing) {
        final url = bySeq[seg.seq];
        if (url != null && url != seg.url) {
          updated.add(
            EngineSegmentRecord(
              taskId: seg.taskId,
              seq: seg.seq,
              url: url,
              status: seg.status,
              byteSize: seg.byteSize,
              retryCount: seg.retryCount,
            ),
          );
        }
      }
      if (updated.isNotEmpty) await _store.saveSegments(updated);
      return true;
    } catch (e) {
      // Offline or source gone: fall back to the stale snapshot; segments
      // already on disk may still let the task finish.
      _log.warning('Source refresh failed for ${record.id}: $e');
      return false;
    }
  }

  /// Like [_sameMedia] but ignores URL queries, which rotate with signatures.
  bool _sameMediaIgnoringQuery(MediaPlaylist a, MediaPlaylist b) {
    if (a.segments.length != b.segments.length) return false;
    for (var i = 0; i < a.segments.length; i++) {
      final first = a.segments[i];
      final second = b.segments[i];
      if (first.seq != second.seq ||
          _withoutQuery(first.url) != _withoutQuery(second.url) ||
          (first.keyInfo == null) != (second.keyInfo == null) ||
          (first.keyInfo?.uri != null &&
              second.keyInfo?.uri != null &&
              _withoutQuery(first.keyInfo!.uri!) !=
                  _withoutQuery(second.keyInfo!.uri!)) ||
          jsonEncode(first.byteRange?.toJson()) !=
              jsonEncode(second.byteRange?.toJson())) {
        return false;
      }
    }
    return true;
  }

  static String _withoutQuery(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    // Uri.replace(query: null) keeps the original query, so rebuild without
    // query/fragment to compare only scheme, host, port and path.
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.port,
      path: uri.path,
    ).toString();
  }

  /// Moves a queued task to the front or the back of the waiting queue.
  ///
  /// Returns false when the task is not queued or already sits at the
  /// requested end, so the UI can say so instead of appearing to do nothing.
  ///
  /// The in-memory record is authoritative (same reasoning as [pauseTask]):
  /// a store reload can lag behind a just-issued reorder and would compute
  /// the new position from stale orders. The semaphore waiter is updated
  /// before the write is awaited so admission order changes immediately.
  Future<bool> moveQueuedTask(String id, {required bool first}) async {
    final runtime = _runtimes[id];
    final record = runtime?.record ?? await _store.loadTask(id);
    if (record == null || record.state != TaskState.queued) return false;

    // Compare against the live queue, not the persisted snapshot: tasks
    // admitted moments ago may still be persisted as queued.
    final queued = <String, int>{};
    for (final entry in _runtimes.entries) {
      if (entry.key == id) continue;
      final other = entry.value;
      if (other.state != TaskState.queued) continue;
      final otherRecord = other.record ?? await _store.loadTask(entry.key);
      if (otherRecord != null) queued[entry.key] = otherRecord.queueOrder;
    }
    if (queued.isEmpty) {
      // Nothing else waiting: the task is already at both ends.
      return false;
    }
    final orders = queued.values.toList();
    final target = first
        ? orders.reduce((a, b) => a < b ? a : b) - 1
        : orders.reduce((a, b) => a > b ? a : b) + 1;
    final atEnd = first
        ? orders.every((o) => o >= record.queueOrder)
        : orders.every((o) => o <= record.queueOrder);
    if (atEnd) return false;

    record.queueOrder = target;
    record.updatedAt = DateTime.now().millisecondsSinceEpoch;
    _taskSemaphore.reorder(id, target);
    _emit(TaskReorderedEvent(taskId: id, queueOrder: target));
    await _store.saveTask(record);
    return true;
  }

  /// Replace an expired source. Existing bytes are reused only when every
  /// segment URL, range and key remains identical; otherwise they are removed.
  Future<void> replaceExpiredSource(
    String id,
    String sourceUrl, {
    Map<String, String>? headers,
  }) async {
    final record = await _store.loadTask(id);
    if (record == null || record.state != TaskState.failed) {
      throw StateError('Only failed tasks can replace their source');
    }
    final nextHeaders = effectiveHeaders(sourceUrl, headers ?? record.headers);
    final parsed = await parseForPreview(sourceUrl, headers: nextHeaders);
    final String mediaUrl;
    final MediaPlaylist playlist;
    if (parsed is MasterParseResult) {
      mediaUrl = parsed.master.variants.first.url;
      final child = await parseForPreview(mediaUrl, headers: nextHeaders);
      if (child is! MediaParseResult) {
        throw const M3u8ParseException(
          'Selected variant is not a media playlist',
        );
      }
      playlist = child.media;
    } else {
      mediaUrl = sourceUrl;
      playlist = (parsed as MediaParseResult).media;
    }
    if (playlist.isLive) {
      throw const M3u8ParseException('Live recording is not supported');
    }
    final old = record.playlistSnapshot == null
        ? null
        : MediaPlaylist.fromJson(
            jsonDecode(record.playlistSnapshot!) as Map<String, dynamic>,
          );
    final identical = old != null && _sameMedia(old, playlist);
    if (!identical) {
      final segmentsDir = Directory(p.join(_taskDir(record), 'segments'));
      if (await segmentsDir.exists()) await segmentsDir.delete(recursive: true);
      await _store.deleteSegments(id);
      record.doneSegments = 0;
      record.downloadedBytes = 0;
      record.totalBytes = 0;
    }
    record.url = mediaUrl;
    record.sourceUrl = sourceUrl;
    record.headers = nextHeaders;
    record.playlistSnapshot = jsonEncode(playlist.toJson());
    record.totalSegments = playlist.segmentCount;
    record.errorMsg = null;
    await _store.saveTask(record);
    if (!identical) {
      await _store.saveSegments(
        playlist.segments
            .map((s) => EngineSegmentRecord(taskId: id, seq: s.seq, url: s.url))
            .toList(),
      );
    }
    await retryTask(id);
  }

  bool _sameMedia(MediaPlaylist a, MediaPlaylist b) {
    if (a.segments.length != b.segments.length ||
        jsonEncode(a.initializationSection?.toJson()) !=
            jsonEncode(b.initializationSection?.toJson())) {
      return false;
    }
    for (var i = 0; i < a.segments.length; i++) {
      final first = a.segments[i];
      final second = b.segments[i];
      if (first.seq != second.seq ||
          first.url != second.url ||
          first.keyInfo != second.keyInfo ||
          jsonEncode(first.byteRange?.toJson()) !=
              jsonEncode(second.byteRange?.toJson())) {
        return false;
      }
    }
    return true;
  }

  Future<void> renameTask(String id, String title) async {
    final record = await _store.loadTask(id);
    if (record == null ||
        record.state != TaskState.completed ||
        title.trim().isEmpty) {
      return;
    }
    record.title = title.trim();
    record.updatedAt = DateTime.now().millisecondsSinceEpoch;
    await _store.saveTask(record);
  }

  Future<void> savePlayback(
    String id,
    Duration position,
    Duration duration,
  ) async {
    final record = await _store.loadTask(id);
    if (record == null) return;
    record.playbackMs = position.inMilliseconds;
    record.durationMs = duration.inMilliseconds;
    await _store.saveTask(record);
  }

  /// Restores unfinished tasks after app restart (cold resume).
  ///
  /// A task persisted as [TaskState.merging] is included: no merge can be
  /// running at startup, so such a record is always a stale remnant of an
  /// interrupted session. Older builds had no disk-full detection, so a full
  /// disk hung the merge and left the task stuck in `merging` — after a
  /// restart it had no runtime, stayed in the download list forever and
  /// offered no cancel/delete action. Cold-resuming reuses the already
  /// downloaded segments and retries the merge; if the disk is still full the
  /// current detection pauses it into a recoverable, actionable state.
  Future<void> restoreUnfinished() async {
    final all = await _store.loadAllTasks();
    // Seed the queue counter past every persisted order so tasks added after
    // the restart queue behind the restored ones.
    for (final record in all) {
      if (record.queueOrder > _queueSeq) _queueSeq = record.queueOrder;
    }
    // Restore in queue order, not the store's createdAt ordering, so the
    // admission sequence the user arranged survives the restart.
    final resumable =
        all
            .where(
              (r) =>
                  r.state == TaskState.downloading ||
                  r.state == TaskState.queued ||
                  r.state == TaskState.merging,
            )
            .toList()
          ..sort((a, b) => a.queueOrder.compareTo(b.queueOrder));
    for (final record in resumable) {
      await _coldResume(record);
    }
  }

  Future<void> _coldResume(EngineTaskRecord record) async {
    // Signed sources expire while paused; refresh before rebuilding so the
    // resumed download does not fail on stale segment URLs.
    await _refreshSource(record);
    final snapshot = record.playlistSnapshot;
    if (snapshot == null) return;
    final playlist = MediaPlaylist.fromJson(
      jsonDecode(snapshot) as Map<String, dynamic>,
    );

    final runtime = TaskRuntime(taskId: record.id)
      ..record = record
      ..playlist = playlist
      ..state = TaskState.queued
      ..totalSegments = playlist.segmentCount;
    _runtimes[record.id] = runtime;

    record.state = TaskState.queued;
    // Clear any stale error (e.g. a previous disk-full pause) so the UI does
    // not keep showing it once the task is running again.
    record.errorMsg = null;
    await _store.saveTask(record);
    _emit(TaskStateChangedEvent(taskId: record.id, state: TaskState.queued));
    unawaited(_runTask(record, runtime));
  }

  /// Disposes the engine, canceling all in-flight work.
  ///
  /// Idempotent: the app-exit path disposes the engine directly to stop
  /// downloads before quitting, and the Riverpod provider also disposes it on
  /// teardown. Closing [_events] twice would throw, so guard against re-entry.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final runtime in _runtimes.values) {
      runtime.scheduler?.cancel();
      runtime.cancelToken.cancel('disposed');
    }
    // Do not await: closing the broadcast stream can wait on listeners that
    // are mid-handler during shutdown. The exit path is time-bounded and a
    // hard exit is crash-safe (.part + WAL), so just kick the close off.
    unawaited(_events.close());
  }
}

/// A simple counting semaphore used to bound task-level concurrency.
class _TaskSemaphore {
  _TaskSemaphore(this._limit);

  int _limit;
  int get limit => _limit;
  set limit(int value) {
    _limit = value;
    _pump();
  }

  int _inUse = 0;
  bool _allowed = true;
  final List<_TaskWaiter> _waiters = [];

  set allowed(bool value) {
    _allowed = value;
    _pump();
  }

  Future<bool> acquire(String id, int order) {
    final waiter = _TaskWaiter(id, order);
    _waiters.add(waiter);
    _pump();
    return waiter.completer.future;
  }

  void release() {
    if (_inUse > 0) _inUse--;
    _pump();
  }

  void cancel(String id) {
    for (final waiter in _waiters.where((w) => w.id == id).toList()) {
      _waiters.remove(waiter);
      waiter.completer.complete(false);
    }
  }

  void reorder(String id, int order) {
    for (final waiter in _waiters.where((w) => w.id == id)) {
      waiter.order = order;
    }
    _pump();
  }

  void _pump() {
    if (!_allowed) return;
    _waiters.sort((a, b) => a.order.compareTo(b.order));
    while (_inUse < limit && _waiters.isNotEmpty) {
      _inUse++;
      _waiters.removeAt(0).completer.complete(true);
    }
  }
}

class _TaskWaiter {
  _TaskWaiter(this.id, this.order);
  final String id;
  int order;
  final Completer<bool> completer = Completer<bool>();
}
