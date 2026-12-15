import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/plugin/pl_player/akamai.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const akamaiUrl =
      'https://upos-hz-mirrorakam.akamaized.net/video.m4s?sig=test';
  late HttpServer server;
  late Dio dio;
  late Uint8List payload;
  String? lastRange;

  setUpAll(() {
    payload = Uint8List(akamaiRequestSize);
    for (var i = 0; i < payload.length; i++) {
      payload[i] = i & 0xff;
    }
    payload[0] = 0xFF;
    payload[1] = 0xFE;
    payload[2] = 0x00;
  });

  setUp(() async {
    lastRange = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
      ..listen((request) async {
        lastRange = request.headers.value(HttpHeaders.rangeHeader);
        final response = request.response;
        if (lastRange == 'bytes=0-${akamaiRequestSize - 1}') {
          response
            ..statusCode = HttpStatus.partialContent
            ..headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes 0-${akamaiRequestSize - 1}/${payload.length}',
            )
            ..headers.contentType = ContentType('video', 'mp4')
            ..contentLength = payload.length
            ..add(payload);
        } else {
          response
            ..statusCode = HttpStatus.forbidden
            ..write('open-ended requests are forbidden');
        }
        await response.close();
      });
    dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 5),
        receiveTimeout: const Duration(seconds: 15),
      ),
    );
  });

  tearDown(() async {
    dio.close(force: true);
    await server.close(force: true);
  });

  String localUrl() =>
      'http://${server.address.address}:${server.port}/video.m4s';

  test('bounded Akamai Range gets 206 binary bytes without decoding error',
      () async {
    final headers = akamaiSpeedTestHeaders(akamaiUrl);
    expect(headers, {'range': 'bytes=0-4194303'});

    var received = 0;
    final start = DateTime.now().microsecondsSinceEpoch;
    final response = await dio.get<List<int>>(
      localUrl(),
      options: Options(headers: headers, responseType: ResponseType.bytes),
      onReceiveProgress: (count, total) => received = count,
    );
    final elapsed = DateTime.now().microsecondsSinceEpoch - start;
    final duration = elapsed < 1 ? 1 : elapsed;
    final speed = response.data!.length / duration;

    expect(response.statusCode, HttpStatus.partialContent);
    expect(lastRange, 'bytes=0-4194303');
    expect(response.data!.length, akamaiRequestSize);
    expect(response.data![0], 0xFF);
    expect(response.data![1], 0xFE);
    expect(response.data![2], 0x00);
    expect(received, akamaiRequestSize);
    expect(speed, greaterThan(0));
  });

  test('non-Akamai URLs send no Range header', () async {
    final url = localUrl();
    final headers = akamaiSpeedTestHeaders(url);
    expect(headers, isNull);

    await expectLater(
      dio.get<List<int>>(
        url,
        options: Options(headers: headers, responseType: ResponseType.bytes),
      ),
      throwsA(
        isA<DioException>().having(
          (error) => error.response?.statusCode,
          'statusCode',
          HttpStatus.forbidden,
        ),
      ),
    );
    expect(lastRange, isNull);
  });
}
