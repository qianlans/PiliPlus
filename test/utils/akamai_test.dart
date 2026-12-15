import 'package:PiliPlus/plugin/pl_player/akamai.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const host = 'upos-hz-mirrorakam.akamaized.net';
  const url = 'https://$host/path?sig=a%2Bb';
  const other = 'https://other.example/?cdn=$host';

  test('isAkamaiUrl requires the exact HTTPS host', () {
    expect(akamaiRequestSize, 4 * 1024 * 1024);
    expect(isAkamaiUrl(url), isTrue);
    for (final bad in [
      other,
      'https://$host.example/',
      'https://evil.example/?url=https://$host/path',
      'https://evil.example$host/path',
      'http://$host/',
      '',
      'not a url',
    ]) {
      expect(isAkamaiUrl(bad), isFalse, reason: bad);
    }
    expect(isAkamaiUrl('https://$host:443/path'), isTrue);
  });

  test('akamaiSpeedTestHeaders only adds bounded Range for Akamai', () {
    expect(akamaiSpeedTestHeaders(url), {
      'range': 'bytes=0-${akamaiRequestSize - 1}',
    });
    expect(akamaiSpeedTestHeaders('https://$host:443/video.m4s'), {
      'range': 'bytes=0-4194303',
    });
    for (final bad in [
      other,
      'https://$host.example/',
      'https://evil.example/?url=https://$host/path',
      'http://$host/',
      'http://127.0.0.1:8080/video.m4s',
      '',
      'not a url',
    ]) {
      expect(akamaiSpeedTestHeaders(bad), isNull, reason: bad);
    }
  });

  test('only active tracks must use the exact HTTPS host', () {
    expect(useBoundedRanges(url, url, audioOnly: false), isTrue);
    expect(useBoundedRanges(url, null, audioOnly: false), isTrue);
    expect(useBoundedRanges(other, url, audioOnly: true), isTrue);
    expect(useBoundedRanges(other, url, audioOnly: false), isFalse);
    expect(useBoundedRanges(url, other, audioOnly: true), isFalse);
    expect(useBoundedRanges(url, other, audioOnly: false), isFalse);
    for (final bad in [other, 'https://$host.example/', 'http://$host/']) {
      expect(useBoundedRanges(bad, '', audioOnly: false), isFalse);
    }
  });
}
