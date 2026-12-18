import 'dart:async';
import 'dart:io';

import 'package:disk_usage/disk_usage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import '../data/db/app_database.dart';
import '../data/remote/waline_client.dart';
import '../data/repositories/board_cache.dart';
import '../data/repositories/drift_engine_task_store.dart';
import '../data/repositories/settings_repository.dart';
import '../data/repositories/source_repository.dart';
import '../engine/download_engine.dart';
import '../engine/engine_events.dart';
import '../engine/engine_store.dart';
import '../engine/task/task_state.dart';
import '../core/utils/screenshot_mode.dart';
import '../features/update/update_service.dart';
import 'queue_policy_coordinator.dart';
import 'completion_notifications.dart';
import '../core/router/app_router.dart';

/// Singleton application database.
final appDatabaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(db.close);
  return db;
});

final settingsRepositoryProvider = Provider<SettingsRepository>(
  (ref) => SettingsRepository(ref.watch(appDatabaseProvider)),
);

final sourceRepositoryProvider = Provider<SourceRepository>(
  (ref) => SourceRepository(ref.watch(settingsRepositoryProvider)),
);

final engineTaskStoreProvider = Provider<EngineTaskStore>(
  (ref) => DriftEngineTaskStore(ref.watch(appDatabaseProvider)),
);

/// Default save directory resolved per platform.
final defaultSaveDirProvider = FutureProvider<String>((ref) async {
  final settings = ref.watch(settingsRepositoryProvider);
  final configured = await settings.defaultSaveDir();
  if (configured != null && configured.isNotEmpty) return configured;

  if (Platform.isAndroid) {
    // App-specific external dir is user-visible and needs no permission.
    final ext = await getExternalStorageDirectory();
    if (ext != null) return ext.path;
  }

  final dir = await getApplicationDocumentsDirectory();
  return dir.path;
});

/// The download engine, configured from settings.
final downloadEngineProvider = Provider<DownloadEngine>((ref) {
  final store = ref.watch(engineTaskStoreProvider);
  final settings = ref.watch(settingsRepositoryProvider);
  final engine = DownloadEngine(
    store: store,
    // Free-space lookup for the merge pre-flight. disk_usage returns null on
    // platforms it cannot answer for; the engine then skips the pre-flight
    // and relies on write-failure detection.
    freeSpaceQuery: (path) async {
      try {
        return await DiskUsage.freeSpace(path);
      } catch (_) {
        return null;
      }
    },
  );
  ref.onDispose(engine.dispose);

  // Apply persisted settings (concurrency, merge preference, ffmpeg path,
  // default save dir, download proxy) once the database is readable.
  Future.microtask(() async {
    final (
      taskConcurrency,
      segmentConcurrency,
      merge,
      ffmpegPath,
      saveDir,
      sequential,
      proxyHost,
      proxyPort,
    ) = await (
      settings.taskConcurrency(),
      settings.segmentConcurrency(),
      settings.mergePreference(),
      settings.ffmpegPath(),
      ref.read(defaultSaveDirProvider.future),
      settings.flag(SettingsRepository.keySequentialQueue),
      settings.proxyHost(),
      settings.proxyPort(),
    ).wait;
    engine.updateConfig(
      engine.config.copyWith(
        taskConcurrency: sequential ? 1 : taskConcurrency,
        segmentConcurrency: segmentConcurrency,
        preferMp4: merge == 'prefer_mp4',
        ffmpegPath: ffmpegPath,
        proxyHost: proxyHost,
        proxyPort: proxyPort,
      ),
    );
    engine.defaultSaveDir = saveDir;
  });

  return engine;
});

final queuePolicyProvider = Provider<QueuePolicyCoordinator>((ref) {
  final policy = QueuePolicyCoordinator(
    ref.watch(downloadEngineProvider),
    ref.watch(engineTaskStoreProvider),
    ref.watch(settingsRepositoryProvider),
  );
  ref.onDispose(policy.dispose);
  Future.microtask(policy.start);
  return policy;
});

