import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/plugin/pl_player/btr_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const mib = 1 << 20;
  const length = 24 * mib + 117;
  late HttpServer server;
  late HttpClient client;
  late BtrSession session;
  late List<String> paths, logs;
  final sizes = <int>[];
  int active = 0, peak = 0;
  Uri origin(String path) => Uri.parse('http://127.0.0.1:${server.port}/$path');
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
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set('range', range);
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

  setUp(() async {
    client = HttpClient();
    paths = [];
    sizes.clear();
    logs = [];
    active = peak = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path.substring(1);
      paths.add(path);
      active++;
      peak = max(active, peak);
      final out = req.response;
      try {
        final match = RegExp(r'^bytes=(\d+)-(\d+)$')
            .firstMatch(req.headers.value('range')!)!;
        final start = int.parse(match[1]!);
        final end = min(length - 1, int.parse(match[2]!));
        sizes.add(end - start + 1);
        if (path == 'stall' && start > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 3000));
        }
        if (path == '403' || (path == 'late' && start > 0)) {
          out.statusCode = 403;
          return;
        }
        if (path == 'slow')
          await Future<void>.delayed(const Duration(milliseconds: 350));
        if (path == 'parallel')
          await Future<void>.delayed(
            Duration(milliseconds: start % 3 * 14 + 65),
          );
        if (path == 'drop') {
          final socket = await out.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        out.statusCode = 206;
        out.headers.set(
          'content-range',
          'bytes ${path == "wrong" ? start + 1 : start}-$end/$length',
        );
        final bytes = Uint8List(end - start + 1);
        for (int i = 0; i < bytes.length; i++) {
          bytes[i] = (start + i) % 251;
        }
        out.contentLength = bytes.length;
        out.add(bytes);
      } finally {
        active--;
        try {
          await out.close();
        } catch (_) {}
      }
    });
    session = await BtrSession.start(
      network: 'wifi',
      speed: () => 1,
      userAgent: 'test',
      log: logs.add,
    );
  });
  tearDown(() async {
    session.close();
    client.close(force: true);
    await server.close(force: true);
  });
  test(
    'race delivers first valid data without waiting for slower node',
    () async {
      await verify(register(['slow', 'fast']), 0, 120000);
      expect(paths, containsAll(['slow', 'fast']));
      expect(active, 1);
      await Future<void>.delayed(const Duration(milliseconds: 400));
    },
  );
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
  test('1 to 2 to 4 lanes, out-of-order completion, exact output', () async {
    await verify(register(['parallel'], bitrate: 1000000000000), 0, null);
    expect(peak, 4);
    expect(logs.any((s) => s.contains('4 路')), isTrue);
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
    session = await BtrSession.start(
      network: 'mobile',
      speed: () => 3,
      userAgent: 'test',
      log: logs.add,
    );
    await verify(
      register(['ok', 'unused'], bitrate: 1000000000000),
      0,
      6 * mib,
    );
    expect(peak, 1);
    expect(paths, isNot(contains('unused')));
  });
  test('throughput recovery reduces concurrency', () async {
    session.close();
    var boost = 1e9;
    session = await BtrSession.start(
      network: 'wifi',
      speed: () => boost,
      userAgent: 'test',
      log: logs.add,
    );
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
      await verify(url, 0, 4 * mib - 1);
      await verify(url, 4 * mib, 8 * mib - 1);
      await verify(url, mib, 5 * mib - 1);
      expect(sizes, [
        131072,
        4 * mib - 131072,
        4 * mib,
        131072,
        4 * mib - 131072,
      ]);
    },
  );
  test('stalled transfer is hedged and duplicate data is discarded', () async {
    final url = register(['stall', 'ok']);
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
