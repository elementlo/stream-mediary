import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_mediary/engine/download_engine.dart';
import 'package:stream_mediary/engine/engine_config.dart';
import 'package:stream_mediary/engine/engine_events.dart';
import 'package:stream_mediary/engine/engine_store.dart';
import 'package:stream_mediary/engine/m3u8/playlist.dart';
import 'package:stream_mediary/engine/task/task_state.dart';

import 'in_memory_task_store.dart';

/// Serves a synthetic m3u8 playlist and its segments over localhost HTTP.
class _FakeHlsServer {
  HttpServer? _server;
  late String baseUrl;

  /// segment index -> bytes
  final Map<int, List<int>> segments = {};
  final Map<int, int> segmentRequests = {};
  String playlist = '';
  List<int>? rangeMedia;
  final List<String> rangesRequested = [];

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${_server!.port}';
    _server!.listen((request) {
      final path = request.uri.path;
      if (path == '/index.m3u8') {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          )
          ..write(playlist);
      } else if (path == '/movie.mp4' && rangeMedia != null) {
        final value = request.headers.value(HttpHeaders.rangeHeader);
        if (value == null) {
          request.response.statusCode = 400;
        } else {
          rangesRequested.add(value);
          final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(value)!;
          final start = int.parse(match.group(1)!);
          final end = int.parse(match.group(2)!);
          request.response
            ..statusCode = 206
            ..headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${rangeMedia!.length}',
            )
            ..add(rangeMedia!.sublist(start, end + 1));
        }
      } else if (path.startsWith('/seg')) {
        final idx = int.parse(
          path.substring('/seg'.length).replaceAll('.ts', ''),
        );
        segmentRequests[idx] = (segmentRequests[idx] ?? 0) + 1;
        final data = segments[idx];
        if (data == null) {
          request.response.statusCode = 404;
        } else {
          request.response
            ..statusCode = 200
            ..add(data);
        }
      } else {
        request.response.statusCode = 404;
      }
      request.response.close();
    });
  }

  Future<void> stop() async {
    await _server?.close(force: true);
  }
}

/// In-memory store whose writes can be held, to prove the reorder event does
/// not wait for persistence.
class _SlowSaveStore extends InMemoryTaskStore {
  bool holdSaves = false;
  final List<Completer<void>> _held = [];

  @override
  Future<void> saveTask(EngineTaskRecord task) {
    if (!holdSaves) return super.saveTask(task);
    final gate = Completer<void>();
    _held.add(gate);
    return gate.future.then((_) => super.saveTask(task));
  }

  void releaseSaves() {
    for (final gate in _held) {
      if (!gate.isCompleted) gate.complete();
    }
    _held.clear();
  }
}

