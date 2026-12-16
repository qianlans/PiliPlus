// Independent Dart port of BiliBTR's node race and ordered Range scheduler.
// See BTR-NOTICE.md. Never take an upstream address from an HTTP request.
import 'dart:async';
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

class _Block {
  final Uint8List data;
  final int total;
  final Uri origin;
  final double rate;
  _Block(this.data, this.total, this.origin, this.rate);
}

class _Track {
  final List<Uri> urls;
  final int bitrate;
  final bool audio;
  int? total;
  int? nextOffset;
  Uri? selected;
  int width = 1;
  int fast = 0;
  int retries = 0;
  int generation = 0;

  /// Bytes per second of one lane, from the last delivered block.
  double? lastRate;

  /// Origins whose latest answer was 403/410, i.e. probably expired links.
  final denied = <Uri>{};
  _Track(this.urls, this.bitrate, this.audio);
}

/// One server per media, shared by its two tracks. mpv owns the playback cache.
class BtrSession {
  static final _history = <String, _Score>{};
  static void resetHistoryForTest() => _history.clear();
  static String summary = '播放时自动选优';
  final String network;
  final double Function() speed;
  final HttpClient _client;
  final HttpServer _server;
  final _tracks = <String, _Track>{};
  final String _secret;
  bool _closed = false;
  int _active = 0;
  DateTime? _throttledUntil;
  final void Function(String) log;
  BtrSession._(
    this._server,
    this._client,
    this.network,
    this.speed,
    this.log,
    this._secret,
  );

