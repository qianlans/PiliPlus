import 'package:PiliPlus/common/constants.dart';

/// Mobile updates use the full fork tag supplied as pili.name. The iOS
/// CFBundleShortVersionString alone cannot distinguish two BTR builds.
final class BtrUpdate {
  final String tag;
  final String notes;
  final String downloadUrl;
  final bool newer;

  const BtrUpdate._(this.tag, this.notes, this.downloadUrl, this.newer);

  static final _tag = RegExp(
    r'^(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})-btr\.([1-9]\d{0,8})$',
  );

  static List<int>? _version(Object? tag) {
    if (tag is! String) return null;
    final match = _tag.firstMatch(tag);
    if (match == null) return null;
    return [for (var i = 1; i <= 4; i++) int.parse(match[i]!)];
  }

  static bool _newer(List<int> a, List<int> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return a[i] > b[i];
    }
    return false;
  }

  /// GitHub's list order is not release order. Only consider completed assets
  /// for this platform, so legacy APK-only builds never prompt on iOS.
  static BtrUpdate? select(
    List releases, {
    required String installed,
    required String platform,
    String? androidAbi,
  }) {
    final current = _version(installed);
    if (current == null) return null;
    List<int>? best;
    BtrUpdate? result;
    for (final release in releases.whereType<Map>()) {
      if (release['draft'] != false || release['prerelease'] != false) continue;
      final tag = release['tag_name'];
      final assets = release['assets'];
      if (tag is! String || assets is! List) continue;
      final version = _version(tag);
      if (version == null || (best != null && !_newer(version, best))) continue;
      final name = switch (platform) {
        'ios' => 'PiliPlus_ios_$tag.ipa',
        'android' when androidAbi != null && androidAbi.isNotEmpty =>
          'PiliPlus_android_${tag}_$androidAbi.apk',
        _ => null,
      };
      if (name == null) return null;
      final url = '${Constants.sourceCodeUrl}/releases/download/$tag/$name';
      if (!assets.whereType<Map>().any(
        (a) =>
            a['name'] == name &&
            a['state'] == 'uploaded' &&
            a['browser_download_url'] == url,
      )) {
        continue;
      }
      best = version;
      result = BtrUpdate._(
        tag,
        release['body'] is String ? release['body'] : '',
        url,
        _newer(version, current),
      );
    }
    return result;
  }
}
