import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/l10n/app_localizations.dart';
import '../../core/utils/user_error.dart';
import '../../core/platform/platform_profile.dart';
import '../../core/theme/design_tokens.dart';
import '../../engine/download_engine.dart';
import '../../providers/app_providers.dart';

class PlayerPage extends ConsumerStatefulWidget {
  const PlayerPage({
    super.key,
    required this.taskId,
    this.playerFactory,
    this.videoBuilder,
  });

  final String taskId;

  /// Creates the underlying player. Overridable so tests can inject a fake
  /// platform player and assert the close-path resource release.
  final Player Function()? playerFactory;

  /// Creates the video output widget with the platform-selected controls.
  /// Overridable so tests can bypass the native texture pipeline while keeping
  /// the real control overlay and the production controls selection.
  final Widget Function(Player player, VideoControlsBuilder controls)?
  videoBuilder;

  @override
  ConsumerState<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends ConsumerState<PlayerPage> {
  VideoController? _controller;
  String? _error;
  bool _ready = false;
  String? _title;
  StreamSubscription<Playlist>? _playlistSub;
  StreamSubscription<String>? _errorSub;
  Timer? _timeout;
  Player? _player;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<bool>? _completedSub;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  DateTime _lastSave = DateTime.fromMillisecondsSinceEpoch(0);

  /// Captured while the widget is still mounted: riverpod forbids `ref.read`
  /// inside [dispose], and reading it there used to throw before the player
  /// was released — leaving the video (and its audio) running after close.
  DownloadEngine? _engine;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  Future<void> _resolve() async {
    final store = ref.read(engineTaskStoreProvider);
    _engine = ref.read(downloadEngineProvider);
    final task = await store.loadTask(widget.taskId);
    if (!mounted) return;
    // Localizations.of must not run before initState completes.
    final l10n = AppLocalizations.of(context);
    final path = task?.outputPath;

    if (path == null) {
      setState(() => _error = l10n.playerNoOutput);
      return;
    }
    if (!File(path).existsSync()) {
      setState(() => _error = l10n.playerFileMissing);
      return;
    }

    setState(() => _title = task?.title);

    try {
      MediaKit.ensureInitialized();
    } catch (error, stackTrace) {
      // Native playback libraries are unavailable (e.g. widget tests on the
      // host); an injected player factory can still drive the page.
      logUserError('Initialize media kit', error, stackTrace);
      if (widget.playerFactory == null) {
        setState(() => _error = l10n.playerOpenFailed);
        return;
      }
    }
    final player = widget.playerFactory?.call() ?? Player();
    _player = player;
    var restored = false;
    _durationSub = player.stream.duration.listen((duration) {
      _duration = duration;
      if (!restored &&
          duration > Duration.zero &&
          task != null &&
          task.playbackMs > 0 &&
          task.playbackMs < duration.inMilliseconds - 15000) {
        restored = true;
        unawaited(player.seek(Duration(milliseconds: task.playbackMs)));
      }
    });
    _positionSub = player.stream.position.listen((position) {
      _position = position;
      if (DateTime.now().difference(_lastSave) >= const Duration(seconds: 5)) {
        _lastSave = DateTime.now();
        unawaited(
          _engine?.savePlayback(widget.taskId, position, _duration),
        );
      }
    });
    _completedSub = player.stream.completed.listen((completed) {
      if (completed) {
        _position = Duration.zero;
        unawaited(
          _engine?.savePlayback(widget.taskId, Duration.zero, _duration),
        );
      }
    });
    _playlistSub = player.stream.playlist.listen((playlist) {
      if (playlist.medias.isNotEmpty && mounted && !_ready) {
        setState(() => _ready = true);
      }
    });
    _errorSub = player.stream.error.listen((message) {
      logUserError(
        'Open downloaded video',
        StateError(message),
        StackTrace.current,
      );
      if (mounted && !_ready) {
        setState(() => _error = l10n.playerOpenFailed);
      }
    });
    // Give up waiting for a playable stream after 15s.
    _timeout = Timer(const Duration(seconds: 15), () {
      if (mounted && !_ready && _error == null) {
        setState(() => _error = l10n.playerOpenFailed);
      }
    });

    if (widget.videoBuilder == null) {
      _controller = VideoController(player);
    }
    setState(() {});
    unawaited(player.open(Media(path), play: true));
  }

  @override
  void dispose() {
    _timeout?.cancel();
    _playlistSub?.cancel();
    _errorSub?.cancel();
    _positionSub?.cancel();
    _durationSub?.cancel();
    _completedSub?.cancel();
    final player = _player;
    _player = null;
    if (player != null) {
      unawaited(
        _engine?.savePlayback(widget.taskId, _position, _duration),
      );
      unawaited(_releasePlayer(player));
    }
    super.dispose();
  }

  /// Stops playback and releases the native player.
  ///
  /// Every native player command — `stop` and `dispose` included — waits for
  /// the video controller to finish initializing. Closing the page before the
  /// first frame renders would therefore leave both futures pending and the
  /// audio running, so the gate is released first. The bounded waits then make
  /// sure a stuck release cannot keep the player alive either.
  Future<void> _releasePlayer(Player player) async {
    final platform = player.platform;
    if (platform != null && !platform.videoControllerCompleter.isCompleted) {
      platform.videoControllerCompleter.complete();
    }
    try {
      await player.stop().timeout(const Duration(seconds: 2));
    } catch (error, stackTrace) {
      logUserError('Stop player on close', error, stackTrace);
    }
    try {
      await player.dispose().timeout(const Duration(seconds: 5));
    } catch (error, stackTrace) {
      logUserError('Dispose player on close', error, stackTrace);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final profile = context.platformProfile;

    if (_error != null) {
      return Scaffold(
        appBar: AppBar(
          leading: const _PlayerBackButton(),
          title: Text(_title ?? l10n.play),
        ),
        body: _PlayerError(message: _error!),
      );
    }

    final player = _player;
    final controller = _controller;
    if (player == null ||
        (controller == null && widget.videoBuilder == null)) {
      return Scaffold(
        appBar: AppBar(
          leading: const _PlayerBackButton(),
          title: Text(_title ?? l10n.play),
        ),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    // Desktop uses the pointer-driven controls: hover shows the overlay
    // (seek bar + play/pause + volume + fullscreen), moving the mouse out of
    // the video hides it. Touch platforms keep the tap-driven controls.
    final controls = profile.isDesktop
        ? MaterialDesktopVideoControls
        : MaterialVideoControls;
    final video =
        widget.videoBuilder?.call(player, controls) ??
        Video(controller: controller!, controls: controls);
    final controlsTheme = profile.isDesktop
        ? MaterialDesktopVideoControlsTheme(
            normal: _desktopControlsTheme(),
            fullscreen: _desktopControlsTheme(),
            child: video,
          )
        : MaterialVideoControlsTheme(
            normal: _touchControlsTheme(),
            fullscreen: _touchControlsTheme(),
            child: video,
          );

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        shape: const Border(),
        leading: const _PlayerBackButton(),
        title: Text(
          _title ?? l10n.play,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.titleMedium
              ?.copyWith(color: Colors.white),
        ),
      ),
      body: controlsTheme,
    );
  }

  /// Desktop overlay: slim seek bar, play/pause, volume, position and
  /// fullscreen. Shown on mount, auto-hidden when the pointer leaves.
  MaterialDesktopVideoControlsThemeData _desktopControlsTheme() {
    return const MaterialDesktopVideoControlsThemeData(
      visibleOnMount: true,
      playAndPauseOnTap: true,
      hideMouseOnControlsRemoval: true,
      controlsHoverDuration: Duration(seconds: 3),
      seekBarHeight: 3,
      seekBarHoverHeight: 5,
      seekBarContainerHeight: 44,
      seekBarMargin: EdgeInsets.symmetric(horizontal: Spacing.lg),
      seekBarThumbSize: 12,
      seekBarColor: Colors.white24,
      seekBarHoverColor: Colors.white38,
      seekBarPositionColor: Colors.white,
      seekBarBufferColor: Colors.white38,
      seekBarThumbColor: Colors.white,
      buttonBarHeight: 46,
      buttonBarButtonSize: 20,
      buttonBarButtonColor: Colors.white,
      bottomButtonBarMargin: EdgeInsets.symmetric(
        horizontal: Spacing.lg,
        vertical: Spacing.sm,
      ),
    );
  }

  /// Touch overlay: larger targets, shown on mount and toggled by tap.
  MaterialVideoControlsThemeData _touchControlsTheme() {
    return const MaterialVideoControlsThemeData(
      visibleOnMount: true,
      seekBarHeight: 5,
      seekBarContainerHeight: 56,
      seekBarMargin: EdgeInsets.symmetric(horizontal: Spacing.lg),
      seekBarThumbSize: 14,
      seekBarColor: Colors.white24,
      seekBarPositionColor: Colors.white,
      seekBarBufferColor: Colors.white38,
      buttonBarHeight: 56,
      buttonBarButtonSize: 24,
      buttonBarButtonColor: Colors.white,
      bottomButtonBarMargin: EdgeInsets.symmetric(
        horizontal: Spacing.lg,
        vertical: Spacing.sm,
      ),
    );
  }
}

/// Back affordance that returns to history when there is nothing to pop
/// (e.g. the player was opened directly as the initial route).
class _PlayerBackButton extends StatelessWidget {
  const _PlayerBackButton();

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: const Icon(Icons.arrow_back_rounded),
      // Localized tooltip ("Back" / "返回") so the control is discoverable
      // and gives automation a stable accessibility label.
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      onPressed: () {
        final navigator = Navigator.of(context);
        if (navigator.canPop()) {
          navigator.pop();
        } else {
          context.go('/history');
        }
      },
    );
  }
}

class _PlayerError extends StatelessWidget {
  const _PlayerError({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.xxl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: scheme.error.withValues(alpha: 0.10),
                borderRadius: Radii.lgAll,
              ),
              child: Icon(
                Icons.error_outline_rounded,
                size: 30,
                color: scheme.error,
              ),
            ),
            const SizedBox(height: Spacing.xl),
            Text(message, textAlign: TextAlign.center, style: text.bodyMedium),
          ],
        ),
      ),
    );
  }
}
