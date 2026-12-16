import 'dart:async';

import 'package:PiliPlus/plugin/pl_player/akamai.dart';
import 'package:dio/dio.dart';

typedef CdnSample = ({String host, int bytes, int microseconds});

/// One run per dialog. Several entries may resolve to the same signed URL.
class CdnSpeedTest {
  CdnSpeedTest(this._dio, {this.timeout = const Duration(seconds: 15)});

  final Dio _dio;
  final Duration timeout;
  final _samples = <String, Future<CdnSample>>{};
  final _pending = <CancelToken>{};

  Future<CdnSample> measure(String url) =>
      _samples.putIfAbsent(url, () => _download(url));

  Future<CdnSample> _download(String url) async {
    var uri = Uri.parse(url);
    final token = CancelToken();
    _pending.add(token);
    final clock = Stopwatch()..start();
    var bytes = 0;
    final done = Completer<void>();
    StreamSubscription<List<int>>? subscription;

    void fail(Object error, [StackTrace? stack]) {
      if (!done.isCompleted) done.completeError(error, stack);
    }

    void finish() {
      if (!done.isCompleted) done.complete();
    }

    Future<void> read() async {
      final response = await _dio.get<ResponseBody>(
        url,
        cancelToken: token,
        options: Options(
          headers: akamaiSpeedTestHeaders(url),
          responseType: ResponseType.stream,
        ),
      );
      for (final redirect in response.redirects) {
        uri = uri.resolveUri(redirect.location);
      }
      // Other CDNs may ignore Range. Count the same sample size everywhere
      // without buffering or decoding the media as text.
      subscription = response.data!.stream.listen(
        (chunk) {
          if (done.isCompleted) return;
          bytes += chunk.length;
          if (bytes >= akamaiRequestSize) {
            bytes = akamaiRequestSize;
            finish();
          }
        },
        onDone: finish,
        onError: fail,
      );
      // An adapter can return headers after timeout or dialog disposal.
      if (done.isCompleted) await subscription!.cancel();
    }

    // One deadline covers connection setup and stalls. Keep partial samples.
    final deadline = Timer(timeout, () {
      if (bytes == 0) {
        fail(TimeoutException('测速超时'));
      } else {
        finish();
      }
    });
    try {
      unawaited(token.whenCancel.then(fail));
      unawaited(read().catchError(fail));
      await done.future;
      if (bytes == 0) throw const FormatException('Empty CDN sample');
      final elapsed = clock.elapsedMicroseconds;
      return (
        host: uri.host,
        bytes: bytes,
        microseconds: elapsed == 0 ? 1 : elapsed,
      );
    } finally {
      deadline.cancel();
      _pending.remove(token);
      final cleanup = subscription?.cancel();
      token.cancel();
      await cleanup;
    }
  }

  void close() {
    for (final token in _pending) {
      token.cancel();
    }
    _samples.clear();
    _dio.close(force: true);
  }
}