void main() {
  late _FakeHlsServer server;
  late Directory tempDir;

  setUp(() async {
    server = _FakeHlsServer();
    tempDir = await Directory.systemTemp.createTemp('engine_e2e');
  });

  tearDown(() async {
    await server.stop();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads, merges and completes a plaintext playlist', () async {
    // Build 5 segments with distinct content.
    final segData = <int, List<int>>{};
    final lines = <String>[
      '#EXTM3U',
      '#EXT-X-VERSION:3',
      '#EXT-X-TARGETDURATION:2',
    ];
    for (var i = 0; i < 5; i++) {
      segData[i] = List.generate(64, (b) => (i * 64 + b) % 256);
      lines.add('#EXTINF:2.0,');
      lines.add('seg$i.ts');
    }
    lines.add('#EXT-X-ENDLIST');
    server.segments.addAll(segData);
    server.playlist = lines.join('\n');
    await server.start();

    final store = InMemoryTaskStore();
    final engine = DownloadEngine(
      store: store,
      config: const EngineConfig(preferMp4: false),
      defaultSaveDir: tempDir.path,
    );

    final events = <EngineEvent>[];
    final sub = engine.events.listen(events.add);

    // Parse preview.
    final parseResult = await engine.parseForPreview(
      '${server.baseUrl}/index.m3u8',
    );
    expect(parseResult, isA<MediaParseResult>());
    final media = (parseResult as MediaParseResult).media;
    expect(media.segmentCount, 5);

    // Start the task.
    final id = await engine.startTask(
      id: 'task-1',
      request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
      playlist: media,
    );
    expect(id, 'task-1');

    // Wait for completion.
    final completed = await engine.events
        .where((e) => e is TaskCompletedEvent && e.taskId == id)
        .first
        .timeout(const Duration(seconds: 30));

    expect(completed, isA<TaskCompletedEvent>());
    final outputPath = (completed as TaskCompletedEvent).outputPath;
    expect(outputPath, endsWith('.ts'));

    // Verify merged output equals concatenated segments.
    final merged = File(outputPath).readAsBytesSync();
    final expected = <int>[];
    for (var i = 0; i < 5; i++) {
      expected.addAll(segData[i]!);
    }
    expect(merged, expected);

    // Verify persisted task state.
    final record = await store.loadTask(id);
    expect(record, isNotNull);
    expect(record!.state, TaskState.completed);
    expect(record.outputPath, outputPath);

    // Verify progress events were emitted.
    expect(events.whereType<ProgressEvent>(), isNotEmpty);
    expect(events.whereType<MergeProgressEvent>(), isNotEmpty);

    await sub.cancel();
    await engine.dispose();
  });

  test('downloads ranged fMP4 and prepends initialization bytes', () async {
    server.rangeMedia = List.generate(20, (i) => i);
    server.playlist = '''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-MAP:URI="movie.mp4",BYTERANGE="4@0"
#EXTINF:2,
#EXT-X-BYTERANGE:8@4
movie.mp4
#EXTINF:2,
#EXT-X-BYTERANGE:8
movie.mp4
#EXT-X-ENDLIST
''';
    await server.start();
    final engine = DownloadEngine(
      store: InMemoryTaskStore(),
      config: const EngineConfig(preferMp4: false),
      defaultSaveDir: tempDir.path,
    );
    final media = (await engine.parseForPreview(
      '${server.baseUrl}/index.m3u8',
    ) as MediaParseResult).media;
    await engine.startTask(
      id: 'ranged',
      request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
      playlist: media,
    );
    final done = await engine.events
        .where((event) => event is TaskCompletedEvent)
        .cast<TaskCompletedEvent>()
        .first
        .timeout(const Duration(seconds: 10));
    expect(done.outputPath, endsWith('.mp4'));
    expect(
      await File(done.outputPath).readAsBytes(),
      List.generate(20, (i) => i),
    );
    expect(
      server.rangesRequested,
      containsAll(['bytes=0-3', 'bytes=4-11', 'bytes=12-19']),
    );
    await engine.dispose();
  });

  test('queued tasks honor move-to-front with sequential admission', () async {
    server.segments[0] = List.filled(16, 7);
    server.playlist = '''
#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2,
seg0.ts
#EXT-X-ENDLIST
''';
    await server.start();
    final engine = DownloadEngine(
      store: InMemoryTaskStore(),
      config: const EngineConfig(preferMp4: false, taskConcurrency: 1),
      defaultSaveDir: tempDir.path,
    )..setQueueAllowed(false);
    final result = await engine.parseForPreview('${server.baseUrl}/index.m3u8');
    final playlist = (result as MediaParseResult).media;
    final downloading = <String>[];
    final completed = <String>[];
    final sub = engine.events.listen((event) {
      if (event is TaskStateChangedEvent &&
          event.state == TaskState.downloading) {
        downloading.add(event.taskId);
      }
      if (event is TaskCompletedEvent) completed.add(event.taskId);
    });
    for (final id in ['first', 'second']) {
      await engine.startTask(
        id: id,
        request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
        playlist: playlist,
      );
    }
    await engine.moveQueuedTask('second', first: true);
    engine.setQueueAllowed(true);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (completed.length < 2 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(completed, hasLength(2));
    expect(downloading, ['second', 'first']);
    await sub.cancel();
    await engine.dispose();
  });

  test('move-to-end reorders admission and reports no-op moves', () async {
    server.segments[0] = List.filled(16, 7);
    server.playlist = '''
#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2,
seg0.ts
#EXT-X-ENDLIST
''';
    await server.start();
    final store = InMemoryTaskStore();
    final engine = DownloadEngine(
      store: store,
      config: const EngineConfig(preferMp4: false, taskConcurrency: 1),
      defaultSaveDir: tempDir.path,
    )..setQueueAllowed(false);
    final playlist =
        (await engine.parseForPreview(
          '${server.baseUrl}/index.m3u8',
        ) as MediaParseResult).media;
    final downloading = <String>[];
    final completed = <String>[];
    final sub = engine.events.listen((event) {
      if (event is TaskStateChangedEvent &&
          event.state == TaskState.downloading) {
        downloading.add(event.taskId);
      }
      if (event is TaskCompletedEvent) completed.add(event.taskId);
    });
    for (final id in ['a', 'b', 'c']) {
      await engine.startTask(
        id: id,
        request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
        playlist: playlist,
      );
    }

    expect(await engine.moveQueuedTask('a', first: false), isTrue);
    // 'a' is now last; asking again must report a no-op instead of silently
    // rewriting the same order.
    expect(await engine.moveQueuedTask('a', first: false), isFalse);
    // 'b' already leads the remaining queue (a, b, c -> b, c, a).
    expect(await engine.moveQueuedTask('b', first: true), isFalse);
    expect(await engine.moveQueuedTask('c', first: true), isTrue);
    expect(await engine.moveQueuedTask('c', first: true), isFalse);

    // The reorder is persisted, not just held in memory.
    final orders = {
      for (final id in ['a', 'b', 'c'])
        id: (await store.loadTask(id))!.queueOrder,
    };
    expect(orders['c']! < orders['b']!, isTrue);
    expect(orders['b']! < orders['a']!, isTrue);

    engine.setQueueAllowed(true);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (completed.length < 3 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(completed, hasLength(3));
    expect(downloading, ['c', 'b', 'a']);
    await sub.cancel();
    await engine.dispose();
  });

  test('reorder emits an event before the store write completes', () async {
    server.segments[0] = List.filled(16, 7);
    server.playlist = '''
#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2,
seg0.ts
#EXT-X-ENDLIST
''';
    await server.start();
    final store = _SlowSaveStore();
    final engine = DownloadEngine(
      store: store,
      config: const EngineConfig(preferMp4: false, taskConcurrency: 1),
      defaultSaveDir: tempDir.path,
    )..setQueueAllowed(false);
    final playlist =
        (await engine.parseForPreview(
          '${server.baseUrl}/index.m3u8',
        ) as MediaParseResult).media;
    for (final id in ['x', 'y']) {
      await engine.startTask(
        id: id,
        request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
        playlist: playlist,
      );
    }

    final reordered = engine.events
        .where((e) => e is TaskReorderedEvent)
        .cast<TaskReorderedEvent>()
        .first
        .timeout(const Duration(seconds: 5));
    store.holdSaves = true;
    final move = engine.moveQueuedTask('y', first: true);
    // The UI must learn about the new position without waiting for the write.
    final event = await reordered;
    expect(event.taskId, 'y');
    expect(event.queueOrder, lessThan((await store.loadTask('x'))!.queueOrder));
    store.holdSaves = false;
    store.releaseSaves();
    expect(await move, isTrue);
    await engine.dispose();
  });

  test('a retried task queues behind freshly added tasks', () async {
    server.segments[0] = List.filled(16, 7);
    server.playlist = '''
#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2,
seg0.ts
#EXT-X-ENDLIST
''';
    await server.start();
    final store = InMemoryTaskStore();
    final engine = DownloadEngine(
      store: store,
      config: const EngineConfig(preferMp4: false, taskConcurrency: 1),
      defaultSaveDir: tempDir.path,
    )..setQueueAllowed(false);
    final playlist =
        (await engine.parseForPreview(
          '${server.baseUrl}/index.m3u8',
        ) as MediaParseResult).media;
    final now = DateTime.now().millisecondsSinceEpoch;
    await store.saveTask(
      EngineTaskRecord(
        id: 'old',
        url: '${server.baseUrl}/index.m3u8',
        title: 'old',
        state: TaskState.failed,
        saveDir: tempDir.path,
        playlistSnapshot: jsonEncode(playlist.toJson()),
        totalSegments: playlist.segmentCount,
        createdAt: now,
        updatedAt: now,
      ),
    );
    await engine.retryTask('old');
    await engine.startTask(
      id: 'fresh',
      request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
      playlist: playlist,
    );
    final retried = (await store.loadTask('old'))!.queueOrder;
    final fresh = (await store.loadTask('fresh'))!.queueOrder;
    // Queue orders come from one monotonic counter, so a retry never jumps
    // ahead of tasks queued after it.
    expect(retried, lessThan(fresh));
    await engine.dispose();
  });

  test('tasks created in the same millisecond keep insertion order', () async {
    server.segments[0] = List.filled(16, 7);
    server.playlist = '''
#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2,
seg0.ts
#EXT-X-ENDLIST
''';
    await server.start();
    final store = InMemoryTaskStore();
    final engine = DownloadEngine(
      store: store,
      config: const EngineConfig(preferMp4: false, taskConcurrency: 1),
      defaultSaveDir: tempDir.path,
    )..setQueueAllowed(false);
    final playlist =
        (await engine.parseForPreview(
          '${server.baseUrl}/index.m3u8',
        ) as MediaParseResult).media;
    final downloading = <String>[];
    final completed = <String>[];
    final sub = engine.events.listen((event) {
      if (event is TaskStateChangedEvent &&
          event.state == TaskState.downloading) {
        downloading.add(event.taskId);
      }
      if (event is TaskCompletedEvent) completed.add(event.taskId);
    });
    const ids = ['t0', 't1', 't2', 't3', 't4'];
    for (final id in ids) {
      await engine.startTask(
        id: id,
        request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
        playlist: playlist,
      );
    }
    // Batch import can create several tasks inside one millisecond; their
    // orders must still be strictly increasing.
    final orders = [
      for (final id in ids) (await store.loadTask(id))!.queueOrder,
    ];
    for (var i = 1; i < orders.length; i++) {
      expect(orders[i], greaterThan(orders[i - 1]));
    }

    engine.setQueueAllowed(true);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (completed.length < ids.length &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(downloading, ids);
    await sub.cancel();
    await engine.dispose();
  });

  test('restore keeps the arranged queue order across a restart', () async {
    server.segments[0] = List.filled(16, 7);
    server.playlist = '''
#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2,
seg0.ts
#EXT-X-ENDLIST
''';
    await server.start();
    final store = InMemoryTaskStore();
    final config = const EngineConfig(
      preferMp4: false,
      taskConcurrency: 1,
    );
    final first = DownloadEngine(
      store: store,
      config: config,
      defaultSaveDir: tempDir.path,
    )..setQueueAllowed(false);
    final playlist =
        (await first.parseForPreview(
          '${server.baseUrl}/index.m3u8',
        ) as MediaParseResult).media;
    for (final id in ['a', 'b', 'c']) {
      await first.startTask(
        id: id,
        request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
        playlist: playlist,
      );
    }
    await first.moveQueuedTask('c', first: true);
    await first.dispose();

    // Restart: the store orders rows by createdAt, which would admit 'a'
    // first and undo the user's arrangement.
    final second = DownloadEngine(
      store: store,
      config: config,
      defaultSaveDir: tempDir.path,
    )..setQueueAllowed(false);
    await second.restoreUnfinished();
    final downloading = <String>[];
    final completed = <String>[];
    final sub = second.events.listen((event) {
      if (event is TaskStateChangedEvent &&
          event.state == TaskState.downloading) {
        downloading.add(event.taskId);
      }
      if (event is TaskCompletedEvent) completed.add(event.taskId);
    });
    second.setQueueAllowed(true);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (completed.length < 3 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(downloading, ['c', 'a', 'b']);
    await sub.cancel();
    await second.dispose();
  });

  test(
    'expired source with changed segment URLs discards old partial files',
    () async {
      server.segments[0] = [1, 2, 3];
      server.segments[1] = [4, 5, 6];
      server.playlist = '''
#EXTM3U
#EXTINF:2,
seg0.ts?token=new
#EXTINF:2,
seg1.ts?token=new
#EXT-X-ENDLIST
''';
      await server.start();
      final old = MediaPlaylist(
        segments: [
          Segment(
            seq: 0,
            url: '${server.baseUrl}/seg0.ts?token=old',
            duration: 2,
          ),
          Segment(
            seq: 1,
            url: '${server.baseUrl}/seg1.ts?token=old',
            duration: 2,
          ),
        ],
        totalDuration: 4,
        mediaSequence: 0,
      );
      final store = InMemoryTaskStore();
      final now = DateTime.now().millisecondsSinceEpoch;
      await store.saveTask(
        EngineTaskRecord(
          id: 'expired',
          url: '${server.baseUrl}/index.m3u8?token=old',
          title: 'clip',
          state: TaskState.failed,
          saveDir: tempDir.path,
          playlistSnapshot: jsonEncode(old.toJson()),
          totalSegments: 2,
          doneSegments: 1,
          downloadedBytes: 3,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await store.saveSegments([
        EngineSegmentRecord(
          taskId: 'expired',
          seq: 0,
          url: old.segments[0].url,
          status: SegmentStatus.done,
          byteSize: 3,
        ),
        EngineSegmentRecord(
          taskId: 'expired',
          seq: 1,
          url: old.segments[1].url,
        ),
      ]);
      final segmentDir = Directory('${tempDir.path}/clip/segments');
      await segmentDir.create(recursive: true);
      await File('${segmentDir.path}/000000.ts').writeAsBytes([9, 9, 9]);
      final engine = DownloadEngine(
        store: store,
        config: const EngineConfig(preferMp4: false),
        defaultSaveDir: tempDir.path,
      );
      final completed = engine.events
          .where((event) => event is TaskCompletedEvent)
          .cast<TaskCompletedEvent>()
          .first
          .timeout(const Duration(seconds: 10));
      await engine.replaceExpiredSource(
        'expired',
        '${server.baseUrl}/index.m3u8?token=new',
      );
      final done = await completed;
      expect(await File(done.outputPath).readAsBytes(), [1, 2, 3, 4, 5, 6]);
      expect(server.segmentRequests[0], 1);
      await engine.dispose();
    },
  );

  test(
    'duplicate titles get a numeric suffix so folders never clash',
    () async {
      final lines = <String>['#EXTM3U', '#EXT-X-TARGETDURATION:2'];
      for (var i = 0; i < 2; i++) {
        server.segments[i] = List.filled(16, i);
        lines.add('#EXTINF:2.0,');
        lines.add('seg$i.ts');
      }
      lines.add('#EXT-X-ENDLIST');
      server.playlist = lines.join('\n');
      await server.start();

      final store = InMemoryTaskStore();
      final engine = DownloadEngine(
        store: store,
        config: const EngineConfig(preferMp4: false),
        defaultSaveDir: tempDir.path,
      );

      final media = (await engine.parseForPreview(
        '${server.baseUrl}/index.m3u8',
      ) as MediaParseResult).media;

      // Subscribe before starting: the broadcast stream would drop events
      // emitted before a listener exists, and these tasks are tiny.
      final completedIds = <String>[];
      final sub = engine.events.listen((e) {
        if (e is TaskCompletedEvent) completedIds.add(e.taskId);
      });

      await engine.startTask(
        id: 'dup-1',
        request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
        playlist: media,
      );
      await engine.startTask(
        id: 'dup-2',
        request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
        playlist: media,
      );
      await engine.startTask(
        id: 'dup-3',
        request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
        playlist: media,
      );

      // Let all three tasks finish so tearDown can remove the temp dir.
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (completedIds.length < 3 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(completedIds, hasLength(3));
      await sub.cancel();

      final t1 = (await store.loadTask('dup-1'))!.title;
      final t2 = (await store.loadTask('dup-2'))!.title;
      final t3 = (await store.loadTask('dup-3'))!.title;
      expect({t1, t2, t3}, hasLength(3), reason: 'titles must be unique');
      // The playlist URL has only generic segments (`index.m3u8`), so each
      // task falls back to a unique host + timestamp default title.
      expect(t1, matches(RegExp(r'^127\.0\.0\.1-\d{8}-\d{8}$')));
      expect(t2, matches(RegExp(r'^127\.0\.0\.1-\d{8}-\d{8}$')));
      expect(t3, matches(RegExp(r'^127\.0\.0\.1-\d{8}-\d{8}$')));

      await engine.dispose();
    },
  );

  test('restoreUnfinished resumes a persisted downloading task', () async {
    final segData = <int, List<int>>{};
    final lines = <String>['#EXTM3U', '#EXT-X-TARGETDURATION:2'];
    for (var i = 0; i < 3; i++) {
      segData[i] = List.filled(32, i + 1);
      lines.add('#EXTINF:2.0,');
      lines.add('seg$i.ts');
    }
    lines.add('#EXT-X-ENDLIST');
    server.segments.addAll(segData);
    server.playlist = lines.join('\n');
    await server.start();

    final store = InMemoryTaskStore();
    final engine = DownloadEngine(
      store: store,
      config: const EngineConfig(preferMp4: false),
      defaultSaveDir: tempDir.path,
    );

    final parseResult = await engine.parseForPreview(
      '${server.baseUrl}/index.m3u8',
    );
    final media = (parseResult as MediaParseResult).media;

    await engine.startTask(
      id: 'task-2',
      request: DownloadRequest(url: '${server.baseUrl}/index.m3u8'),
      playlist: media,
    );

    // Wait for completion first.
    await engine.events
        .where((e) => e is TaskCompletedEvent && e.taskId == 'task-2')
        .first
        .timeout(const Duration(seconds: 30));

    // Simulate restart: mark task as downloading and restore.
    final record = await store.loadTask('task-2');
    record!.state = TaskState.downloading;
    await store.saveTask(record);

    final engine2 = DownloadEngine(
      store: store,
      config: const EngineConfig(preferMp4: false),
      defaultSaveDir: tempDir.path,
    );
    await engine2.restoreUnfinished();

    final completed = await engine2.events
        .where((e) => e is TaskCompletedEvent && e.taskId == 'task-2')
        .first
        .timeout(const Duration(seconds: 30));
    expect(completed, isA<TaskCompletedEvent>());

    await engine.dispose();
    await engine2.dispose();
  });
}
