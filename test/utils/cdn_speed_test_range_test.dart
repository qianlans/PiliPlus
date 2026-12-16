import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/pages/setting/widgets/cdn_speed_test.dart';
import 'package:PiliPlus/plugin/pl_player/akamai.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';

// Deliberately ignore CancelToken: the probe must own its body subscription
// even if an adapter returns headers late or never closes the response.
class _ControlledDio extends DioForNative {
  final headers = Completer<ResponseBody>();

  @override
  Future<Response<T>> fetch<T>(RequestOptions requestOptions) async =>
      Response<T>(
        requestOptions: requestOptions,
        data: await headers.future as T,
      );
}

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

  group('response ownership', () {
    late _ControlledDio client;
    late StreamController<Uint8List> body;
    late Completer<void> listening;

    setUp(() {
      probe.close();
      client = _ControlledDio();
      listening = Completer<void>();
      body = StreamController<Uint8List>(onListen: listening.complete);
      probe = CdnSpeedTest(client, timeout: const Duration(milliseconds: 100));
    });

    tearDown(() async {
      await body.close();
    });

    for (final count in [0, 3]) {
      test('deadline cancels a stalled stream with $count bytes', () async {
        var released = false;
        body.onCancel = () async {
          await Future<void>.delayed(Duration.zero);
          released = true;
        };
        client.headers.complete(ResponseBody(body.stream, 200));
        if (count > 0) body.add(Uint8List(count));
        final sample = probe.measure(local);
        if (count > 0) {
          expect((await sample).bytes, count);
        } else {
          await expectLater(sample, throwsA(isA<TimeoutException>()));
        }
        expect(released, isTrue);
        expect(body.hasListener, isFalse);
        body.addError(const SocketException('late reset'));
      });
    }

    test(
      'close cancels an active stream without waiting for timeout',
      () async {
        client.headers.complete(ResponseBody(body.stream, 200));
        final result = expectLater(
          probe.measure(local),
          throwsA(isA<DioException>()),
        );
        await listening.future;
        probe.close();
        await result;
        expect(body.hasListener, isFalse);
      },
    );

    test('headers after timeout cannot leave a new listener', () async {
      await expectLater(probe.measure(local), throwsA(isA<TimeoutException>()));
      client.headers.complete(ResponseBody(body.stream, 200));
      await listening.future;
      expect(body.hasListener, isFalse);
    });
  });
}
