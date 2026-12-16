// Independent Dart port of BiliBTR's node race and ordered Range scheduler.
// See BTR-NOTICE.md. Never take an upstream address from an HTTP request.
import 'dart:async';
import 'dart:convert' show latin1;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

const _kib = 1024;
const _mib = 1024 * _kib;

/// How long to stay on one lane after HTTP 412/429. Only a numeric
/// `Retry-After` is honoured, and only within sane limits.
Duration throttleWindow(String? retryAfter) {
  final seconds = int.tryParse(retryAfter?.trim() ?? '');
  return Duration(seconds: seconds == null ? 120 : seconds.clamp(60, 300));
}

bool _isFuture(DateTime? time) => time?.isAfter(DateTime.now()) ?? false;

List<Uri> signedMirrors(Iterable<String> urls) {
  final byHost = <String, Uri>{};
  for (final raw in urls) {
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        !(uri.host == 'upos-hz-mirrorakam.akamaized.net' ||
            (uri.host.startsWith('upos-') &&
                uri.host.endsWith('.bilivideo.com')))) {
      continue;
    }
    byHost.putIfAbsent(uri.host, () => uri);
  }
  return byHost.values.take(4).toList();
}

/// When a signed URL stops working: `deadline` or `expires`, in seconds.
DateTime? parseUrlDeadline(Uri uri) {
  final Map<String, String> query;
  try {
    query = uri.queryParameters;
  } catch (_) {
    return null; // malformed percent encoding
  }
  for (final name in const ['deadline', 'expires']) {
    final seconds = int.tryParse(query[name] ?? '');
    if (seconds != null && seconds > 0 && seconds < 1 << 40) {
      return DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    }
  }
  return null;
}

/// URLs without a deadline never count as expired.
bool isUrlExpired(
  Uri uri, {
  DateTime? now,
  Duration margin = const Duration(seconds: 30),
}) {
  final deadline = parseUrlDeadline(uri);
  return deadline != null &&
      !deadline.isAfter((now ?? DateTime.now()).add(margin));
}

bool isAnyOriginExpired(
  Iterable<String> urls, {
  DateTime? now,
  Duration margin = const Duration(seconds: 30),
}) => urls.any((url) {
  final uri = Uri.tryParse(url);
  return uri != null && isUrlExpired(uri, now: now, margin: margin);
});

/// Picks signed URLs which mpv can open without the local server.
///
/// Akamai rejects open-ended ranges and mpv applies its request size to both
/// tracks, so a single Akamai track requires [boundedRanges] for the pair.
/// If the native player has no bounded request support (e.g. iOS), exclude
/// Akamai entirely. Returns null if a needed track has no usable URL left.
({String video, String? audio, bool boundedRanges})? selectDirectFallback({
  required String videoSource,
  required List<String> videoOrigins,
  required String? audioSource,
  required List<String> audioOrigins,
  required bool audioOnly,
  bool nativeBoundedRanges = true,
  bool Function(Uri)? allowOrigin,
  DateTime? now,
}) {
  bool isAkamai(Uri uri) => uri.host.endsWith('.akamaized.net');

  // The sources are what mpv would have opened without BTR. Everything else
  // has to pass the same host check as for BTR.
  List<String> usable(String source, List<String> origins) =>
      {
        source,
        ...origins.where((url) => signedMirrors([url]).isNotEmpty),
      }.where((url) {
        final uri = Uri.tryParse(url);
        return uri != null &&
            (uri.isScheme('https') || uri.isScheme('http')) &&
            uri.host.isNotEmpty &&
            (nativeBoundedRanges || !isAkamai(uri)) &&
            !isUrlExpired(uri, now: now) &&
            (allowOrigin?.call(uri) ?? true);
      }).toList();

  String? pick(List<String> urls, {required bool akamai}) {
    for (final url in urls) {
      if (isAkamai(Uri.parse(url)) == akamai) return url;
    }
    return null;
  }

  final videos = usable(videoSource, videoOrigins);
  if (audioSource == null || audioSource.isEmpty) {
    if (videos.isEmpty) return null;
    final video = pick(videos, akamai: false) ?? videos.first;
    return (
      video: video,
      audio: null,
      boundedRanges: isAkamai(Uri.parse(video)),
    );
  }
  final audios = usable(audioSource, audioOrigins);
  if (audios.isEmpty) return null;
  if (audioOnly) {
    // The video is not opened, so it may well have expired.
    final audio = pick(audios, akamai: false) ?? audios.first;
    return (
      video: videos.firstOrNull ?? videoSource,
      audio: audio,
      boundedRanges: isAkamai(Uri.parse(audio)),
    );
  }
  if (videos.isEmpty) return null;
  for (final akamai in const [false, true]) {
    final video = pick(videos, akamai: akamai);
    final audio = pick(audios, akamai: akamai);
    if (video != null && audio != null) {
      return (video: video, audio: audio, boundedRanges: akamai);
    }
  }
  return (video: videos.first, audio: audios.first, boundedRanges: true);
}

