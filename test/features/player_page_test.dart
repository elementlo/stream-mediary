import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:media_kit_video/src/utils/dispose_safe_notifer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'package:stream_mediary/core/l10n/app_localizations.dart';
import 'package:stream_mediary/core/platform/platform_profile.dart';
import 'package:stream_mediary/engine/download_engine.dart';
import 'package:stream_mediary/engine/engine_store.dart';
import 'package:stream_mediary/engine/task/task_state.dart';
import 'package:stream_mediary/features/player/player_page.dart';
import 'package:stream_mediary/providers/app_providers.dart';

import '../engine/in_memory_task_store.dart';

/// Regression suite for the built-in player page.
///
/// Covers the close-path resource release (stop + dispose must run even when
/// the page is closed before the first frame renders) and the desktop control
/// overlay (seek bar + buttons, hidden when the pointer leaves the video).
void main() {
  late InMemoryTaskStore store;
  late DownloadEngine engine;
  late Directory tempDir;
  late File videoFile;

  setUp(() async {
    store = InMemoryTaskStore();
    engine = DownloadEngine(store: store);
    tempDir = await Directory.systemTemp.createTemp('mediary_player_test');
    videoFile = File('${tempDir.path}/clip.mp4');
    await videoFile.writeAsBytes([0, 1, 2, 3]);
    final now = DateTime.now().millisecondsSinceEpoch;
    await store.saveTask(
      EngineTaskRecord(
        id: 't1',
        url: 'http://media.example/index.m3u8',
        title: 'clip',
        state: TaskState.completed,
        saveDir: tempDir.path,
        outputPath: videoFile.path,
        createdAt: now,
        updatedAt: now,
      ),
    );
  });

  tearDown(() async {
    await engine.dispose();
    await tempDir.delete(recursive: true);
  });

  Widget harness(Widget child, {PlatformProfile? profile}) {
    return ProviderScope(
      overrides: [
        engineTaskStoreProvider.overrideWithValue(store),
        downloadEngineProvider.overrideWithValue(engine),
      ],
      child: PlatformScope(
        profile: profile ?? PlatformProfile.desktop,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: child,
        ),
      ),
    );
  }

  group('PlayerPage resource release', () {
    testWidgets('closing the page stops and disposes the player', (
      tester,
    ) async {
      final fake = _FakePlatformPlayer();
      await tester.pumpWidget(
        harness(
          PlayerPage(
            taskId: 't1',
            playerFactory: () => Player(platformPlayer: fake),
            videoBuilder: _fakeVideo,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(fake.opened, isTrue);
      expect(fake.stopped, isFalse);
      expect(fake.disposed, isFalse);

      // Let the overlay's auto-hide timer fire before closing: media_kit does
      // not cancel it on dispose, so it must not outlive the test.
      await tester.pump(const Duration(seconds: 4));

      // Close the page: the player must be stopped (silence) and disposed.
      await tester.pumpWidget(harness(const SizedBox.shrink()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(fake.stopped, isTrue);
      expect(fake.disposed, isTrue);
      expect(fake.stopBeforeDispose, isTrue);
    });

    testWidgets('closing before the first frame still releases the player', (
      tester,
    ) async {
      // The video controller is attached but never finishes initializing,
      // mimicking a close while the native texture is still being created.
      // Every native command waits on that gate, so the release path must
      // open it instead of hanging with the audio still running.
      final fake = _FakePlatformPlayer()..videoControllerNeverReady = true;
      await tester.pumpWidget(
        harness(
          PlayerPage(
            taskId: 't1',
            playerFactory: () => Player(platformPlayer: fake),
            videoBuilder: _fakeVideo,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));

      await tester.pumpWidget(harness(const SizedBox.shrink()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(fake.stopped, isTrue);
      expect(fake.disposed, isTrue);
    });

    testWidgets('playback position is persisted on close', (tester) async {
      final fake = _FakePlatformPlayer();
      await tester.pumpWidget(
        harness(
          PlayerPage(
            taskId: 't1',
            playerFactory: () => Player(platformPlayer: fake),
            videoBuilder: _fakeVideo,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      fake.emitPosition(const Duration(seconds: 42));
      fake.emitDuration(const Duration(minutes: 10));
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));

      await tester.pumpWidget(harness(const SizedBox.shrink()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final saved = await store.loadTask('t1');
      expect(saved!.playbackMs, const Duration(seconds: 42).inMilliseconds);
      expect(saved.durationMs, const Duration(minutes: 10).inMilliseconds);
    });
  });

  group('PlayerPage control overlay', () {
    testWidgets('desktop shows seek bar and buttons, hides on pointer exit', (
      tester,
    ) async {
      final fake = _FakePlatformPlayer();
      await tester.pumpWidget(
        harness(
          PlayerPage(
            taskId: 't1',
            playerFactory: () => Player(platformPlayer: fake),
            videoBuilder: _fakeVideo,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();

      // The overlay is visible on mount: seek bar + play/pause + volume +
      // fullscreen + position indicator.
      expect(find.byType(MaterialDesktopSeekBar), findsOneWidget);
      expect(find.byType(MaterialDesktopPlayOrPauseButton), findsOneWidget);
      expect(find.byType(MaterialDesktopVolumeButton), findsOneWidget);
      expect(find.byType(MaterialDesktopFullscreenButton), findsOneWidget);
      expect(find.byType(MaterialDesktopPositionIndicator), findsOneWidget);

      // Moving the pointer out of the video hides the overlay. The buttons
      // stay mounted until the fade-out finishes, so pump past it.
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(tester.getCenter(find.byType(_ControlsOnlyVideo)));
      await tester.pump();
      await gesture.moveTo(const Offset(-100, -100));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(MaterialDesktopSeekBar), findsNothing);
      expect(find.byType(MaterialDesktopPlayOrPauseButton), findsNothing);

      await tester.pumpWidget(harness(const SizedBox.shrink()));
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('touch platforms keep the tap-driven controls', (tester) async {
      final fake = _FakePlatformPlayer();
      await tester.pumpWidget(
        harness(
          PlayerPage(
            taskId: 't1',
            playerFactory: () => Player(platformPlayer: fake),
            videoBuilder: _fakeVideo,
          ),
          profile: PlatformProfile.material,
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.byType(MaterialSeekBar), findsOneWidget);
      expect(find.byType(MaterialPlayOrPauseButton), findsOneWidget);
      expect(find.byType(MaterialDesktopSeekBar), findsNothing);

      await tester.pumpWidget(harness(const SizedBox.shrink()));
      await tester.pump(const Duration(seconds: 4));
    });
  });
}

/// Builds a [Video] widget whose state renders only the controls overlay,
/// bypassing the native texture pipeline while keeping the real control
/// widgets under test.
Widget _fakeVideo(Player player, VideoControlsBuilder controls) {
  return _ControlsOnlyVideo(
    controller: _StubVideoController(player),
    controls: controls,
  );
}

/// A [VideoController] stub that skips the native texture pipeline entirely.
/// The fake [VideoState] below renders only the controls overlay, so no
/// platform video controller is ever needed.
class _StubVideoController implements VideoController {
  _StubVideoController(this.player);

  @override
  final Player player;

  @override
  final platform = Completer<PlatformVideoController>();

  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);

  @override
  final id = ValueNotifier<int?>(null);

  @override
  final rect = ValueNotifier<Rect?>(null);

  @override
  Future<void> setSize({int? width, int? height}) async {}

  @override
  Future<void> get waitUntilFirstFrameRendered async {}
}


/// A [Video] subclass whose state skips the texture and renders only the
/// controls overlay, so widget tests can exercise the real control widgets.
class _ControlsOnlyVideo extends Video {
  const _ControlsOnlyVideo({required super.controller, super.controls});

  @override
  VideoState createState() => _ControlsOnlyVideoState();
}

class _ControlsOnlyVideoState extends VideoState {
  final _contextNotifier = DisposeSafeNotifier<BuildContext?>(null);
  final _params = ValueNotifier<VideoViewParameters>(
    VideoViewParameters(
      width: null,
      height: null,
      fit: BoxFit.contain,
      fill: const Color(0xFF000000),
      alignment: Alignment.center,
      aspectRatio: null,
      filterQuality: FilterQuality.low,
      controls: null,
      subtitleViewConfiguration: const SubtitleViewConfiguration(),
    ),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _params.value = _params.value.copyWith(controls: widget.controls);
  }

  @override
  void dispose() {
    _contextNotifier.dispose();
    _params.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _contextNotifier.value ??= context;
    return VideoStateInheritedWidget(
      state: this,
      contextNotifier: _contextNotifier,
      videoViewParametersNotifier: _params,
      child: ValueListenableBuilder<VideoViewParameters>(
        valueListenable: _params,
        builder: (context, params, _) {
          final controls = params.controls;
          if (controls == null) return const SizedBox.shrink();
          return controls(this);
        },
      ),
    );
  }
}

/// In-memory [PlatformPlayer] that records lifecycle calls without touching
/// libmpv, so the page's release path can be asserted in widget tests.
class _FakePlatformPlayer extends PlatformPlayer {
  _FakePlatformPlayer() : super(configuration: const PlayerConfiguration()) {
    completer.complete();
    // Mirrors what `VideoController(player)` does in production: attaching a
    // video output makes every native command wait for its initialization.
    isVideoControllerAttached = true;
  }

  bool opened = false;
  bool stopped = false;
  bool disposed = false;
  bool stopBeforeDispose = false;

  /// When true, [waitForVideoControllerInitializationIfAttached] never
  /// completes — the page must still stop and dispose the player.
  bool videoControllerNeverReady = false;

  void emitPosition(Duration position) {
    state = state.copyWith(position: position);
    positionController.add(position);
  }

  void emitDuration(Duration duration) {
    state = state.copyWith(duration: duration);
    durationController.add(duration);
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    opened = true;
    final medias = playable is Media
        ? [playable]
        : playable is Playlist
            ? playable.medias
            : <Media>[];
    state = state.copyWith(playlist: Playlist(medias), playing: play);
    playlistController.add(Playlist(medias));
    if (play) {
      playingController.add(true);
    }
  }

  @override
  Future<void> stop() async {
    stopped = true;
    state = state.copyWith(playing: false, position: Duration.zero);
    playingController.add(false);
    positionController.add(Duration.zero);
  }

  @override
  Future<void> play() async {
    state = state.copyWith(playing: true);
    playingController.add(true);
  }

  @override
  Future<void> pause() async {
    state = state.copyWith(playing: false);
    playingController.add(false);
  }

  @override
  Future<void> playOrPause() async {
    state = state.copyWith(playing: !state.playing);
    playingController.add(state.playing);
  }

  @override
  Future<void> seek(Duration duration) async {
    state = state.copyWith(position: duration);
    positionController.add(duration);
  }

  @override
  Future<void> setVolume(double volume) async {
    state = state.copyWith(volume: volume);
    volumeController.add(volume);
  }

  @override
  Future<void> dispose() async {
    stopBeforeDispose = stopped;
    disposed = true;
    await super.dispose();
  }

  @override
  Future<int> get handle async => 0;

  @override
  Future<void> get waitForVideoControllerInitializationIfAttached {
    if (videoControllerNeverReady) {
      return Completer<void>().future;
    }
    return super.waitForVideoControllerInitializationIfAttached;
  }
}