final completionNotificationsProvider = Provider<CompletionNotifications>((
  ref,
) {
  final service = CompletionNotifications(
    ref.watch(downloadEngineProvider),
    ref.watch(engineTaskStoreProvider),
    ref.watch(settingsRepositoryProvider),
    ref.watch(routerProvider),
  );
  ref.onDispose(service.dispose);
  Future.microtask(service.start);
  return service;
});

/// Live task view model surfaced to the UI.
class TaskViewModel {
  const TaskViewModel({
    required this.id,
    required this.title,
    required this.url,
    required this.state,
    this.refererUrl,
    this.saveDir,
    this.doneSegments = 0,
    this.totalSegments = 0,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.bytesPerSecond = 0,
    this.mergeFraction = 0,
    this.outputPath,
    this.errorMsg,
    this.playbackMs = 0,
    this.durationMs = 0,
    this.queueOrder = 0,
    this.diskFull = false,
    required this.createdAt,
  });

  final String id;
  final String title;
  final String url;
  final TaskState state;

  /// Web page the task was imported from (browser extension); null otherwise.
  final String? refererUrl;

  /// Base directory the task saves into; the task folder is `saveDir/title`.
  final String? saveDir;
  final int doneSegments;
  final int totalSegments;
  final int downloadedBytes;
  final int totalBytes;
  final double bytesPerSecond;
  final double mergeFraction;
  final String? outputPath;
  final String? errorMsg;
  final int playbackMs;
  final int durationMs;
  final int queueOrder;
  final int createdAt;

  /// True when the task is paused because the disk filled up. Drives the
  /// "free up space then resume" hint in the downloads list.
  final bool diskFull;

  double get downloadFraction =>
      totalBytes <= 0 ? 0 : downloadedBytes / totalBytes;

  TaskViewModel copyWith({
    TaskState? state,
    String? refererUrl,
    int? doneSegments,
    int? totalSegments,
    int? downloadedBytes,
    int? totalBytes,
    double? bytesPerSecond,
    double? mergeFraction,
    String? outputPath,
    String? errorMsg,
    int? playbackMs,
    int? durationMs,
    int? queueOrder,
    bool? diskFull,
  }) => TaskViewModel(
    id: id,
    title: title,
    url: url,
    state: state ?? this.state,
    refererUrl: refererUrl ?? this.refererUrl,
    saveDir: saveDir,
    doneSegments: doneSegments ?? this.doneSegments,
    totalSegments: totalSegments ?? this.totalSegments,
    downloadedBytes: downloadedBytes ?? this.downloadedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
    mergeFraction: mergeFraction ?? this.mergeFraction,
    outputPath: outputPath ?? this.outputPath,
    errorMsg: errorMsg,
    playbackMs: playbackMs ?? this.playbackMs,
    durationMs: durationMs ?? this.durationMs,
    queueOrder: queueOrder ?? this.queueOrder,
    diskFull: diskFull ?? this.diskFull,
    createdAt: createdAt,
  );
}

/// Notifier maintaining the live map of task view models, fed by both the
/// persisted database stream and engine events.
class TaskListNotifier extends Notifier<Map<String, TaskViewModel>> {
  StreamSubscription<List<Task>>? _dbSub;
  StreamSubscription<EngineEvent>? _eventSub;

  /// Fake task injected in screenshot demo mode (see `screenshot_mode.dart`).
  /// Kept out of the database; re-merged on every rebuild so DB snapshots
  /// never drop it. Null in production builds.
  TaskViewModel? _demoTask;

  /// Seeds a presentation-only task into the list. Screenshot demo mode only.
  void seedDemoTask(TaskViewModel task) {
    _demoTask = task;
    state = {...state, task.id: task};
  }

