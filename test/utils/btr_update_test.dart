import 'package:PiliPlus/utils/btr_update.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const base = 'https://github.com/qianlans/PiliPlus/releases/download';
  const old = '2.2.1-btr.2';
  const next = '2.2.1-btr.3';

  Map<String, dynamic> asset(String tag, String name) => {
    'name': name,
    'state': 'uploaded',
    'browser_download_url': '$base/$tag/$name',
  };

  Map<String, dynamic> release(String tag, {List? assets}) => {
    'tag_name': tag,
    'draft': false,
    'prerelease': false,
    'body': 'notes for $tag',
    'assets': assets ?? [asset(tag, 'PiliPlus_ios_$tag.ipa')],
  };

  BtrUpdate? ios(List releases, {String installed = old}) =>
      BtrUpdate.select(releases, installed: installed, platform: 'ios');

  test('rejects draft, pre-release, upstream and non-canonical tags', () {
    final result = ios([
      null,
      {},
      {'tag_name': '3.1.0-btr.1', 'assets': 'broken'},
      release('99.0.0-btr.1')..['draft'] = true,
      release('8.0.0-btr.2')..['prerelease'] = true,
      for (final tag in [
        '9.0.1',
        'v8.0.0-btr.2',
        '8.0.0-btr.5-rc',
        '8.0.0-btr.9+2',
        '8.0.0-btr.05',
        '8.0.0-btr.0',
        '8.0.0-btr.4\n',
      ])
        release(tag),
      release(next),
    ]);
    expect(result?.tag, next);
    expect(result?.notes, 'notes for $next');
    expect(result?.newer, isTrue);
  });

  test('numeric fork serial beats feed order and misleading dates', () {
    final result = ios([
      release('2.2.1-btr.9')..['created_at'] = '2099-01-01',
      release('2.2.1-btr.10')..['created_at'] = 'yesterday',
      release('2.2.1-btr.1'),
    ], installed: '2.2.1-btr.9');
    expect(result?.tag, '2.2.1-btr.10');
    expect(result?.newer, isTrue);
  });

  test('upstream numeric fields precede fork serial, no downgrade', () {
    final rows = [
      release('2.10.0-btr.1'),
      release('2.9.99-btr.99'),
      release('1.99.99-btr.99'),
    ];
    expect(ios(rows)?.tag, '2.10.0-btr.1');
    expect(ios(rows, installed: '2.10.0-btr.1')?.newer, isFalse);
    expect(ios(rows, installed: '2.10.1-btr.1')?.newer, isFalse);
    expect(ios(rows, installed: '3.0.0-btr.1')?.newer, isFalse);
  });

  test('unknown builds cannot be silently moved to another channel', () {
    for (final installed in ['SNAPSHOT', '2.2.1', '2.2.1-deadbeef']) {
      expect(ios([release(next)], installed: installed), isNull);
    }
  });

  test('iOS requires an uploaded exact asset, matching tag and fork URL', () {
    const name = 'PiliPlus_ios_$next.ipa';
    final junk = [
      null,
      {},
      for (final other in [
        '$name.sha256',
        'PiliPlus_iOS_$next.ipa',
        'PiliPlus_ios_$old.ipa',
        'PiliPlus_ios_$next.zip',
        'PiliPlus_android_${next}_arm64-v8a.apk',
      ])
        asset(next, other),
      asset(next, name)..['state'] = 'starter',
      asset(next, name)..['browser_download_url'] = 'https://example.org/$name',
      asset(old, name),
    ];
    expect(ios([release(next, assets: junk)]), isNull);
    final exact = asset(next, name);
    final rows = [
      release(next, assets: [...junk, exact]),
    ];
    expect(ios(rows)?.downloadUrl, '$base/$next/$name');
  });

  test('APK-only .2 uses its exact ABI and never advertises an IPA', () {
    const name = 'PiliPlus_android_${old}_arm64-v8a.apk';
    final rows = [
      release(next),
      release(
        old,
        assets: [
          asset(old, '$name.sha256'),
          asset(old, 'PiliPlus_android_${old}_DEBUG-SIGNED_arm64-v8a.apk'),
          asset(old, 'PiliPlus_android_${next}_arm64-v8a.apk'),
          asset(old, name),
        ],
      ),
    ];
    BtrUpdate? android(String? abi) => BtrUpdate.select(
      rows,
      installed: '2.2.1-btr.1',
      platform: 'android',
      androidAbi: abi,
    );
    expect(ios([rows.last]), isNull);
    expect(android(null), isNull);
    expect(android('x86_64'), isNull);
    expect(android('arm64-v8a')?.downloadUrl, '$base/$old/$name');
    expect(android('arm64-v8a')?.newer, isTrue);
  });
}
