import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/remote/waline_client.dart';
import '../engine/engine_events.dart';
import 'app_providers.dart';

/// Downloads finished since the history tab was last opened.
///
/// The count is persisted so a download that completes while the app is
/// closed (or just before a restart) is still reported after relaunch.
class UnreadCompleted extends Notifier<int> {
  bool _loaded = false;

  @override
  int build() {
    Future.microtask(() async {
      final stored = await ref
          .read(settingsRepositoryProvider)
          .historyUnreadCompleted();
      if (!ref.mounted) return;
      _loaded = true;
      if (stored > 0) await _set(state + stored);
    });
    final sub = ref.watch(downloadEngineProvider).events.listen((event) {
      if (event is TaskCompletedEvent) _set(state + 1);
    });
    ref.onDispose(sub.cancel);
    return 0;
  }

  Future<void> clear() => _set(0);

  Future<void> _set(int value) async {
    if (state == value) return;
    state = value;
    if (!_loaded) return;
    await ref.read(settingsRepositoryProvider).setHistoryUnreadCompleted(value);
  }
}

final unreadCompletedProvider =
    NotifierProvider<UnreadCompleted, int>(UnreadCompleted.new);

/// Epoch ms of the newest board comment the user has seen; null until the
/// board was first opened.
final boardSeenAtProvider = FutureProvider<int?>(
  (ref) => ref.watch(settingsRepositoryProvider).boardCommentsSeenAt(),
);

/// Board comments posted since the board tab was last opened.
///
/// Derived from the shared board prefetch, so it refreshes whenever the
/// board is refetched (startup, manual refresh, periodic poll).
class UnreadComments extends Notifier<int> {
  int _newestAt = 0;

  @override
  int build() {
    final seen = ref.watch(boardSeenAtProvider);
    final comments =
        ref.watch(boardPrefetchProvider).value?.comments ??
        const <WalineComment>[];
    _newestAt = comments.fold(
      0,
      (newest, c) =>
          c.insertedAt.millisecondsSinceEpoch > newest
              ? c.insertedAt.millisecondsSinceEpoch
              : newest,
    );
    if (!seen.hasValue) return 0;
    // First launch: everything already on the board counts as seen.
    if (seen.value == null && comments.isNotEmpty) {
      Future.microtask(() async {
        await ref.read(settingsRepositoryProvider).setBoardCommentsSeenAt(
          _newestAt,
        );
        if (ref.mounted) ref.invalidate(boardSeenAtProvider);
      });
      return 0;
    }
    return comments
        .where((c) => c.insertedAt.millisecondsSinceEpoch > (seen.value ?? 0))
        .length;
  }

  /// Marks every currently known comment as seen.
  Future<void> markSeen() async {
    if (_newestAt <= (ref.read(boardSeenAtProvider).value ?? 0)) return;
    await ref.read(settingsRepositoryProvider).setBoardCommentsSeenAt(
      _newestAt,
    );
    if (ref.mounted) ref.invalidate(boardSeenAtProvider);
  }
}

final unreadCommentsProvider =
    NotifierProvider<UnreadComments, int>(UnreadComments.new);