  @override
  Map<String, TaskViewModel> build() {
    final db = ref.watch(appDatabaseProvider);
    final engine = ref.watch(downloadEngineProvider);

    _dbSub?.cancel();
    _dbSub = db.watchAllTasks().listen((rows) {
      final next = <String, TaskViewModel>{};
      for (final row in rows) {
        // Merge with the live view model instead of replacing it: the
        // database snapshot can lag behind engine events (progress is
        // persisted on a throttle), and speed/merge fraction only exist in
        // memory. A blind rebuild would flash the progress bar back to 0
        // whenever any unrelated saveTask fires.
        final prev = state[row.id];
        final dbModel = TaskViewModel(
          id: row.id,
          title: row.title,
          url: row.url,
          state: TaskState.values[row.status],
          refererUrl: row.refererUrl,
          saveDir: row.saveDir,
          doneSegments: row.doneSegments,
          totalSegments: row.totalSegments,
          downloadedBytes: row.downloadedBytes,
          totalBytes: row.totalBytes,
          outputPath: row.outputPath,
          errorMsg: row.errorMsg,
          playbackMs: row.playbackMs,
          durationMs: row.durationMs,
          queueOrder: row.queueOrder,
          createdAt: row.createdAt,
        );
        if (prev == null) {
          next[row.id] = dbModel;
          continue;
        }
        final active =
            dbModel.state == TaskState.downloading ||
            dbModel.state == TaskState.merging ||
            dbModel.state == TaskState.queued;
        next[row.id] = dbModel.copyWith(
          doneSegments: active && prev.doneSegments > dbModel.doneSegments
              ? prev.doneSegments
              : dbModel.doneSegments,
          downloadedBytes:
              active && prev.downloadedBytes > dbModel.downloadedBytes
              ? prev.downloadedBytes
              : dbModel.downloadedBytes,
          totalBytes: dbModel.totalBytes > 0
              ? dbModel.totalBytes
              : prev.totalBytes,
          bytesPerSecond: active ? prev.bytesPerSecond : 0,
          mergeFraction: dbModel.state == TaskState.merging
              ? prev.mergeFraction
              : 0,
          // copyWith assigns errorMsg unconditionally; keep the DB value.
          errorMsg: dbModel.errorMsg,
          // diskFull is a runtime flag (not persisted); the engine event
          // stream is authoritative, so carry the previous value across a
          // DB rebuild instead of resetting it to false.
          diskFull: prev.diskFull,
        );
      }
      final demo = _demoTask;
      if (demo != null) next[demo.id] = demo;
      state = next;
    });

    _eventSub?.cancel();
    _eventSub = engine.events.listen(_onEngineEvent);

    ref.onDispose(() {
      _dbSub?.cancel();
      _eventSub?.cancel();
    });

    // Restore unfinished tasks on startup.
    Future.microtask(engine.restoreUnfinished);

    // Initial state; the database stream above populates it shortly after.
    // (Reading `state` inside build is illegal in Riverpod 3.)
    return const {};
  }

  void _onEngineEvent(EngineEvent event) {
    final current = state[event.taskId];
    if (current == null) return;

    switch (event) {
      case TaskStateChangedEvent():
        state = {
          ...state,
          event.taskId: current.copyWith(
            state: event.state,
            errorMsg: event.error,
            diskFull: event.diskFull,
          ),
        };
      case ProgressEvent():
        state = {
          ...state,
          event.taskId: current.copyWith(
            doneSegments: event.doneSegments,
            totalSegments: event.totalSegments,
            downloadedBytes: event.downloadedBytes,
            totalBytes: event.totalBytes,
            bytesPerSecond: event.bytesPerSecond,
          ),
        };
      case MergeProgressEvent():
        state = {
          ...state,
          event.taskId: current.copyWith(mergeFraction: event.fraction),
        };
      case TaskCompletedEvent():
        state = {
          ...state,
          event.taskId: current.copyWith(
            state: TaskState.completed,
            outputPath: event.outputPath,
          ),
        };
      case ErrorOccurredEvent():
        state = {
          ...state,
          event.taskId: current.copyWith(errorMsg: event.message),
        };
      case TaskReorderedEvent():
        // Apply the new queue position right away; the database stream
        // confirms it a moment later. Without this the list only re-sorts
        // after the write round-trip, which reads as "nothing happened".
        state = {
          ...state,
          event.taskId: current.copyWith(queueOrder: event.queueOrder),
        };
    }
  }