/// Automatic recovery per video. Reopening the same video does not refill it,
/// otherwise an unplayable one would be refreshed forever.
class BtrRecoveryQuota {
  static const maxRefreshes = 2;
  static const cooldown = Duration(seconds: 15);
  String? _video;
  int _refreshes = 0;
  DateTime? _lastRefresh;
  bool _usedFallback = false;

  void select(String video) {
    if (video == _video) return;
    _video = video;
    _refreshes = 0;
    _lastRefresh = null;
    _usedFallback = false;
  }

  bool tryRefresh({DateTime? now}) {
    now ??= DateTime.now();
    if (_refreshes >= maxRefreshes ||
        (_lastRefresh != null && now.difference(_lastRefresh!) < cooldown)) {
      return false;
    }
    _refreshes++;
    _lastRefresh = now;
    return true;
  }

  bool tryFallback() {
    if (_usedFallback) return false;
    return _usedFallback = true;
  }
}

class _Score {
  double rate = 0;
  DateTime? measured;
  DateTime? retryAfter;
  // Kept apart: a sibling lane finishing late must not lift a rate limit.
  DateTime? throttledUntil;
  bool get cooling => _isFuture(retryAfter) || _isFuture(throttledUntil);
  double get weight => cooling
      ? -1
      : (measured != null &&
            DateTime.now().difference(measured!) < const Duration(minutes: 5))
      ? rate
      : 0;

  void sample(double speed) {
    rate = weight > 0 ? rate * 0.6 + speed * 0.4 : speed;
    measured = DateTime.now();
    retryAfter = null;
  }
}

class _FetchFailure implements Exception {
  final int statusCode;
  final String? retryAfter;
  _FetchFailure(this.statusCode, this.retryAfter);

  bool get rateLimited => statusCode == 429 || statusCode == 412;
  bool get denied => statusCode == 403 || statusCode == 410;
}

class _Cancelled implements Exception {
  const _Cancelled();
}

/// Stops work at once. Hooks run synchronously and at most once.
class _CancelToken {
  final _hooks = <void Function()>{};
  bool _cancelled = false;
  bool get cancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final hooks = _hooks.toList();
    _hooks.clear();
    for (final hook in hooks) {
      hook();
    }
  }

  /// Returns a function which removes [hook] again.
  void Function() onCancel(void Function() hook) {
    if (_cancelled) {
      hook();
    } else {
      _hooks.add(hook);
    }
    return () => _hooks.remove(hook);
  }

  /// The result of [work], or [_Cancelled] without waiting for it.
  Future<T> race<T>(Future<T> work) {
    final result = Completer<T>();
    final remove = onCancel(() {
      if (!result.isCompleted) result.completeError(const _Cancelled());
    });
    work.then<void>(
      (value) {
        remove();
        if (!result.isCompleted) result.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        remove();
        if (!result.isCompleted) result.completeError(error, stack);
      },
    );
    return result.future;
  }
}

/// One upstream request for one piece.
class _Attempt extends _CancelToken {
  final int size;
  final _watch = Stopwatch()..start();
  int received = 0;
  _Attempt(this.size);

  /// Time spent waiting for a free slot does not count.
  void begin() => _watch.reset();
  Duration get elapsed => _watch.elapsed;
  double get rate => received * 1000000 / max(_watch.elapsedMicroseconds, 1);

  /// Late, and not about to finish at its present rate either. A timer may
  /// fire marginally early, hence the tolerance.
  bool isLate(Duration delay) =>
      elapsed >= delay * 0.95 &&
      (received == 0 ||
          (size - received) * 2000000 / rate > delay.inMicroseconds);
}

