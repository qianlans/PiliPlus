import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/pages/setting/widgets/cdn_speed_test.dart';
import 'package:PiliPlus/plugin/pl_player/akamai.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const akamai = 'https://upos-hz-mirrorakam.akamaized.net/a?sig=a%2Bb';
  late HttpServer server;
  late CdnSpeedTest probe;
  late Dio dio;
  late String local;
  late List<String?> ranges;

  setUp(() async {
    ranges = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    local = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      ranges.add(range);
      final response = request.response;
      switch (request.uri.path) {
        case '/a':
          if (range != 'bytes=0-4194303') {
            response.statusCode = 403;
          } else {
            response
              ..statusCode = 206
              ..headers.set('content-range', 'bytes 0-2/3')
              ..add([0xff, 0xfe, 0]);
          }
        case '/large':
          response.add(Uint8List(akamaiRequestSize + 1));
        case '/redirect':
          await response.redirect(
            Uri.parse('http://localhost:${server.port}/large'),
          );
          return;
        case '/stalled':
          return;
        case '/partial':
          response
            ..bufferOutput = false
            ..add([1, 2, 3]);
          await response.flush();
          return;
        case '/forbidden':
          response.statusCode = 403;
      }
      await response.close();
    });
    dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == akamai) options.path = '$local/a?sig=a%2Bb';
            handler.next(options);
          },
        ),
      );
    probe = CdnSpeedTest(dio, timeout: const Duration(seconds: 1));
  });

  tearDown(() async {
    probe.close();
    await server.close(force: true);
  });

  test(
    'Akamai uses a bounded range and counts short binary responses',
    () async {
      final result = await probe.measure(akamai);
      expect(result.bytes, 3);
      expect(result.microseconds, greaterThan(0));
      expect(await probe.measure(akamai), result);
      expect(ranges, ['bytes=0-4194303']);
    },
  );

  test(
    'other CDNs keep their headers, cap bytes and report redirects',
    () async {
      final result = await probe.measure('$local/redirect');
      expect(result.bytes, akamaiRequestSize);
      expect(result.host, 'localhost');
      expect(ranges, [null, null]);
    },
  );

  test('different signatures use separate samples', () async {
    await probe.measure('$local/large?sig=A');
    await probe.measure('$local/large?sig=B');
    expect(ranges, hasLength(2));
  });

  test('zero bytes, HTTP failure and no progress are not successes', () async {
    await expectLater(probe.measure('$local/empty'), throwsFormatException);
    await expectLater(
      probe.measure('$local/forbidden'),
      throwsA(isA<DioException>()),
    );
    await expectLater(
      probe.measure('$local/stalled'),
      throwsA(isA<TimeoutException>()),
    );
  });

  test(
    'a stalled response still reports bytes received before the deadline',
    () async {
      expect((await probe.measure('$local/partial')).bytes, 3);
    },
  );
}
