import 'package:PiliPlus/models/common/video/cdn_type.dart';

// mpv applies stream-lavf-o to all tracks of one EDL entry.
bool useBoundedRanges(
  String video,
  String? audio, {
  required bool audioOnly,
}) {
  bool matches(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.scheme == 'https' &&
        uri.host == CDNService.akamai.host;
  }

  if (audio == null || audio.isEmpty) return matches(video);
  return matches(audio) && (audioOnly || matches(video));
}
