import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_mediary/engine/download_engine.dart';
import 'package:stream_mediary/engine/m3u8/playlist.dart';
import 'package:stream_mediary/engine/net/request_headers.dart';
import 'package:stream_mediary/engine/net/segment_downloader.dart';

import 'in_memory_task_store.dart';

void main() {
  group('effectiveHeaders', () {
    test('fills a browser UA and the playback page as Referer', () {
      final headers = effectiveHeaders(
        'https://cableav.video/play/kanav/106538.m3u8',
        const {},
      );
      expect(headers['User-Agent'], contains('Mozilla/5.0'));
      expect(headers['Referer'], 'https://cableav.video/play/kanav/106538');
    });

    test('reuses the same Referer for the generic index.m3u8 name', () {
      final headers = effectiveHeaders(
        'https://cableav.video/play/kanav/index.m3u8',
        const {},
      );
      expect(headers['Referer'], 'https://cableav.video/play/kanav/');
    });

    test('never overrides caller headers regardless of key casing', () {
      final headers = effectiveHeaders(
        'https://cableav.video/a.m3u8',
        const {
          'user-agent': 'CustomAgent/1',
          'referer': 'https://example.com/page',
          'Cookie': 'a=1',
        },
      );
      expect(headers['User-Agent'], 'CustomAgent/1');
      expect(headers['Referer'], 'https://example.com/page');
      expect(headers['Cookie'], 'a=1');
      expect(headers.length, 3);
    });
  });

  group('refererCandidates', () {
    test('offers origin, directory and playback page of a play URL', () {
      final candidates = refererCandidates(
        'https://cableav.video/play/kanav/106538.m3u8',
      );
      expect(
        candidates,
        containsAll([
          'https://cableav.video/',
          'https://cableav.video/play/kanav/',
          'https://cableav.video/play/kanav/106538',
        ]),
      );
    });
  });

  group('protected sources', () {
    late HttpServer server;
    late String base;
    final seenUas = <String?>[];
    final seenReferers = <String?>[];

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      base = 'http://127.0.0.1:${server.port}';
      seenUas.clear();
      seenReferers.clear();
      server.listen((request) {
        seenUas.add(request.headers.value('user-agent'));
        seenReferers.add(request.headers.value('referer'));
        final path = request.uri.path;
        if (path == '/play/kanav/index.m3u8') {
          final referer = request.headers.value('referer') ?? '';
          // Reject the default playback-page Referer so the fallback to the
          // site root is exercised.
          final accepted = referer == '$base/';
          if (!accepted) {
            request.response.statusCode = 403;
          } else {
            request.response
              ..statusCode = 200
              ..headers.contentType = ContentType(
                'application',
                'vnd.apple.mpegurl',
              )
              ..write(
                '#EXTM3U\n'
                '#EXTINF:2.0,\n'
                'seg0.ts\n'
                '#EXT-X-ENDLIST\n',
              );
          }
        } else if (path == '/seg0.ts') {
          request.response
            ..statusCode = 200
            ..add(List<int>.filled(16, 3));
        } else {
          request.response.statusCode = 404;
        }
        request.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('parseForPreview retries 403 with a same-site Referer', () async {
      final engine = DownloadEngine(store: InMemoryTaskStore());
      try {
        final result = await engine.parseForPreview(
          '$base/play/kanav/index.m3u8',
        );
        expect(result, isA<MediaParseResult>());
        expect((result as MediaParseResult).media.segments.length, 1);
        expect(seenReferers.length, greaterThan(1));
        expect(seenReferers, contains('$base/'));
        expect(seenUas.first, contains('Mozilla/5.0'));
      } finally {
        await engine.dispose();
      }
    });

    test('segment downloads carry a browser UA and a Referer', () async {
      final target = File(
        '${Directory.systemTemp.path}/headers_seg_'
        '${DateTime.now().microsecondsSinceEpoch}.ts',
      );
      try {
        final result = await SegmentDownloader().download(
          '$base/seg0.ts',
          targetFile: target,
        );
        expect(result.success, isTrue);
        expect(seenUas.single, contains('Mozilla/5.0'));
        expect(seenReferers.single, '$base/seg0.ts');
      } finally {
        if (target.existsSync()) await target.delete();
      }
    });
  });

  test('relative segments resolve against the final redirected URI', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((request) {
      final response = request.response;
      if (request.uri.path == '/entry.m3u8') {
        response
          ..statusCode = 302
          ..headers.set('Location', '/sub/index.m3u8')
          ..close();
      } else if (request.uri.path == '/sub/index.m3u8') {
        response
          ..statusCode = 200
          ..headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          )
          ..write('#EXTM3U\n#EXTINF:2.0,\nseg0.ts\n#EXT-X-ENDLIST\n')
          ..close();
      } else {
        response.statusCode = 404;
        response.close();
      }
    });
    final engine = DownloadEngine(store: InMemoryTaskStore());
    try {
      final result = await engine.parseForPreview('$base/entry.m3u8');
      final media = (result as MediaParseResult).media;
      expect(media.segments.single.url, '$base/sub/seg0.ts');
    } finally {
      await engine.dispose();
      await server.close(force: true);
    }
  });
}
