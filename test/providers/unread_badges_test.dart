import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:stream_mediary/core/l10n/app_localizations.dart';
import 'package:stream_mediary/core/platform/platform_profile.dart';
import 'package:stream_mediary/data/db/app_database.dart';
import 'package:stream_mediary/data/remote/waline_client.dart';
import 'package:stream_mediary/data/repositories/settings_repository.dart';
import 'package:stream_mediary/engine/download_engine.dart';
import 'package:stream_mediary/features/shell/adaptive_shell.dart';
import 'package:stream_mediary/providers/app_providers.dart';
import 'package:stream_mediary/providers/unread_badges.dart';

import '../engine/in_memory_task_store.dart';

/// Unread badges on the navigation shell: downloads that finished since the
/// history tab was last opened, and board comments posted since the board
/// tab was last opened. Both survive a restart until the tab is opened.

WalineComment comment({required String id, required int time, String nick = 'me'}) =>
    WalineComment(
      objectId: id,
      comment: 'body',
      nick: nick,
      insertedAt: DateTime.fromMillisecondsSinceEpoch(time),
    );

class _FixedCompleted extends UnreadCompleted {
  _FixedCompleted(this.initial);
  final int initial;
  @override
  int build() => initial;
}

class _FixedComments extends UnreadComments {
  _FixedComments(this.initial);
  final int initial;
  @override
  int build() => initial;
}

Future<void> settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('UnreadCompleted', () {
    late AppDatabase db;
    late SettingsRepository settings;
    late DownloadEngine engine;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsRepository(db);
      engine = DownloadEngine(store: InMemoryTaskStore());
    });
    tearDown(() async {
      await engine.dispose();
      await db.close();
    });

    ProviderContainer container() {
      final c = ProviderContainer(
        overrides: [
          settingsRepositoryProvider.overrideWithValue(settings),
          downloadEngineProvider.overrideWithValue(engine),
        ],
      );
      c.listen(unreadCompletedProvider, (_, _) {});
      return c;
    }

    test('restores the persisted count after a restart', () async {
      await settings.setHistoryUnreadCompleted(3);
      final c = container();
      addTearDown(c.dispose);
      await settle();
      expect(c.read(unreadCompletedProvider), 3);
    });

    test('clear persists zero so the badge stays gone after a restart',
        () async {
      await settings.setHistoryUnreadCompleted(3);
      final c = container();
      addTearDown(c.dispose);
      await settle();

      await c.read(unreadCompletedProvider.notifier).clear();
      expect(c.read(unreadCompletedProvider), 0);
      expect(await settings.historyUnreadCompleted(), 0);
    });
  });

  group('UnreadComments', () {
    late AppDatabase db;
    late SettingsRepository settings;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsRepository(db);
    });
    tearDown(() => db.close());

    ProviderContainer container({required List<WalineComment> comments}) {
      final c = ProviderContainer(
        overrides: [
          settingsRepositoryProvider.overrideWithValue(settings),
          boardPrefetchProvider.overrideWith(
            (ref) async => WalineCommentPage(
              comments: comments,
              page: 1,
              totalPages: 1,
            ),
          ),
        ],
      );
      // Without a listener Riverpod defers rebuilds; the shell watches this
      // provider in the app.
      c.listen(unreadCommentsProvider, (_, _) {});
      return c;
    }

    test('counts comments newer than the last visit and clears on markSeen',
        () async {
      await settings.setBoardCommentsSeenAt(2000);
      final c = container(comments: [
        comment(id: '1', time: 1000),
        comment(id: '2', time: 3000, nick: 'bob'),
        comment(id: '3', time: 4000, nick: 'carol'),
      ]);
      addTearDown(c.dispose);
      await settle();
      expect(c.read(unreadCommentsProvider), 2);

      await c.read(unreadCommentsProvider.notifier).markSeen();
      await settle();
      expect(c.read(unreadCommentsProvider), 0);
      expect(await settings.boardCommentsSeenAt(), 4000);
    });

    test('first launch treats the existing board as already seen', () async {
      final c = container(comments: [
        comment(id: '1', time: 1000),
        comment(id: '2', time: 3000, nick: 'bob'),
      ]);
      addTearDown(c.dispose);
      await settle();
      expect(c.read(unreadCommentsProvider), 0);
      expect(await settings.boardCommentsSeenAt(), 3000);
    });

    test('comments seen before a restart stay unread-free', () async {
      await settings.setBoardCommentsSeenAt(4000);
      final c = container(comments: [
        comment(id: '1', time: 1000),
        comment(id: '2', time: 3000, nick: 'bob'),
        comment(id: '3', time: 4000, nick: 'carol'),
      ]);
      addTearDown(c.dispose);
      await settle();
      expect(c.read(unreadCommentsProvider), 0);
    });
  });

  testWidgets('shell badges show counts and clear when the tab is opened', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(500, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final router = GoRouter(
      initialLocation: '/settings',
      routes: [
        ShellRoute(
          builder: (context, state, child) =>
              AdaptiveShell(location: state.uri.path, child: child),
          routes: [
            for (final path in ['/history', '/settings'])
              GoRoute(
                path: path,
                builder: (_, _) => const Scaffold(body: SizedBox()),
              ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          unreadCompletedProvider.overrideWith(() => _FixedCompleted(3)),
          unreadCommentsProvider.overrideWith(() => _FixedComments(2)),
        ],
        child: PlatformScope(
          profile: PlatformProfile.desktop,
          child: MaterialApp.router(
            routerConfig: router,
            locale: const Locale('zh'),
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('3'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);

    await tester.tap(find.text('历史'));
    await tester.pump();
    await tester.pump();

    expect(find.text('3'), findsNothing);
    expect(find.text('2'), findsOneWidget);
  });
}
