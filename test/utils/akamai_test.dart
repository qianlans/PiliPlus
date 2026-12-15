import 'package:PiliPlus/plugin/pl_player/akamai.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const host = 'upos-hz-mirrorakam.akamaized.net';
  const url = 'https://$host/path?sig=a%2Bb';
  const other = 'https://other.example/?cdn=$host';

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
