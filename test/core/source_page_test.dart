import 'package:flutter_test/flutter_test.dart';
import 'package:stream_mediary/core/utils/source_page.dart';

void main() {
  test('derives the playback page from a playlist URL', () {
    expect(
      sourcePageUrl(
        'https://cableav.video/play/kanav/106538.m3u8',
        refererUrl: 'https://cableav.video/',
      ),
      'https://cableav.video/play/kanav/106538',
    );
  });

  test('keeps an explicit referer when it is a concrete page', () {
    expect(
      sourcePageUrl(
        'https://cableav.video/play/kanav/106538.m3u8',
        refererUrl: 'https://cableav.video/watch/106538?from=home',
      ),
      'https://cableav.video/watch/106538?from=home',
    );
  });

  test('derives a page for manually added tasks without a referer', () {
    expect(
      sourcePageUrl('https://example.com/series/s01/e03/index.m3u8'),
      'https://example.com/series/s01/e03/',
    );
  });

  test('drops query and fragment from the derived page', () {
    expect(
      sourcePageUrl(
        'https://example.com/play/42.m3u8?token=abc#frag',
        refererUrl: 'https://example.com/',
      ),
      'https://example.com/play/42',
    );
  });

  test('returns null for an invalid download URL and unhelpful referer', () {
    expect(
      sourcePageUrl('not a url', refererUrl: 'https://example.com/'),
      isNull,
    );
  });
}