  static Future<BtrSession> start({
    required String network,
    required double Function() speed,
    required String userAgent,
    required void Function(String) log,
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
    server.idleTimeout = const Duration(seconds: 20);
    final session = BtrSession._(server, client, network, speed, log, token);
    server.listen(session._serve, onError: (Object _) {});
    return session;
  }

  String register(
    List<Uri> origins, {
    required int bitrate,
    required bool audio,
  }) {
    final path = '/$_secret/${audio ? "a" : "v"}.m4s';
    _tracks[path] = _Track(List.unmodifiable(origins), bitrate, audio);
    return 'http://127.0.0.1:${_server.port}$path';
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
    unawaited(_server.close(force: true));
    _tracks.clear();
  }

  _Score _score(Uri url) =>
      _history.putIfAbsent('$network:${url.host}', _Score.new);

  bool get isRateLimited => _isFuture(_throttledUntil);

  void _throttle(Uri url, String? retryAfter) {
    final until = DateTime.now().add(throttleWindow(retryAfter));
    _score(url).throttledUntil = until;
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
    if (t.width == 1) return size;
    return max(128 * _kib, min(size, min(_mib, 4 * _mib ~/ t.width)));
  }

  // Bound the read even if the origin ignores Range. Only complete, correctly
  // positioned blocks may enter the response, including the short last block.
  Future<_Block> _fetch(_Track t, Uri url, int start, int end) async {
    final watch = Stopwatch()..start();
    HttpClientRequest? request;
    HttpClientResponse? unread;
    try {
      final req = request = await _client
          .getUrl(url)
          .timeout(const Duration(seconds: 5));
      req.followRedirects = false;
      req.headers
        ..set('Range', 'bytes=$start-$end')
        ..set('Accept-Encoding', 'identity')
        ..set('Referer', 'https://www.bilibili.com/');
      final response = unread = await req.close().timeout(
        const Duration(seconds: 5),
      );
      final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
          .firstMatch(response.headers.value('content-range') ?? '');
      if (response.statusCode != 206) {
        throw _FetchFailure(
          response.statusCode,
          response.headers.value('retry-after'),
        );
      }
      if (match == null) throw const FormatException();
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
      int pos = 0;
      // Slow but steady is fine; only silence, or a tarpit, is a failure.
      await for (final chunk in response.timeout(const Duration(seconds: 4))) {
        if (pos + chunk.length > n || watch.elapsed.inSeconds > 60) {
          throw const FormatException();
        }
        bytes.setRange(pos, pos + chunk.length, chunk);
        pos += chunk.length;
      }
      if (pos != n || (t.total != null && total != t.total)) {
        throw const FormatException();
      }
      final rate = n * 1000000 / max(watch.elapsedMicroseconds, 1);
      if (n >= 64 * _kib) _score(url).sample(rate);
      t.denied.remove(url);
      return _Block(bytes, total, url, rate);
    } catch (error) {
      if (unread != null) {
        await unread.listen(null, onError: (Object _) {}).cancel();
      }
      request?.abort();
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
    }
  }

  // The winning probe IS the first piece. On Wi-Fi, race at most two
  // uncached candidates. For a slow piece start just one delayed duplicate.
  // A rate limited session never duplicates; it only falls back on failure.
  Future<_Block?> _read(
    _Track t,
    int start,
    int end,
    int generation,
    bool probe,
  ) async {
    final choices = [...t.urls]
      ..sort((a, b) => _score(b).weight.compareTo(_score(a).weight));
    final preferred = t.selected;
    if (preferred != null && !_score(preferred).cooling) {
      choices.remove(preferred);
      choices.insert(0, preferred);
    }
    final result = Completer<_Block?>();
    int inFlight = 0;
    Timer? timer;
    bool stale() => _closed || generation != t.generation;
    Future<void> next() async {
      if (result.isCompleted) return;
      if (choices.isEmpty || stale()) {
        if (inFlight == 0) result.complete(null);
        return;
      }
      final uri = choices.removeAt(0);
      inFlight++;
      try {
        final block = await _fetch(t, uri, start, end);
        if (!result.isCompleted) result.complete(stale() ? null : block);
      } catch (_) {
        if (!result.isCompleted && !stale()) t.retries++;
      } finally {
        inFlight--;
        if (inFlight == 0 && !result.isCompleted) unawaited(next());
      }
    }

    unawaited(next());
    if (choices.isNotEmpty &&
        network == 'wifi' &&
        !isRateLimited &&
        !_score(choices.first).cooling) {
      if (probe &&
          t.selected == null &&
          _score(t.urls.first).weight == 0 &&
          !t.audio) {
        unawaited(next());
      } else {
        timer = Timer(Duration(milliseconds: probe ? 650 : 2500), () {
          if (!isRateLimited) unawaited(next());
        });
      }
    }
    final answer = await result.future;
    timer?.cancel();
    return answer;
  }

  void _adapt(_Track t, _Block block) {
    if (t.audio ||
        network != 'wifi' ||
        isRateLimited ||
        block.data.length < 256 * _kib) {
      return;
    }
    final target = max(t.bitrate, 1000000) * speed() / 8;
    if (block.rate * t.width < target * 1.5) {
      t.width = min(4, t.width * 2);
      t.fast = 0;
    } else if (block.rate > target * 2 && ++t.fast >= 2) {
      t.width = max(1, t.width ~/ 2);
      t.fast = 0;
    }
  }

  Future<void> _serve(HttpRequest req) async {
    final out = req.response;
    final track = _tracks[req.uri.path];
    bool started = false;
    bool done = false;
    bool admitted = false;
    try {
      if (track == null ||
          req.uri.hasQuery ||
          !['GET', 'HEAD'].contains(req.method)) {
        out.statusCode = 404;
        return;
      }
      if (_active >= 6) {
        out.statusCode = 503;
        return;
      }
      _active++;
      admitted = true;
      unawaited(
        out.done.then<void>(
          (_) {
            done = true;
          },
          onError: (Object _) {
            done = true;
          },
        ),
      );
      final range = req.headers.value('range');
      final match = RegExp(r'^bytes=(\d+)-(\d*)$')
          .firstMatch(range ?? 'bytes=0-');
      final start = int.tryParse(match?[1] ?? '');
      final requested = int.tryParse(match?[2] ?? '');
      if (start == null ||
          (requested != null && requested < start) ||
          (track.total != null && start >= track.total!)) {
        out.statusCode = 416;
        if (track.total != null) {
          out.headers.set('Content-Range', 'bytes */${track.total}');
        }
        return;
      }
      final generation = req.method == 'HEAD'
          ? track.generation
          : ++track.generation;
      bool stale() => done || _closed || track.generation != generation;
      final watch = Stopwatch()..start();
      // A seek must not wait for a whole 4 MiB block. Only race a cold
      // track, but use the short first piece on every discontinuity.
      final quickStart = track.nextOffset != start || track.total == null;
      final stop = requested ?? (1 << 60);
      int cursor = start;
      int limit = stop;
      final pending = <Future<_Block?>>[];
      int next = start;
      while (cursor <= limit && !stale()) {
        final initial = quickStart && cursor == start;
        final width = initial ? 1 : track.width;
        final size = _pieceSize(track, initial: initial);
        while (pending.length < width && next <= limit) {
          final last = min(limit, next + size - 1);
          pending.add(_read(track, next, last, generation, initial));
          next = last + 1;
        }
        final block = await pending.removeAt(0);
        if (block == null || stale()) {
          throw const HttpException('range unavailable');
        }
        track.total = block.total;
        limit = min(stop, block.total - 1);
        if (!started) {
          out.statusCode = range == null ? 200 : 206;
          out.headers.set('Accept-Ranges', 'bytes');
          out.headers.set(
            'Content-Type',
            track.audio ? 'audio/mp4' : 'video/mp4',
          );
          if (range != null) {
            out.headers.set(
              'Content-Range',
              'bytes $cursor-$limit/${block.total}',
            );
          }
          out.contentLength = limit - cursor + 1;
          if (req.method == 'HEAD') return;
          started = true;
        }
        final changed = track.selected != block.origin;
        if (changed && track.selected != null) {
          track.width = 1;
          track.fast = 0;
        }
        track.selected = block.origin;
        if (block.data.length >= 64 * _kib) track.lastRate = block.rate;
        final previous = track.width;
        _adapt(track, block);
        if (changed || previous != track.width || cursor == start) {
          final label =
              '${block.origin.host} · ${track.width} 路 · ${(block.rate / _mib).toStringAsFixed(1)} MiB/s';
          if (!track.audio) summary = label;
          log(
            'BTR ${track.audio ? "audio" : "video"} $network $label offset=$cursor ms=${watch.elapsedMilliseconds} retries=${track.retries}',
          );
        }
        out.add(block.data);
        await out.flush();

        cursor += block.data.length;
        if (!stale()) track.nextOffset = cursor;
      }
    } catch (_) {
      if (!started && !done) out.statusCode = 502;
    } finally {
      if (admitted) _active--;
      try {
        await out.close();
      } catch (_) {}
    }
  }
}
