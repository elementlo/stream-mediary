/// Derives the concrete web page a downloaded HLS stream came from.
///
/// Browser-extension deep links carry the page URL as `referer`, but some
/// integrations only send the site root. When that happens the page is
/// recovered from the playlist URL by dropping its playlist/disguise
/// extension (e.g. `/play/kanav/106538.m3u8` -> `/play/kanav/106538`).
library;

const Set<String> _genericNames = {
  'index',
  'master',
  'media',
  'playlist',
  'main',
  'stream',
  'video',
  'hls',
  'manifest',
  'play',
  'player',
};

final RegExp _playlistExtension = RegExp(
  r'\.(m3u8|png|jpe?g|webp|gif)$',
  caseSensitive: false,
);

/// Returns the most specific source page for [downloadUrl].
///
/// An explicit [refererUrl] wins when it points to an actual page rather than
/// the site root. Otherwise the page is derived from [downloadUrl]; `null` is
/// returned when neither yields a usable http(s) URL.
String? sourcePageUrl(String downloadUrl, {String? refererUrl}) {
  final referer = refererUrl?.trim();
  if (referer != null && referer.isNotEmpty) {
    final uri = Uri.tryParse(referer);
    if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
      final path = uri.path;
      if (path.isNotEmpty && path != '/') return referer;
    }
  }

  final uri = Uri.tryParse(downloadUrl);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
  final parts = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (parts.isEmpty) return null;

  final last = parts.removeLast();
  final name = last.replaceFirst(_playlistExtension, '');
  // A generic playlist name carries no page identity: use its parent
  // directory when one exists, otherwise keep the bare name.
  final generic = name.isEmpty || _genericNames.contains(name.toLowerCase());
  final useParent = generic && parts.isNotEmpty;
  final path = useParent
      ? '/${parts.join('/')}/'
      : '/${[...parts, name].join('/')}';
  // Build a fresh Uri: `replace(query: null)` keeps the original query, and
  // `query: ''` leaves a stray `?#`. A clean origin-only Uri drops both.
  return Uri(
    scheme: uri.scheme,
    userInfo: uri.userInfo.isEmpty ? null : uri.userInfo,
    host: uri.host,
    port: uri.port,
    path: path,
  ).toString();
}