class _Block {
  final Uint8List data;
  final int total;
  final Uri origin;
  final double rate;
  final String? strongTag;
  _Block(this.data, this.total, this.origin, this.rate, this.strongTag);
}

class _Track {
  final List<Uri> urls;
  final int bitrate;
  final bool audio;
  int? total;
  int? nextOffset;
  Uri? selected;
  // Register only one API-provided signed DASH representation per track.
  // Cloud providers can assign different opaque ETags to the same file.
  final _strongTagsByOrigin = <(String, String), String>{};
  bool mayRead(Uri uri) => selected == null || selected!.path == uri.path;

  bool acceptsTag(Uri origin, String? tag) {
    final known = _strongTagsByOrigin[(origin.host, origin.path)];
    return known == null || tag == null || known == tag;
  }

  void recordTag(Uri origin, String? tag) {
    if (tag != null) {
      _strongTagsByOrigin.putIfAbsent((origin.host, origin.path), () => tag);
    }
  }

  int sampleBytes = 0;
  int width = 1;
  int fast = 0;
  int retries = 0;

  /// The only GET being served. A newer one, i.e. a seek, cancels it.
  _CancelToken? activeCancel;
  double? lastBufferAhead;

  /// Bytes per second of one lane, from the last delivered block.
  double? lastRate;

  /// Origins whose latest answer was 403/410, i.e. probably expired links.
  final denied = <Uri>{};

  /// The last piece could not be fetched from any origin...
  bool failed = false;

  /// ...because all of them answered 403/410.
  bool failedDenied = false;

  Iterable<Uri> get compatibleUrls => urls.where(mayRead);
  bool get expired => compatibleUrls.every(isUrlExpired);
  _Track(this.urls, this.bitrate, this.audio);
}

/// One server per media, shared by its two tracks. mpv owns the playback cache.
class BtrSession {
  /// Upstream requests of both tracks together.
  static const maxUpstreamInFlight = 6;
  static final _history = <String, _Score>{};
  static void resetHistoryForTest() => _history.clear();
  static String summary = '播放时自动选优';
  final String network;
  final double Function() speed;

  /// One lane per track and no rescue requests, whatever the network claims to be:
  /// a metered hotspot looks like any other Wi-Fi.
  final bool dataSaver;

  /// Only adaptive playback should publish the shared selector status.
  final bool publishSummary;

  /// Seconds mpv has buffered ahead of the playback position.
  final double Function()? bufferAheadSeconds;

  /// No origin could deliver a piece mpv is waiting for.
  final void Function({required bool likelyExpired})? onTerminalFailure;
  final HttpClient _client;
  late HttpServer _server;
  // HttpServer.port throws once the server is closed.
  int _port = 0;
  bool _listenerDead = false;
  Future<bool>? _reviving;
  final _tracks = <String, _Track>{};
  final _requests = <_CancelToken>{};
  final String _secret;
  bool _closed = false;
  int _active = 0;
  int _upstreamInFlight = 0;
  Completer<void>? _slotFreed;
  DateTime? _throttledUntil;
  final void Function(String) log;
  BtrSession._(
    this._client,
    this.network,
    this.speed,
    this.dataSaver,
    this.publishSummary,
    this.bufferAheadSeconds,
    this.onTerminalFailure,
    this.log,
    this._secret,
  );

