/// Normalizes HTTP headers for HLS playlist, key and segment requests.
///
/// Many HLS hosts reject requests that lack a browser-like `User-Agent` or a
/// same-origin `Referer`, either with 403 ("no permission") or by stalling the
/// connection ("nothing happens"). Filling in sensible defaults lets a URL
/// pasted straight into the app work without the user having to discover the
/// exact headers a browser would have sent. Headers explicitly supplied by
/// the caller (or imported from the browser extension) always win.
library;

/// A mainstream desktop browser UA. Downloading is a desktop-first workflow
/// and hosts commonly treat a non-browser client as a bot.
const String defaultUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

String? _sameOrigin(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
  final origin = Uri(scheme: uri.scheme, host: uri.host, port: uri.port);
  return '$origin/';
}

/// Returns [provided] with defaults filled in for any missing `User-Agent`
/// and `Referer`. Header names are matched case-insensitively.
Map<String, String> effectiveHeaders(
  String url,
  Map<String, String> provided,
) {
  var hasUserAgent = false;
  var hasReferer = false;
  final result = <String, String>{};
  provided.forEach((name, value) {
    final lower = name.toLowerCase();
    if (lower == 'user-agent') {
      hasUserAgent = true;
      result['User-Agent'] = value;
    } else if (lower == 'referer') {
      hasReferer = true;
      result['Referer'] = value;
    } else {
      result[name] = value;
    }
  });
  if (!hasUserAgent) result['User-Agent'] = defaultUserAgent;
  if (!hasReferer) {
    final origin = _sameOrigin(url);
    if (origin != null) result['Referer'] = origin;
  }
  return result;
}

/// Same-site `Referer` values to try when a resource is rejected with 401/403.
///
/// The caller's own Referer is always attempted first (see
/// [effectiveHeaders]). Some hosts only accept the playlist's directory or
/// its playback page, so those are offered next.
List<String> refererCandidates(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    return const <String>[];
  }
  final candidates = <String>{};
  final origin = _sameOrigin(url);
  if (origin != null) candidates.add(origin);

  // Build fresh Uris: `replace(query: null)` keeps the original query (which
  // often carries a signed token that must not leak into a Referer).
  Uri clean(String path) => Uri(
    scheme: uri.scheme,
    userInfo: uri.userInfo.isEmpty ? null : uri.userInfo,
    host: uri.host,
    port: uri.port,
    path: path,
  );

  final parts = uri.pathSegments;
  if (parts.length > 1) {
    candidates.add(
      clean('/${parts.sublist(0, parts.length - 1).join('/')}/').toString(),
    );
  }

  final playbackPage = uri.path.replaceFirst(
    RegExp(r'\.(m3u8|png|jpe?g|webp|gif)$', caseSensitive: false),
    '',
  );
  if (playbackPage.isNotEmpty && playbackPage != uri.path) {
    candidates.add(clean(playbackPage).toString());
  }
  return candidates.toList();
}
