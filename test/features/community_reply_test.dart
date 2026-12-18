import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:stream_mediary/core/l10n/app_localizations.dart';
import 'package:stream_mediary/core/platform/platform_profile.dart';
import 'package:stream_mediary/data/db/app_database.dart';
import 'package:stream_mediary/data/remote/waline_client.dart';
import 'package:stream_mediary/features/community/community_page.dart';
import 'package:stream_mediary/providers/app_providers.dart';

/// Regression suite for nested message-board replies.
///
/// Waline drops replies whose `rid` points at another reply, so the app must
/// send the thread root as `rid` and the direct parent as `pid`, then render
/// the @mention from `pid`.

/// Restores the real dart:io HttpClient inside a zone. flutter_test installs
/// a global mock (every request returns 400) once any testWidgets runs;
/// HttpOverrides.runZoned without a factory falls back to that mock, and a
/// factory calling `HttpClient()` recurses into itself. An empty subclass
/// inherits the base createHttpClient, which builds the real client.
class _RealHttpOverrides extends HttpOverrides {}

void main() {
  WalineComment comment({
    required String id,
    Object? rid,
    Object? pid,
    String nick = 'n',
  }) =>
      WalineComment.fromJson({
        'objectId': id,
        'nick': nick,
        'comment': '<p>body</p>',
        'time': 1796914170000,
        'rid': ?rid,
        'pid': ?pid,
      });

  group('WalineComment / walineRootId', () {
    test('parses pid and rid as strings regardless of JSON type', () {
      final c = comment(id: '22', rid: 21, pid: 20);
      expect(c.rid, '21');
      expect(c.pid, '20');
    });

    test('walks a reply chain up to the root comment', () {
      final root = comment(id: '20', nick: '666');
      final reply = comment(id: '21', rid: '20', pid: '20', nick: 'y yyy');
      final nested = comment(id: '22', rid: '21', pid: '21', nick: '上天');
      expect(walineRootId(nested, [root, reply, nested]), '20');
    });

    test('uses the given rid when the ancestor is not loaded', () {
      final nested = comment(id: '22', rid: '21', pid: '21');
      expect(walineRootId(nested, [nested]), '21');
    });

    test('returns the target itself for a top-level comment', () {
      final root = comment(id: '20');
      expect(walineRootId(root, [root]), '20');
    });

    test('does not loop forever on a rid cycle', () {
      final a = comment(id: 'a', rid: 'b');
      final b = comment(id: 'b', rid: 'a');
      expect(walineRootId(a, [a, b]), 'b');
    });
  });

  group('WalineClient.postComment', () {
    late HttpServer server;
    late Map<String, dynamic> received;

    // testWidgets elsewhere in this file installs flutter_test's mock
    // HttpClient globally (every request returns 400); run these against
    // the real loopback server inside a zone with real HTTP.
    Future<T> withRealHttp<T>(Future<T> Function() body) =>
        HttpOverrides.runWithHttpOverrides(body, _RealHttpOverrides());

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      received = {};
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        received = jsonDecode(body) as Map<String, dynamic>;
        request.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'errno': 0,
            'data': {
              'objectId': 23,
              'nick': received['nick'],
              'comment': '<p>x</p>',
              'time': 1796914170000,
              'rid': received['rid'],
              'pid': received['pid'],
            },
          }));
        await request.response.close();
      });
    });

    tearDown(() async {
      await server.close();
    });

    test('sends root rid and direct parent pid for nested replies', () async {
      await withRealHttp(() async {
        final client = WalineClient(
          serverUrl: 'http://127.0.0.1:${server.port}',
        );
        await client.postComment(
          content: 'x',
          nick: '上天',
          rid: '20',
          pid: '21',
        );
        expect(received['rid'], '20');
        expect(received['pid'], '21');
        expect(received['url'], '/mediary');
      });
    });

    test('omits rid/pid for a new top-level post', () async {
      await withRealHttp(() async {
        final client = WalineClient(
          serverUrl: 'http://127.0.0.1:${server.port}',
        );
        await client.postComment(content: 'x', nick: '上天');
        expect(received.containsKey('rid'), isFalse);
        expect(received.containsKey('pid'), isFalse);
      });
    });
  });

  testWidgets('nested reply shows @mention of its direct parent', (tester) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);

    final root = comment(id: '20', nick: '666');
    final reply = comment(id: '21', rid: '20', pid: '20', nick: 'y yyy');
    final nested = comment(id: '22', rid: '20', pid: '21', nick: '上天');
    final page = WalineCommentPage(
      comments: [root, reply, nested],
      page: 1,
      totalPages: 1,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          boardNickProvider.overrideWith((ref) async => ''),
          boardPrefetchProvider.overrideWith((ref) async => page),
        ],
        child: PlatformScope(
          profile: PlatformProfile.desktop,
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: const CommunityPage(),
          ),
        ),
      ),
    );

    final expand = find.text('2 条回复');
    for (var i = 0; i < 10 && expand.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(expand, findsOneWidget, reason: 'reply thread did not load');
    await tester.tap(expand);
    await tester.pump();

    // The first reply targets the root; the nested one targets that reply.
    expect(find.text('@666'), findsOneWidget);
    expect(find.text('@y yyy'), findsOneWidget);
  });
}