  static Future<BtrSession> start({
    required String network,
    required double Function() speed,
    required String userAgent,
    required void Function(String) log,
    bool dataSaver = false,
    bool publishSummary = true,
    double Function()? bufferAheadSeconds,
    void Function({required bool likelyExpired})? onTerminalFailure,
  }) async {
    final random = Random.secure();
    final token = List.generate(
      24,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final client = HttpClient()
      ..autoUncompress = false
      ..userAgent = userAgent
      ..maxConnectionsPerHost = 6
      ..connectionTimeout = const Duration(seconds: 5)
      ..idleTimeout = const Duration(seconds: 15);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return BtrSession._(
      client,
      network,
      speed,
      dataSaver,
      publishSummary,
      bufferAheadSeconds,
      onTerminalFailure,
      log,
      token,
    ).._listen(server);
  }

  void _listen(HttpServer server) {
    _server = server;
    _port = server.port;
    _listenerDead = false;
    server
      ..idleTimeout = const Duration(seconds: 20)
      ..listen(
        _serve,
        onError: (Object _) {},
        onDone: () {
          if (identical(server, _server)) _listenerDead = true;
        },
      );
  }

  String register(
    List<Uri> origins, {
    required int bitrate,
    required bool audio,
  }) {
    final path = '/$_secret/${audio ? "a" : "v"}.m4s';
    _tracks[path] = _Track(List.unmodifiable(origins), bitrate, audio);
    return _url(path);
  }

  String _url(String path) => 'http://127.0.0.1:$_port$path';

  /// The present address of a registered track. Changes if [revive] had to
  /// move to another port.
  String? urlFor({required bool audio}) {
    for (final MapEntry(:key, :value) in _tracks.entries) {
      if (value.audio == audio) return _url(key);
    }
    return null;
  }

  /// A track has no signed URL left which is still valid.
  bool get allOriginsExpired => _tracks.values.any((t) => t.expired);

  /// The last piece of a track was refused with 403/410 by every origin.
  bool get sawAuthOrExpiryFailure => _tracks.values.any((t) => t.failedDenied);

  /// The last piece of a track could not be fetched at all. Like the above,
  /// reset by the next piece which arrives.
  bool get hasTerminalFailure => _tracks.values.any((t) => t.failed);

  void _reportFailure(_Track t) {
    t
      ..failed = true
      ..failedDenied =
          t.compatibleUrls.any(t.denied.contains) &&
          t.compatibleUrls.every(
            (url) => t.denied.contains(url) || isUrlExpired(url),
          );
    onTerminalFailure?.call(likelyExpired: t.failedDenied || t.expired);
  }

  /// Known to be gone, without asking. See [probeAlive].
  bool get isListenerDead => _closed || _listenerDead;

  /// Mobile systems may close a listening socket in the background without
  /// telling, so connect to find out.
  Future<bool> probeAlive() async {
    if (isListenerDead) return false;
    final server = _server;
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        _port,
        timeout: const Duration(seconds: 1),
      );
      socket.destroy();
      return true;
    } catch (_) {
      if (identical(server, _server)) _listenerDead = true;
      return false;
    }
  }

  /// Listens again if necessary. True if the old addresses (still) work. If
  /// not, use [urlFor], unless [isListenerDead] says that nothing helped.
  Future<bool> revive() =>
      _reviving ??= _revive().whenComplete(() => _reviving = null);

  Future<bool> _revive() async {
    if (await probeAlive()) return true;
    if (_closed) return false;
    try {
      await _server.close(force: true).timeout(const Duration(seconds: 1));
    } catch (_) {}
    final port = _port;
    for (final candidate in [port, 0]) {
      final HttpServer server;
      try {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, candidate);
      } catch (_) {
        continue;
      }
      if (_closed) {
        server.close(force: true).ignore();
        return false;
      }
      _listen(server);
      return _port == port;
    }
    return false;
  }

  Future<void> closeListenerForTest() => _server.close(force: true);

  void close() {
    if (_closed) return;
    _closed = true;
    for (final request in _requests.toList()) {
      request.cancel();
    }
    _client.close(force: true);
    unawaited(_server.close(force: true));
    _tracks.clear();
  }

  _Score _score(Uri url) =>
      _history.putIfAbsent('$network:${url.host}', _Score.new);

  bool _throttled(Uri uri) => _isFuture(_score(uri).throttledUntil);

  /// Recovery must not route around an explicit refusal or Retry-After.
  bool canFallbackTo(Uri uri) =>
      !_throttled(uri) && !_tracks.values.any((t) => t.denied.contains(uri));

  bool get isRateLimited => _isFuture(_throttledUntil);
  int get upstreamInFlight => _upstreamInFlight;
  bool get _mayUseExtraRequests =>
      network == 'wifi' && !dataSaver && !isRateLimited;

  void _throttle(Uri url, String? retryAfter) {
    final until = DateTime.now().add(throttleWindow(retryAfter));
    final score = _score(url);
    if (score.throttledUntil?.isAfter(until) != true) {
      score.throttledUntil = until;
    }
    if (_throttledUntil?.isAfter(until) != true) _throttledUntil = until;
    for (final t in _tracks.values) {
      t
        ..width = 1
        ..fast = 0;
    }
  }

  // Aim at 2.5-3 s per piece: mpv gives up on a read after 5 s without data,
  // and it only ever receives complete, verified pieces.
  int _pieceSize(_Track t, {required bool initial}) {
    if (initial) return 64 * _kib;
    final size = switch (t.lastRate) {
      null => 512 * _kib,
      >= 1.5 * _mib => 2 * _mib,
      >= 384.0 * _kib => _mib,
      >= 160.0 * _kib => 512 * _kib,
      >= 80.0 * _kib => 256 * _kib,
      _ => 128 * _kib,
    };
    return t.width == 1 ? size : min(size, _mib);
  }

  static final _strongETag = RegExp(r'^"[\x21\x23-\x7e\x80-\xff]+"$');
  static final _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');

  // Bound the read even if the origin ignores Range. Only complete, correctly
  // positioned blocks may enter the response, including the short last block.
  Future<_Block> _fetch(
    _Track t,
    Uri url,
    int start,
    int end,
    _Attempt attempt,
  ) async {
    // Prefetches and rescues check the budget first. Only the piece mpv is
    // waiting for may have to queue here.
    while (_upstreamInFlight >= maxUpstreamInFlight) {
      await attempt.race((_slotFreed ??= Completer<void>()).future);
    }
    // A sibling request may have received Retry-After while we queued.
    if (attempt.cancelled || _throttled(url) || !t.mayRead(url)) {
      throw const _Cancelled();
    }
    _upstreamInFlight++;
    attempt.begin();
    bool holdsSlot = true;
    void release() {
      if (!holdsSlot) return;
      holdsSlot = false;
      _upstreamInFlight--;
      _slotFreed?.complete();
      _slotFreed = null;
    }

    attempt.onCancel(release);
    HttpClientRequest? request;
    HttpClientResponse? unread;
    bool abandoned = false;
    try {
      // Either future may complete after a timeout or cancellation. Whatever
      // it yields then still has to be closed.
      final opening = _client.getUrl(url);
      opening.then<void>((value) {
        request = value;
        if (abandoned) value.abort();
      }, onError: (Object _) {}).ignore();
      final req = await attempt.race(
        opening.timeout(const Duration(seconds: 5)),
      );
      req
        ..followRedirects = false
        ..headers.set('Range', 'bytes=$start-$end')
        ..headers.set('Accept-Encoding', 'identity')
        ..headers.set('Referer', 'https://www.bilibili.com/');
      final reply = req.close();
      reply.then<void>((value) {
        unread = value;
        if (abandoned) _discard(value);
      }, onError: (Object _) {}).ignore();
      final response = await attempt.race(
        reply.timeout(const Duration(seconds: 5)),
      );
      final match = _contentRange.firstMatch(
        response.headers.value('content-range') ?? '',
      );
      if (response.statusCode != 206) {
        throw _FetchFailure(
          response.statusCode,
          response.headers.value('retry-after'),
        );
      }
      if (match == null) throw const FormatException();
      final tag = response.headers.value(HttpHeaders.etagHeader);
      final strongTag = tag != null && _strongETag.hasMatch(tag) ? tag : null;
      if (!t.mayRead(url) || !t.acceptsTag(url, strongTag)) {
        throw const FormatException('incompatible representation');
      }
      final total = int.parse(match[3]!);
      final last = min(end, total - 1);
      final n = last - start + 1;
      if (n <= 0 ||
          int.parse(match[1]!) != start ||
          int.parse(match[2]!) != last ||
          (t.total != null && total != t.total) ||
          (response.contentLength >= 0 && response.contentLength != n)) {
        throw const FormatException();
      }
      unread = null;
      final bytes = Uint8List(n);
      await _readBody(response, bytes, attempt);
      if (t.total != null && total != t.total) throw const FormatException();
      final rate = attempt.rate;
      if (n >= 64 * _kib) _score(url).sample(rate);
      t.denied.remove(url);
      return _Block(bytes, total, url, rate, strongTag);
    } catch (error) {
      abandoned = true;
      if (unread case final response?) _discard(response);
      request?.abort();
      // An unfinished piece tells the rate, too. Without this a client which
      // timed out would ask for the same oversized piece over and over.
      if (attempt.elapsed >= const Duration(seconds: 1) &&
          attempt.rate < (t.lastRate ?? double.infinity)) {
        t.lastRate = attempt.rate;
      }
      // Being cancelled says nothing about the origin.
      if (attempt.cancelled) throw const _Cancelled();
      if (!_closed) {
        if (error is _FetchFailure && error.rateLimited) {
          _throttle(url, error.retryAfter);
        } else {
          _score(url).retryAfter = DateTime.now().add(
            const Duration(seconds: 30),
          );
        }
        if (error is _FetchFailure && error.denied) {
          t.denied.add(url);
        } else {
          t.denied.remove(url);
        }
      }
      rethrow;
    } finally {
      release();
    }
  }

  static void _discard(HttpClientResponse response) =>
      response.listen(null, onError: (Object _) {}).cancel().ignore();

  // dart:io ignores HttpClientRequest.abort() once the response has arrived.
  // Only cancelling the subscription closes the connection.
  static Future<void> _readBody(
    HttpClientResponse response,
    Uint8List bytes,
    _Attempt attempt,
  ) {
    final done = Completer<void>();
    late final StreamSubscription<List<int>> body;
    Timer? idle;
    void finish([Object? error]) {
      if (done.isCompleted) return;
      idle?.cancel();
      if (error == null) {
        done.complete();
      } else {
        body.cancel().ignore();
        done.completeError(error);
      }
    }

    // Slow but steady is fine; only silence, or a tarpit, is a failure.
    // Move the deadline on each chunk, not the timer. Fast links deliver
    // hundreds of chunks without ever needing to reschedule the watchdog.
    const stall = Duration(seconds: 4);
    var lastData = attempt.elapsed;
    void checkProgress() {
      if (done.isCompleted) return;
      final remaining = stall - (attempt.elapsed - lastData);
      if (remaining <= Duration.zero) {
        finish(TimeoutException('no data'));
      } else {
        idle = Timer(remaining, checkProgress);
      }
    }

    body = response.listen(
      (chunk) {
        final next = attempt.received + chunk.length;
        if (next > bytes.length || attempt.elapsed.inSeconds > 60) {
          return finish(const FormatException());
        }
        bytes.setRange(attempt.received, next, chunk);
        attempt.received = next;
        lastData = attempt.elapsed;
      },
      onError: finish,
      onDone: () => finish(
        attempt.received == bytes.length ? null : const FormatException(),
      ),
    );
    idle = Timer(stall, checkProgress);
    attempt.onCancel(() => finish(const _Cancelled()));
    return done.future;
  }

  // Ask one origin at a time, the best one first. If the piece mpv is waiting
  // for is late, a single rescue may ask another one. The first verified
  // answer wins and cancels the other request.
  Future<_Block?> _read(
    _Track t,
    int start,
    int end,
    _CancelToken cancel, {
    required bool probe,
    required bool Function() isHead,
  }) async {
    bool unavailable(Uri url) =>
        _throttled(url) ||
        !t.mayRead(url) ||
        isUrlExpired(url, margin: Duration.zero);
    final choices = [...t.urls]
      ..sort((a, b) => _score(b).weight.compareTo(_score(a).weight));
    final preferred = t.selected;
    if (preferred != null && !_score(preferred).cooling) {
      choices
        ..remove(preferred)
        ..insert(0, preferred);
    }
    final result = Completer<_Block?>();
    final running = <_Attempt>{};
    Timer? rescue;
    void finish(_Block? block) {
      if (result.isCompleted) return;
      result.complete(block);
      rescue?.cancel();
      for (final attempt in running.toList()) {
        attempt.cancel();
      }
    }

    Future<void> next() async {
      if (result.isCompleted) return;
      // Recheck at dispatch: another lane can put an origin in cooldown
      // after this list was sorted. A single-origin track must back off too.
      choices.removeWhere(unavailable);
      if (choices.isEmpty) {
        if (running.isEmpty) finish(null);
        return;
      }
      final attempt = _Attempt(end - start + 1);
      running.add(attempt);
      _Block? block;
      try {
        block = await _fetch(t, choices.removeAt(0), start, end, attempt);
      } catch (_) {
        if (!attempt.cancelled) t.retries++;
      }
      running.remove(attempt);
      if (!result.isCompleted &&
          block != null &&
          t.mayRead(block.origin) &&
          t.acceptsTag(block.origin, block.strongTag) &&
          (t.total == null || t.total == block.total)) {
        // Another lane may have learned this origin's validator meanwhile.
        // Only a winning response establishes it; a cancelled hedge cannot.
        t.recordTag(block.origin, block.strongTag);
        finish(block);
      } else if (running.isEmpty) {
        unawaited(next());
      }
    }

    final delay = Duration(milliseconds: probe ? 650 : 2500);
    void watch(Duration wait) {
      rescue = Timer(wait, () {
        choices.removeWhere(unavailable);
        if (choices.isEmpty || !_mayUseExtraRequests) return;
        if (isHead() &&
            _upstreamInFlight < maxUpstreamInFlight &&
            !_score(choices.first).cooling &&
            running.length == 1 &&
            running.single.isLate(delay)) {
          unawaited(next());
        } else {
          watch(const Duration(milliseconds: 250));
        }
      });
    }

    final remove = cancel.onCancel(() => finish(null));
    unawaited(next());
    if (!result.isCompleted && _mayUseExtraRequests && choices.isNotEmpty) {
      watch(delay);
    }
    final answer = await result.future;
    remove();
    return answer;
  }

  // More lanes only help while mpv's own buffer is short or shrinking.
  bool _bufferIsShort(_Track t) {
    final read = bufferAheadSeconds;
    if (read == null) return true;
    final ahead = read();
    final last = t.lastBufferAhead;
    t.lastBufferAhead = ahead;
    return ahead < 15 || (last != null && ahead < last - 0.5);
  }

  void _adapt(_Track t, _Block block) {
    if (t.audio || !_mayUseExtraRequests || block.data.length < 128 * _kib) {
      return;
    }
    // The slowest lane gets 128 KiB pieces. Require two such samples
    // rather than permanently excluding it from adaptive scheduling.
    t.sampleBytes += block.data.length;
    if (t.sampleBytes < 256 * _kib) return;
    t.sampleBytes = 0;
    final short = _bufferIsShort(t);
    final target = max(t.bitrate, 1000000) * speed() / 8;
    if (block.rate * t.width < target * 1.5) {
      if (short) t.width = min(4, t.width * 2);
      t.fast = 0;
    } else if (block.rate > target * 2 && ++t.fast >= 2) {
      t.width = max(1, t.width ~/ 2);
      t.fast = 0;
    }
  }

  Future<void> _serve(HttpRequest req) async {
    final out = req.response;
    final track = _tracks[req.uri.path];
    final range = req.headers.value('range');
    final match = RegExp(r'^bytes=(\d+)-(\d*)$')
        .firstMatch(range ?? 'bytes=0-');
    final start = int.tryParse(match?[1] ?? '');
    final requested = int.tryParse(match?[2] ?? '');
    if (track == null ||
        req.uri.hasQuery ||
        !['GET', 'HEAD'].contains(req.method)) {
      out.statusCode = 404;
    } else if (_active >= 6) {
      out.statusCode = 503;
    } else if (start == null ||
        (requested != null && requested < start) ||
        (track.total != null && start >= track.total!)) {
      out.statusCode = 416;
      if (track.total != null) {
        out.headers.set('Content-Range', 'bytes */${track.total}');
      }
    } else {
      _active++;
      final cancel = _CancelToken();
      _requests.add(cancel);
      final stop = requested ?? (1 << 60);
      try {
        if (req.method == 'GET') {
          await _stream(out, track, start, stop, range != null, cancel);
          return;
        }
        await _describe(out, track, start, stop, range != null, cancel);
      } catch (_) {
        // The client is gone.
      } finally {
        cancel.cancel();
        _requests.remove(cancel);
        _active--;
      }
    }
    try {
      await out.close();
    } catch (_) {}
  }

  static Map<String, String> _headers(
    _Track track,
    int start,
    int last, {
    required bool partial,
  }) => {
    'Accept-Ranges': 'bytes',
    'Content-Type': track.audio ? 'audio/mp4' : 'video/mp4',
    if (partial) 'Content-Range': 'bytes $start-$last/${track.total}',
    'Content-Length': '${last - start + 1}',
  };

  /// Answers HEAD.
  Future<void> _describe(
    HttpResponse out,
    _Track track,
    int start,
    int stop,
    bool partial,
    _CancelToken cancel,
  ) async {
    if (track.total == null) {
      // A one-byte Range carries the total in Content-Range. Never turn
      // another metadata lookup into a 64 KiB rescue or throughput sample.
      final block = await _read(
        track,
        start,
        start,
        cancel,
        probe: true,
        isHead: () => false,
      );
      if (block == null) {
        out.statusCode = 502;
        if (!cancel.cancelled) _reportFailure(track);
        return;
      }
      track.total = block.total;
    }
    out.statusCode = partial ? 206 : 200;
    _headers(
      track,
      start,
      min(stop, track.total! - 1),
      partial: partial,
    ).forEach(out.headers.set);
  }

  /// Answers GET on the bare socket. [HttpResponse] does not notice a client
  /// which hangs up while nothing is being written, so a seek would leave the
  /// old downloads running.
  Future<void> _stream(
    HttpResponse out,
    _Track track,
    int start,
    int stop,
    bool partial,
    _CancelToken cancel,
  ) async {
    track.activeCancel?.cancel();
    track.activeCancel = cancel;
    final socket = await out.detachSocket(writeHeaders: false);
    socket.done.then<void>((_) {}, onError: (Object _) => cancel.cancel());
    socket.listen(
      (_) {},
      onDone: cancel.cancel,
      onError: (Object _) => cancel.cancel(),
    );
    void sendHead(String status, Map<String, String> headers) {
      final lines = headers.entries.map((e) => '${e.key}: ${e.value}\r\n');
      socket.add(
        latin1.encode(
          'HTTP/1.1 $status\r\n${lines.join()}Connection: close\r\n\r\n',
        ),
      );
    }

    bool started = false;
    bool failed = false;
    try {
      final watch = Stopwatch()..start();
      // A seek must not wait for a large piece, so every discontinuity begins
      // with a short one.
      final quickStart = track.nextOffset != start || track.total == null;
      int cursor = start;
      // Prefetching past the end would earn a 416 and cool a healthy origin.
      int limit = track.total == null ? stop : min(stop, track.total! - 1);
      final pending = <Future<_Block?>>[];
      int next = start;
      while (cursor <= limit && !cancel.cancelled) {
        final initial = quickStart && cursor == start;
        final width = initial ? 1 : track.width;
        final size = _pieceSize(track, initial: initial);
        while (pending.length < width &&
            next <= limit &&
            (pending.isEmpty || _upstreamInFlight < maxUpstreamInFlight)) {
          final first = next;
          next = min(limit, first + size - 1) + 1;
          pending.add(
            _read(
              track,
              first,
              next - 1,
              cancel,
              probe: initial,
              isHead: () => cursor == first,
            ),
          );
        }
        final block = await pending.removeAt(0);
        if (block == null || cancel.cancelled) {
          failed = !cancel.cancelled;
          throw const HttpException('range unavailable');
        }
        track
          ..total = block.total
          ..failed = false
          ..failedDenied = false;
        limit = min(stop, block.total - 1);
        if (!started) {
          started = true;
          sendHead(
            partial ? '206 Partial Content' : '200 OK',
            _headers(track, cursor, limit, partial: partial),
          );
        }
        final changed = track.selected != block.origin;
        if (changed && track.selected != null) {
          track
            ..width = 1
            ..sampleBytes = 0
            ..fast = 0;
        }
        track.selected = block.origin;
        if (block.data.length >= 64 * _kib) track.lastRate = block.rate;
        final previous = track.width;
        _adapt(track, block);
        if (changed || previous != track.width || cursor == start) {
          final label =
              '${block.origin.host} · ${track.width} 路 · ${(block.rate / _mib).toStringAsFixed(1)} MiB/s';
          if (!track.audio && publishSummary) summary = label;
          log(
            'BTR ${track.audio ? "audio" : "video"} $network $label offset=$cursor ms=${watch.elapsedMilliseconds} retries=${track.retries}',
          );
        }
        socket.add(block.data);
        await cancel.race(socket.flush());

        cursor += block.data.length;
        track.nextOffset = cursor;
      }
    } catch (_) {
      if (!started && !cancel.cancelled) {
        sendHead('502 Bad Gateway', const {'Content-Length': '0'});
      }
      if (failed) _reportFailure(track);
    } finally {
      try {
        // Everything is handed to the kernel before the socket goes away.
        await cancel.race(socket.close());
      } catch (_) {}
      cancel.cancel();
      if (identical(track.activeCancel, cancel)) track.activeCancel = null;
      socket.destroy();
    }
  }
}
