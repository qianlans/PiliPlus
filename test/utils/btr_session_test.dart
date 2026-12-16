import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/plugin/pl_player/btr_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const mib = 1 << 20;
  const kib = 1 << 10;
  const length = 24 * mib + 117;
  late HttpServer server;
  late HttpClient client;
  late BtrSession session;
  late List<String> paths, logs;
  final sizes = <int>[], starts = <int>[];
  final rateLimit = <String, String>{};
  // Per path: body bytes written, and connections the client gave up on.
  final sent = <String, int>{}, aborted = <String, int>{};
  int active = 0, peak = 0, upstreamPeak = 0;
  // Scores are kept per host. "@path" is the same server under another host.
  Uri origin(String path) => path.startsWith('@')
      ? Uri.parse(
          'http://localhost:${server.port}/video.m4s?id=${path.substring(1)}',
        )
      : Uri.parse('http://127.0.0.1:${server.port}/video.m4s?id=$path');
  String register(
    List<String> paths, {
    int bitrate = 800000,
    bool audio = false,
  }) => session.register(
    paths.map(origin).toList(),
    bitrate: bitrate,
    audio: audio,
  );

  Future<HttpClientResponse> get(String url, String range) async {
    final req = await client.getUrl(Uri.parse(url))
      ..headers.set('range', range);
    return req.close().timeout(const Duration(seconds: 8));
  }

  Future<void> verify(String url, int from, int? to) async {
    final r = await get(url, 'bytes=$from-${to ?? ""}');
    final last = min(to ?? length, length - 1);
    expect(r.statusCode, 206);
    expect(r.headers.value('content-range'), 'bytes $from-$last/$length');
    int pos = from;
    await for (final block in r) {
      for (final b in block) {
        if (b != pos % 251) fail('bad byte at $pos');
        pos++;
      }
    }
    expect(pos, last + 1);
  }

  Future<BtrSession> open({
    String network = 'wifi',
    double Function()? speed,
    bool dataSaver = false,
    bool publishSummary = true,
    double Function()? bufferAheadSeconds,
  }) => BtrSession.start(
    network: network,
    speed: speed ?? () => 1,
    dataSaver: dataSaver,
    publishSummary: publishSummary,
    bufferAheadSeconds: bufferAheadSeconds,
    userAgent: 'test',
    log: logs.add,
  );

  Future<void> until(bool Function() done) async {
    final watch = Stopwatch()..start();
    while (!done()) {
      if (watch.elapsed.inSeconds > 5) fail('condition not met');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  // Opens [url] and hangs up when the returned function is called.
  Future<Future<void> Function()> listen(String url, int from) async {
    final reply = await get(url, 'bytes=$from-${from + 4 * mib - 1}');
    final body = reply.listen(null, onError: (Object _) {});
    return body.cancel;
  }

  setUp(() async {
    BtrSession.resetHistoryForTest();
    rateLimit.clear();
    sent.clear();
    aborted.clear();
    client = HttpClient();
    paths = [];
    sizes.clear();
    starts.clear();
    logs = [];
    active = peak = upstreamPeak = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.queryParameters['id']!;
      paths.add(path);
      active++;
      peak = max(active, peak);
      upstreamPeak = max(upstreamPeak, session.upstreamInFlight);
      final out = req.response;
      try {
        final match = RegExp(r'^bytes=(\d+)-(\d+)$')
            .firstMatch(req.headers.value('range')!)!;
        final start = int.parse(match[1]!);
        starts.add(start);
        if (start >= length) {
          out.statusCode = 416;
          return;
        }
        final end = min(length - 1, int.parse(match[2]!));
        sizes.add(end - start + 1);
        if (path == 'stall' && start > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 3000));
        }
        if (path == '403' ||
            ((path == 'late' || path == 'noTag') && start > 0)) {
          out.statusCode = 403;
          return;
        }
        if (path.startsWith('returnA') &&
            start >= 64 * kib &&
            start < 128 * kib) {
          out.statusCode = 500;
          return;
        }
        if (path == 'returnB' && start >= 128 * kib) {
          out.statusCode = 500;
          return;
        }
        if (path == '429' || path == '412' || (path == 'busy' && start > mib)) {
          out.statusCode = path == '412' ? 412 : 429;
          rateLimit.forEach(out.headers.set);
          return;
        }
        if (path == 'slow') {
          await Future<void>.delayed(const Duration(milliseconds: 350));
        }
        if (path == 'parallel' || path == 'busy') {
          await Future<void>.delayed(
            Duration(milliseconds: start % 3 * 14 + 65),
          );
        }
        if (path == 'drop') {
          final socket = await out.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        out.statusCode = 206;
        if (path != 'noTag' && path != 'untagged') {
          out.headers.set('etag', switch (path) {
            'ali' => '"BDFA320587A870B6ED2AC57BC33379DF"',
            'cos' => '"bdfa320587a870b6ed2ac57bc33379df"',
            'hw' => '"2e33eb5f5fffca7f16ca2825a80814c2-3"',
            'changesTag' => start == 0 ? '"old"' : '"new"',
            'returnB' => '"B"',
            'returnAMutated' when start >= 128 * kib => '"mutated"',
            'weak' => 'W/"media"',
            _ => '"media"',
          });
        }
        out.headers.set(
          'content-range',
          'bytes ${path == "wrong" ? start + 1 : start}-$end/'
              '${path == "wrongTotal" ? length + 1 : length}',
        );
        final bytes = Uint8List(end - start + 1);
        for (int i = 0; i < bytes.length; i++) {
          bytes[i] = (start + i) % 251;
        }
        out.contentLength = bytes.length;
        // "rate192" sends 192 KiB/s. "sag" is fast at first, then 100 KiB/s.
        final rate = path == 'sag'
            ? (start > 0 ? 100 : null)
            : int.tryParse(path.replaceFirst('rate', ''));
        if (rate != null) {
          out.persistentConnection = false;
          final socket = await out.detachSocket();
          socket.done.ignore();
          bool gone = false;
          socket.listen(
            (_) {},
            onDone: () => gone = true,
            onError: (Object _) => gone = true,
          );
          final watch = Stopwatch()..start();
          int pos = 0;
          try {
            while (pos < bytes.length && !gone) {
              await Future<void>.delayed(const Duration(milliseconds: 20));
              final due = min(
                bytes.length,
                watch.elapsedMicroseconds * rate * kib ~/ 1000000,
              );
              if (gone) break;
              socket.add(Uint8List.sublistView(bytes, pos, due));
              await socket.flush();
              sent[path] = (sent[path] ?? 0) + due - pos;
              pos = due;
            }
          } on SocketException {
            // Cancelling the proxy intentionally resets the fixture peer.
          }
          if (pos < bytes.length) aborted[path] = (aborted[path] ?? 0) + 1;
          try {
            await socket.close();
          } catch (_) {}
          socket.destroy();
          return;
        }
        out.add(bytes);
      } finally {
        active--;
        try {
          await out.close();
        } catch (_) {}
      }
    });
    session = await open();
  });
  tearDown(() async {
    session.close();
    client.close(force: true);
    // A sleeping handler must not count against the next test.
    await until(() => active == 0);
    await server.close(force: true);
  });
  test('cold start asks one origin and waits for a slow answer', () async {
    await verify(register(['slow', '@unused']), 0, 120000);
    expect(paths, ['slow', 'slow']);
    expect(peak, 1);
  });
  test('a late first piece gets one rescue, the loser is cancelled', () async {
    final url = register(['rate20', '@stall']);
    final watch = Stopwatch()..start();
    await verify(url, 0, 64 * kib - 1);
    expect(watch.elapsedMilliseconds, inInclusiveRange(600, 1500));
    expect(paths, ['rate20', 'stall']);
    expect(session.upstreamInFlight, 0);
    await until(() => active == 0);
    expect(aborted['rate20'], 1);
    expect(sent['rate20'], lessThan(40 * kib));

    // A cooling origin would not be asked to rescue. The loser still is.
    await verify(url, 64 * kib, 128 * kib - 1);
    expect(paths, ['rate20', 'stall', 'stall', 'rate20']);
    expect(logs.every((s) => s.endsWith('retries=0')), isTrue);
  });
  test('a piece about to complete is not rescued', () async {
    await verify(register(['rate192', '@unused']), 0, mib - 1);
    expect(paths.toSet(), {'rate192'});
    expect(peak, 1);
  });
  test('a client hanging up stops the download at once', () async {
    final hangUp = await listen(register(['rate256']), 0);
    await until(() => (sent['rate256'] ?? 0) > 200 * kib);
    final before = sent['rate256']!;
    await hangUp();
    await until(() => session.upstreamInFlight == 0);
    await until(() => active == 0);
    expect(aborted['rate256'], 1);
    expect(sent['rate256']! - before, lessThan(64 * kib));
  });
  test('a seek cancels the previous range immediately', () async {
    final url = register(['rate256']);
    await listen(url, 0);
    await until(() => (sent['rate256'] ?? 0) > 200 * kib);
    final before = sent['rate256']!;
    await verify(url, 10 * mib, 10 * mib + 64 * kib - 1);
    expect(aborted['rate256'], 1);
    expect(sent['rate256']! - before, lessThan(128 * kib));
    expect(session.upstreamInFlight, 0);
    expect(logs.every((s) => s.endsWith('retries=0')), isTrue);
  });
  test('closing the session stops running downloads', () async {
    await listen(register(['rate256']), 0);
    await until(() => (sent['rate256'] ?? 0) > 200 * kib);
    session.close();
    expect(session.upstreamInFlight, 0);
    await until(() => active == 0);
    expect(aborted['rate256'], 1);
  });
  test('an oversized piece is not repeated after the client gave up', () async {
    final url = register(['sag']);
    final hangUp = await listen(url, 0);
    await until(() => sizes.length == 2);
    expect(sizes.last, greaterThanOrEqualTo(512 * kib));
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    await hangUp();
    await until(() => active == 0);
    await verify(url, 64 * kib, 64 * kib + 200 * kib);
    expect(sizes[2], lessThanOrEqualTo(256 * kib));
  });
  test('data saver keeps one connection on Wi-Fi', () async {
    session.close();
    session = await open(dataSaver: true);
    final url = register(['stall', '@unused'], bitrate: 1000000000000);
    await verify(url, 0, 600 * kib);
    expect(paths.toSet(), {'stall'});
    expect(peak, 1);
  });
  test('lanes open only while the player buffer is short or falling', () async {
    for (final (name, ahead, lanes) in [
      ('comfortable', (int _) => 60.0, 1),
      ('growing', (int i) => 20.0 + i, 1),
      ('short', (int _) => 14.0, 4),
      ('falling', (int i) => 60.0 - i, 4),
    ]) {
      session.close();
      int reads = 0;
      session = await open(bufferAheadSeconds: () => ahead(reads++));
      peak = 0;
      await verify(register(['parallel'], bitrate: 1000000000000), 0, 16 * mib);
      expect(peak, lanes, reason: name);
    }
  });
  test('both tracks and probes share six upstream requests', () async {
    final video = register(['parallel'], bitrate: 1000000000000);
    final audio = register(['@parallel'], bitrate: 0, audio: true);
    Future<void> probe() async {
      final reply = await (await client.headUrl(Uri.parse(video))).close();
      expect(reply.statusCode, 200);
      expect(reply.contentLength, length);
      await reply.drain<void>();
    }

    // Cold probes contend for slots. Once the size is known they must
    // be answered locally, without consuming the upstream request budget.
    await Future.wait([for (int i = 0; i < 6; i++) probe()]);
    expect(upstreamPeak, BtrSession.maxUpstreamInFlight);
    await verify(video, 0, 4 * mib - 1);
    final previous = paths.length;
    await probe();
    expect(paths.length, previous);
    await Future.wait([
      verify(video, 4 * mib, null),
      verify(audio, 0, null),
      for (int i = 0; i < 4; i++) probe(),
    ]);
    expect(upstreamPeak, BtrSession.maxUpstreamInFlight);
    expect(peak, lessThanOrEqualTo(BtrSession.maxUpstreamInFlight));
    expect(session.upstreamInFlight, 0);
  });
  test('HEAD reads at most one byte, then reuses the known length', () async {
    final url = register(['ok']);
    for (final partial in [false, true]) {
      final request = await client.headUrl(Uri.parse(url));
      if (partial) request.headers.set('Range', 'bytes=50-99');
      final reply = await request.close();
      expect(reply.statusCode, partial ? 206 : 200);
      expect(reply.contentLength, partial ? 50 : length);
      if (partial) {
        expect(reply.headers.value('content-range'), 'bytes 50-99/$length');
      }
      await reply.drain<void>();
    }
    expect(sizes, [1]);
  });
  test('bounded upstream even for open end, seek back and EOF', () async {
    final url = register(['ok']);
    await verify(url, length - 200000, null);
    await verify(url, 123, 1500000);
    await verify(url, length - 81, length + 500);
    expect((await get(url, 'bytes=$length-')).statusCode, 416);
  });
  test('wrong offsets, 403 and lost connection retry other mirrors', () async {
    await verify(register(['wrong', '403', 'drop', 'ok']), 0, 230000);
    expect(paths, containsAll(['wrong', '403', 'drop', 'ok']));
  });
  test('switch after initial probe without corrupting payload', () async {
    await verify(register(['late', 'ok']), 0, 2 * mib);
    expect(paths, containsAllInOrder(['late', 'late', 'ok']));
  });
  for (final (first, next) in [
    ('late', 'ali'),
    ('late', 'cos'),
    ('late', 'hw'),
    ('late', 'weak'),
    ('late', 'untagged'),
    ('noTag', 'ok'),
  ]) {
    test('signed peers can differ in ETag: $first -> $next', () async {
      await verify(register([first, '@$next']), 0, 256 * kib - 1);
      expect(paths, containsAllInOrder([first, first, next]));
      expect(session.hasTerminalFailure, isFalse);
    });
  }

  test('compatible path cannot hide an incompatible total', () async {
    final url = register(['late', '@wrongTotal']);
    await verify(url, 0, 64 * kib - 1);
    final second = await get(url, 'bytes=65536-196607');
    expect(second.statusCode, 502);
    await second.drain<void>();
    expect(paths, contains('wrongTotal'));
  });

  test(
    'a changed strong ETag on one origin rejects that origin only',
    () async {
      final url = register(['changesTag', '@ali']);
      await verify(url, 0, 256 * kib - 1);
      expect(paths, containsAllInOrder(['changesTag', 'changesTag', 'ali']));
    },
  );

  test('single-origin fallback does not publish adaptive status', () async {
    await verify(register(['ok']), 0, 64 * kib - 1);
    final previous = BtrSession.summary;
    expect(previous, contains('127.0.0.1'));
    final fallback = await open(publishSummary: false);
    addTearDown(fallback.close);
    final url = fallback.register(
      [origin('@ok')],
      bitrate: 800000,
      audio: false,
    );
    await verify(url, 0, 64 * kib - 1);
    expect(BtrSession.summary, previous);
  });
  for (final mutated in [false, true]) {
    test('A→B→A keeps A validator (mutated: $mutated)', () async {
      final source = mutated ? 'returnAMutated' : 'returnA';
      final url = register([source, '@returnB']);
      await verify(url, 0, 64 * kib - 1);
      await verify(url, 64 * kib, 128 * kib - 1);
      if (mutated) {
        final reply = await get(url, 'bytes=${128 * kib}-${192 * kib - 1}');
        expect(reply.statusCode, 502);
        await reply.drain<void>();
      } else {
        await verify(url, 128 * kib, 192 * kib - 1);
      }
      expect(paths, containsAllInOrder([source, 'returnB', source]));
    });
  }

  test('same host and path keep the validator across signature URLs', () async {
    final url = register(['late', 'ali']);
    await verify(url, 0, 64 * kib - 1);
    final second = await get(url, 'bytes=65536-196607');
    expect(second.statusCode, 502);
    await second.drain<void>();
    expect(paths, contains('ali'));
  });

  test('a matching ETag alone does not identify another path', () async {
    final url = session.register(
      [origin('late'), origin('@ok').replace(path: '/another.m4s')],
      bitrate: 800000,
      audio: false,
    );
    await verify(url, 0, 64 * kib - 1);
    final second = await get(url, 'bytes=65536-196607');
    expect(second.statusCode, 502);
    await second.drain<void>();
    expect(paths, ['late', 'late']);
  });
  test('1 to 2 to 4 lanes, out-of-order completion, exact output', () async {
    await verify(register(['parallel'], bitrate: 1000000000000), 0, null);
    expect(peak, 4);
    expect(logs.any((s) => s.contains('4 路')), isTrue);
  });
  test('four lanes do not read past EOF for a sequential open range', () async {
    final url = register(['parallel', '@unused'], bitrate: 1000000000000);
    await verify(url, 0, length - mib - 1);
    expect(BtrSession.summary, contains('4 路'));
    paths.clear();
    starts.clear();
    await verify(url, length - mib, null);
    await until(() => active == 0);
    expect(starts, [length - mib]);
    // Nor has the origin been cooled for it.
    await verify(url, mib, mib + kib);
    expect(paths, ['parallel', 'parallel']);
  });
  test('audio stays single lane despite high bitrate', () async {
    await verify(
      register(['parallel'], bitrate: 1000000000000, audio: true),
      0,
      6 * mib,
    );
    expect(peak, 1);
  });
  test(
    'all failed bounded retry; bad token and arbitrary target rejected',
    () async {
      final url = register(['403', 'wrong']);
      expect((await get(url, 'bytes=0-500')).statusCode, 502);
      expect(paths.length, 2);
      expect((await get('$url?u=other', 'bytes=0-')).statusCode, 404);
      expect(
        (await get(url.replaceAll('/v.m4s', '/x'), 'bytes=0-')).statusCode,
        404,
      );
      expect((await get(url, 'bytes=100-1')).statusCode, 416);
      expect(paths.length, 2);
    },
  );
  test('only signed API media hosts, preserve encoded query', () {
    const good = 'https://upos-hz-mirrorakam.akamaized.net/a?sig=1%2B2';
    expect(
      signedMirrors([
        good,
        good,
        'http://upos-zz.bilivideo.com/a',
        'https://localhost/a',
        'https://upos-zz.bilivideo.com.evil/a',
        'https://me@upos-zz.bilivideo.com/',
      ]).single.toString(),
      good,
    );
  });
  test('mobile avoids racing and parallel requests', () async {
    session.close();
    session = await open(network: 'mobile', speed: () => 3);
    await verify(
      register(['ok', 'unused'], bitrate: 1000000000000),
      0,
      6 * mib,
    );
    expect(peak, 1);
    expect(paths, isNot(contains('unused')));
  });
  test('slow 128 KiB pieces can increase lanes on short buffer', () async {
    final url = register(['rate64'], bitrate: 2000000);
    await verify(url, 0, 576 * kib - 1);
    expect(sizes.first, 64 * kib);
    expect(sizes[1], 128 * kib);
    expect(logs.any((s) => s.contains('2 路')), isTrue);
    expect(peak, greaterThanOrEqualTo(2));
  });
  test('throughput recovery reduces concurrency', () async {
    session.close();
    var boost = 1e9;
    session = await open(speed: () => boost);
    final url = register(['ok']);
    await verify(url, 0, 9 * mib);
    expect(logs.last, contains('4 路'));
    boost = 1;
    await verify(url, 10 * mib, null);
    expect(logs.last, contains('1 路'));
  });
  test(
    'short seek prefix, full sequential request and short backwards seek',
    () async {
      final url = register(['ok']);
      // Later sizes follow the measured rate, the first one never does.
      Future<List<int>> request(int from) async {
        sizes.clear();
        await verify(url, from, from + 4 * mib - 1);
        expect(sizes.reduce((a, b) => a + b), 4 * mib);
        expect(sizes.length, lessThanOrEqualTo(10));
        return sizes.toList();
      }

      expect((await request(0)).first, 64 * kib);
      expect((await request(4 * mib)).first, greaterThanOrEqualTo(512 * kib));
      expect((await request(mib)).first, 64 * kib);
    },
  );
  test(
    'steady slow single lanes deliver a whole 4 MiB range in few requests',
    () async {
      final other = await open();
      addTearDown(other.close);
      final watch = Stopwatch()..start();
      await Future.wait([
        verify(register(['rate192']), 0, 4 * mib - 1),
        verify(
          other.register([origin('rate110')], bitrate: 800000, audio: true),
          0,
          4 * mib - 1,
        ),
      ]);
      // Longer than the former 16 s limit, which used to cut such links off.
      expect(watch.elapsed.inSeconds, greaterThan(30));
      expect(
        paths.where((p) => p == 'rate192').length,
        inInclusiveRange(3, 10),
      );
      expect(
        paths.where((p) => p == 'rate110').length,
        inInclusiveRange(9, 18),
      );
      expect(logs.any((s) => !s.endsWith('retries=0')), isFalse);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
  test('Retry-After is clamped and only numeric values count', () {
    expect(throttleWindow(null).inSeconds, 120);
    expect(throttleWindow('Wed, 21 Oct 2026 07:28:00 GMT').inSeconds, 120);
    expect(throttleWindow('5').inSeconds, 60);
    expect(throttleWindow(' 90 ').inSeconds, 90);
    expect(throttleWindow('86400').inSeconds, 300);
  });
  for (final code in ['429', '412']) {
    test('$code blocks the only mirror across GETs and sessions', () async {
      rateLimit['retry-after'] = '120';
      final url = register([code]);
      for (int i = 0; i < 2; i++) {
        final failed = await get(url, 'bytes=0-1023');
        expect(failed.statusCode, 502);
        await failed.drain<void>();
      }
      expect(session.isRateLimited, isTrue);
      expect(session.canFallbackTo(origin(code)), isFalse);
      expect(session.canFallbackTo(origin('@ok')), isTrue);
      session.close();
      session = await open();
      final failed = await get(register([code]), 'bytes=0-1023');
      expect(failed.statusCode, 502);
      await failed.drain<void>();
      expect(paths, [code]);
    });
    test('$code falls back on one lane without hedging', () async {
      final url = register([code, '@parallel'], bitrate: 1000000000000);
      expect(session.isRateLimited, isFalse);
      await verify(url, 0, 8 * mib);
      expect(session.isRateLimited, isTrue);
      expect(peak, lessThanOrEqualTo(2));
      expect(paths.where((p) => p == code).length, 1);
      peak = 0;
      await verify(url, 12 * mib, 20 * mib);
      expect(peak, 1);
      expect(paths.where((p) => p == code).length, 1);
      expect(logs.any((s) => s.contains('2 路')), isFalse);
    });
  }
  test('429 in the middle drops back to one lane at once', () async {
    rateLimit['retry-after'] = '61';
    final url = register(['busy', '@slow'], bitrate: 1000000000000);
    await verify(url, 0, 6 * mib);
    expect(session.isRateLimited, isTrue);
    expect(logs.last, contains('1 路'));
    peak = 0;
    await verify(url, 12 * mib, null);
    expect(peak, 1);
  });
  test('stalled transfer is hedged and duplicate data is discarded', () async {
    final url = register(['stall', 'ok'], audio: true);
    await verify(url, 0, 2 * mib - 1);
    expect(paths, containsAllInOrder(['stall', 'stall', 'ok']));
    expect(active, 1);
    await Future<void>.delayed(const Duration(milliseconds: 550));
    expect(active, 0);
  });
  test(
    'header probe and rejected multi-range do not leak local routes',
    () async {
      final url = register(['ok']);
      final reply = await (await client.headUrl(Uri.parse(url))).close();
      expect(reply.contentLength, length);
      expect(reply.statusCode, 200);
      await reply.drain<void>();
      expect((await get(url, 'bytes=0-1,8-9')).statusCode, 416);
      await verify(url, 0, 2047);
    },
  );
}
