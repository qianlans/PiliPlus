import 'dart:io';

import 'package:PiliPlus/plugin/pl_player/btr_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.fromMillisecondsSinceEpoch(1800000000 * 1000);
  String signed(String host, {int ttl = 7200, String extra = ''}) =>
      'https://$host/v.m4s?sig=a%2Bb&deadline=${1800000000 + ttl}$extra';
  const akamaiHost = 'upos-hz-mirrorakam.akamaized.net';
  const aliHost = 'upos-sz-mirrorali.bilivideo.com';
  const cosHost = 'upos-sz-mirrorcos.bilivideo.com';

  group('deadline', () {
    DateTime? parse(String query) =>
        parseUrlDeadline(Uri.parse('https://$aliHost/v.m4s?$query'));

    test('reads deadline or expires in seconds', () {
      expect(parse('a=1&deadline=1800000000'), now);
      expect(parse('expires=1800000000'), now);
      expect(parse('deadline=1800000000&expires=1'), now);
      expect(parse('deadline=x&expires=1800000000'), now);
      for (final bad in ['', 'deadline=', 'deadline=0', 'deadline=-5', 'e=1']) {
        expect(parse(bad), isNull, reason: bad);
      }
      expect(parse('deadline=99999999999999999999'), isNull);
      expect(parse('deadline=1800000000000'), isNull);
      expect(parse('deadline=1800000000&x=%FF'), isNull);
    });
    test('expires early by the margin, never without a deadline', () {
      bool expired(int ttl, [int margin = 30]) => isUrlExpired(
        Uri.parse(signed(aliHost, ttl: ttl)),
        now: now,
        margin: Duration(seconds: margin),
      );
      expect(expired(31), isFalse);
      expect(expired(30), isTrue);
      expect(expired(1, 0), isFalse);
      expect(expired(0, 0), isTrue);
      expect(isUrlExpired(Uri.parse('https://$aliHost/v'), now: now), isFalse);
    });
    test('any origin', () {
      final fresh = signed(aliHost), old = signed(cosHost, ttl: -1);
      expect(isAnyOriginExpired([fresh, old], now: now), isTrue);
      expect(isAnyOriginExpired([fresh, ''], now: now), isFalse);
      expect(isAnyOriginExpired([], now: now), isFalse);
    });
  });

  group('selectDirectFallback', () {
    final akamai = signed(akamaiHost), ali = signed(aliHost);
    final cos = signed(cosHost);
    final oldAli = signed(aliHost, ttl: 10),
        oldAkamai = signed(akamaiHost, ttl: 10);
    ({String video, String? audio, bool boundedRanges})? select(
      List<String> videos,
      List<String>? audios, {
      bool audioOnly = false,
      bool nativeBoundedRanges = true,
    }) => selectDirectFallback(
      videoSource: videos.first,
      videoOrigins: videos,
      audioSource: audios?.first,
      audioOrigins: audios ?? const [],
      audioOnly: audioOnly,
      nativeBoundedRanges: nativeBoundedRanges,
      now: now,
    );

    test('iOS proxy unavailable: never opens an unbounded Akamai track', () {
      for (final audio in [
        null,
        [akamai],
        [cos],
      ]) {
        expect(select([akamai], audio, nativeBoundedRanges: false), isNull);
      }
      expect(select([ali], [akamai], nativeBoundedRanges: false), isNull);
      expect(
        select([akamai, oldAli], null, nativeBoundedRanges: false),
        isNull,
      );
    });
    test('iOS proxy unavailable: retains fresh mirrors and audio-only', () {
      expect(
        select([akamai, ali], [akamai, cos], nativeBoundedRanges: false),
        (video: ali, audio: cos, boundedRanges: false),
      );
      expect(
        select([akamai], [cos], audioOnly: true, nativeBoundedRanges: false),
        (video: akamai, audio: cos, boundedRanges: false),
      );
      expect(
        select([ali], [akamai], audioOnly: true, nativeBoundedRanges: false),
        isNull,
      );
    });
    test('prefers a pair without Akamai', () {
      expect(
        select([akamai, ali], [akamai, cos]),
        (video: ali, audio: cos, boundedRanges: false),
      );
    });
    test('then a bounded Akamai pair', () {
      expect(
        select([akamai, ali], [akamai]),
        (video: akamai, audio: akamai, boundedRanges: true),
      );
      expect(
        select([akamai], [ali, akamai]),
        (video: akamai, audio: akamai, boundedRanges: true),
      );
    });
    test('a mixed pair always stays bounded', () {
      expect(
        select([akamai], [cos]),
        (video: akamai, audio: cos, boundedRanges: true),
      );
      expect(
        select([ali], [akamai]),
        (video: ali, audio: akamai, boundedRanges: true),
      );
    });
    test('skips expired URLs', () {
      expect(
        select([oldAli, akamai], [cos]),
        (video: akamai, audio: cos, boundedRanges: true),
      );
      expect(select([oldAli, oldAkamai], [cos]), isNull);
      expect(select([ali], [oldAkamai]), isNull);
      expect(select([oldAli], null), isNull);
    });
    test('video without audio', () {
      for (final audio in [null, '']) {
        expect(
          selectDirectFallback(
            videoSource: akamai,
            videoOrigins: [akamai, ali],
            audioSource: audio,
            audioOrigins: const [],
            audioOnly: false,
            now: now,
          ),
          (video: ali, audio: null, boundedRanges: false),
        );
      }
      expect(
        select([akamai], null),
        (video: akamai, audio: null, boundedRanges: true),
      );
    });
    test('audio only depends on the audio track alone', () {
      expect(
        select([akamai], [akamai, cos], audioOnly: true),
        (video: akamai, audio: cos, boundedRanges: false),
      );
      expect(
        select([ali], [akamai], audioOnly: true),
        (video: ali, audio: akamai, boundedRanges: true),
      );
      expect(
        select([oldAli], [cos], audioOnly: true),
        (video: oldAli, audio: cos, boundedRanges: false),
      );
      expect(select([ali], [oldAkamai], audioOnly: true), isNull);
    });
    test('never opens unsigned or foreign origins', () {
      expect(
        selectDirectFallback(
          videoSource: oldAli,
          videoOrigins: [oldAli, signed('evil.example'), signed('localhost')],
          audioSource: null,
          audioOrigins: const [],
          audioOnly: false,
          now: now,
        ),
        isNull,
      );
      // The API order and every signed byte are kept.
      final exact = signed(cosHost, extra: '&x=%2b~*');
      expect(select([exact, ali], null)!.video, exact);
    });
  });

  test('quota: two refreshes 15 s apart and one fallback per video', () {
    final quota = BtrRecoveryQuota()..select('a:1');
    DateTime at(int seconds) => now.add(Duration(seconds: seconds));
    expect(quota.tryRefresh(now: at(0)), isTrue);
    expect(quota.tryRefresh(now: at(14)), isFalse);
    quota.select('a:1'); // reopened after a refresh
    expect(quota.tryRefresh(now: at(14)), isFalse);
    expect(quota.tryRefresh(now: at(15)), isTrue);
    expect(quota.tryRefresh(now: at(3600)), isFalse);
    expect(quota.tryFallback(), isTrue);
    expect(quota.tryFallback(), isFalse);
    quota.select('a:2');
    expect(quota.tryRefresh(now: at(3600)), isTrue);
    expect(quota.tryFallback(), isTrue);
  });

  group('session', () {
    late HttpServer server;
    late HttpClient client;
    late BtrSession session;
    late List<bool> failures;
    bool broken = true;
    const body = 300000;

    Uri origin(String path, {int? deadline}) => Uri.parse(
      'http://127.0.0.1:${server.port}/$path'
      '${deadline == null ? '' : '?deadline=$deadline'}',
    );
    int inSeconds(int seconds) =>
        DateTime.now().millisecondsSinceEpoch ~/ 1000 + seconds;
    String register(List<Uri> origins, {bool audio = false}) =>
        session.register(origins, bitrate: 800000, audio: audio);
    Future<int> get(String url, {int start = 0}) async {
      final request = await client.getUrl(Uri.parse(url))
        ..headers.set('range', 'bytes=$start-');
      final reply = await request.close();
      final size = await reply.fold<int>(0, (sum, chunk) => sum + chunk.length);
      if (reply.statusCode == 206) expect(size, body - start);
      return reply.statusCode;
    }

    setUp(() async {
      BtrSession.resetHistoryForTest();
      broken = true;
      failures = [];
      client = HttpClient();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        ..listen((request) {
          final reply = request.response;
          final status = int.tryParse(request.uri.path.substring(1));
          if (status != null && broken) {
            reply
              ..statusCode = status
              ..close();
            return;
          }
          final range = RegExp(r'^bytes=(\d+)-(\d+)$')
              .firstMatch(request.headers.value('range')!)!;
          final start = int.parse(range[1]!);
          final end = int.parse(range[2]!).clamp(0, body - 1);
          reply
            ..statusCode = 206
            ..headers.set('content-range', 'bytes $start-$end/$body')
            ..contentLength = end - start + 1
            ..add(List.filled(end - start + 1, 7))
            ..close();
        });
      session = await BtrSession.start(
        network: 'wifi',
        speed: () => 1,
        userAgent: 'test',
        log: (_) {},
        onTerminalFailure: ({required likelyExpired}) =>
            failures.add(likelyExpired),
      );
    });
    tearDown(() async {
      session.close();
      client.close(force: true);
      await server.close(force: true);
    });

    test('allOriginsExpired needs a track without any fresh URL', () {
      expect(session.allOriginsExpired, isFalse);
      final old = inSeconds(-5), fresh = inSeconds(3600);
      register([origin('ok', deadline: old), origin('ok', deadline: fresh)]);
      expect(session.allOriginsExpired, isFalse);
      register([origin('ok')], audio: true);
      expect(session.allOriginsExpired, isFalse);
      register([origin('ok', deadline: old)], audio: true);
      expect(session.allOriginsExpired, isTrue);
    });
    test(
      '403/410 from every origin looks expired until data arrives',
      () async {
        final url = register([origin('403'), origin('410')]);
        expect(await get(url), 502);
        expect(session.hasTerminalFailure, isTrue);
        expect(session.sawAuthOrExpiryFailure, isTrue);
        expect(failures, [true]);

        broken = false;
        expect(await get(url), 206);
        expect(session.hasTerminalFailure, isFalse);
        expect(session.sawAuthOrExpiryFailure, isFalse);
        expect(failures, [true]);
      },
    );
    test('other failures do not look expired', () async {
      final url = register([origin('403'), origin('500')]);
      expect(await get(url), 502);
      expect(session.hasTerminalFailure, isTrue);
      expect(session.sawAuthOrExpiryFailure, isFalse);
      expect(failures, [false]);

      register([origin('500', deadline: inSeconds(-5))]);
      expect(await get(url), 502);
      expect(session.sawAuthOrExpiryFailure, isFalse);
      expect(failures, [false, true]);
    });
    test('a single refused origin is no failure', () async {
      expect(await get(register([origin('403'), origin('ok')])), 206);
      expect(session.hasTerminalFailure, isFalse);
      expect(failures, isEmpty);
    });

    test('revive leaves a live listener alone', () async {
      final url = register([origin('ok')]);
      expect(session.isListenerDead, isFalse);
      expect(await session.probeAlive(), isTrue);
      expect(await session.revive(), isTrue);
      expect(session.urlFor(audio: false), url);
      expect(session.urlFor(audio: true), isNull);
    });
    test('revive listens on the same port again', () async {
      final url = register([origin('ok')]);
      expect(await get(url), 206);
      await session.closeListenerForTest();
      expect(await session.probeAlive(), isFalse);
      expect(session.isListenerDead, isTrue);
      expect(await Future.wait([session.revive(), session.revive()]), [
        true,
        true,
      ]);
      expect(session.isListenerDead, isFalse);
      expect(session.urlFor(audio: false), url);
      expect(await get(url, start: 1000), 206);
    });
    test('revive moves if the port has been taken', () async {
      final url = register([origin('ok')]);
      final audio = register([origin('ok')], audio: true);
      await session.closeListenerForTest();
      final thief = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        Uri.parse(url).port,
      );
      addTearDown(thief.close);
      // Whoever took the port accepts connections, so a probe would not tell.
      // dart:io reports the closed listener a little later.
      while (!session.isListenerDead) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(await session.revive(), isFalse);
      expect(session.isListenerDead, isFalse);
      final moved = session.urlFor(audio: false)!;
      expect(Uri.parse(moved).port, isNot(Uri.parse(url).port));
      expect(Uri.parse(moved).path, Uri.parse(url).path);
      expect(
        Uri.parse(session.urlFor(audio: true)!).path,
        Uri.parse(audio).path,
      );
      expect(await get(moved), 206);
    });
    test('a closed session stays closed', () async {
      register([origin('ok')]);
      session.close();
      expect(session.isListenerDead, isTrue);
      expect(await session.probeAlive(), isFalse);
      expect(await session.revive(), isFalse);
      expect(session.urlFor(audio: false), isNull);
    });
  });
}