  /// Detaches the live feeds (database stream and engine events).
  ///
  /// Quitting cancels every in-flight download, which emits a burst of engine
  /// events; the UI must not rebuild from them while the window is going away.
  /// Called from the tray quit hook before the engine is disposed. Idempotent.
  void detach() {
    _dbSub?.cancel();
    _dbSub = null;
    _eventSub?.cancel();
    _eventSub = null;
  }
}

final taskListProvider =
    NotifierProvider<TaskListNotifier, Map<String, TaskViewModel>>(
      TaskListNotifier.new,
    );

/// Waline client for the community board. The server URL is hardcoded in
/// [WalineClient.defaultServerUrl]; there is nothing for users to configure.
final walineClientProvider = Provider<WalineClient>(
  (ref) => WalineClient(serverUrl: WalineClient.defaultServerUrl),
);

/// First page of board comments, fetched once at app startup and written
/// through to the drift cache.
///
/// Shared between the startup prefetch and the board page: opening the page
/// awaits this same future instead of issuing a second request, so the two
/// never duplicate each other. Manual refreshes invalidate it first.
final boardPrefetchProvider = FutureProvider<WalineCommentPage>((ref) async {
  final client = ref.read(walineClientProvider);
  final db = ref.read(appDatabaseProvider);
  final page = await client.fetchComments(page: 1);
  await cacheComments(db, page.comments);
  return page;
});

/// Nickname remembered between board posts.
final boardNickProvider = FutureProvider<String>((ref) async {
  final settings = ref.watch(settingsRepositoryProvider);
  return await settings.boardNick() ?? '';
});

/// App version string from the build metadata (pubspec `version`).
final appVersionProvider = FutureProvider<String>((ref) async {
  final info = await PackageInfo.fromPlatform();
  return info.version;
});

/// Service that checks GitHub releases and installs updates.
final updateServiceProvider = Provider<UpdateService>((ref) {
  final service = UpdateService();
  final settings = ref.watch(settingsRepositoryProvider);
  // Route update traffic through the configured proxy once settings load.
  Future.microtask(() async {
    final (host, port) =
        await (settings.proxyHost(), settings.proxyPort()).wait;
    service.updateProxy(host, port);
  });
  return service;
});

/// Theme mode backed by settings.
final themeModeProvider = NotifierProvider<ThemeModeNotifier, ThemeMode>(
  ThemeModeNotifier.new,
);

class ThemeModeNotifier extends Notifier<ThemeMode> {
  @override
  ThemeMode build() {
    // Screenshot captures force a theme via dart-define.
    final forced = screenshotThemeMode;
    if (forced != null) return forced;
    _load();
    return ThemeMode.system;
  }

  Future<void> _load() async {
    final settings = ref.read(settingsRepositoryProvider);
    final mode = await settings.themeMode();
    if (screenshotThemeMode != null) return;
    state = _parse(mode);
  }

  ThemeMode _parse(String mode) => switch (mode) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  Future<void> set(ThemeMode mode) async {
    state = mode;
    final settings = ref.read(settingsRepositoryProvider);
    await settings.setThemeMode(switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.dark => 'dark',
      _ => 'system',
    });
  }
}

/// App locale backed by settings. Null means "follow the system locale".
final localeProvider = NotifierProvider<LocaleNotifier, Locale?>(
  LocaleNotifier.new,
);

class LocaleNotifier extends Notifier<Locale?> {
  @override
  Locale? build() {
    // Screenshots are captured in Chinese regardless of the host locale.
    if (kScreenshotDemo) return const Locale('zh');
    _load();
    return null;
  }

  Future<void> _load() async {
    final settings = ref.read(settingsRepositoryProvider);
    if (kScreenshotDemo) return;
    state = _parse(await settings.locale());
  }

  Locale? _parse(String value) => switch (value) {
    'zh' => const Locale('zh'),
    'en' => const Locale('en'),
    _ => null,
  };

  /// [languageCode] is 'system', 'zh' or 'en'.
  Future<void> set(String languageCode) async {
    state = _parse(languageCode);
    final settings = ref.read(settingsRepositoryProvider);
    await settings.setLocale(languageCode);
  }
}
