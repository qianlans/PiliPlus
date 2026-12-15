import 'package:PiliPlus/models/common/video/cdn_type.dart';

const akamaiRequestSize = 4 * 1024 * 1024;

bool isAkamaiUrl(String url) {
  final uri = Uri.tryParse(url);
  return uri != null &&
      uri.scheme == 'https' &&
      uri.host == CDNService.akamai.host;
}

Map<String, String>? akamaiSpeedTestHeaders(String url) {
  if (!isAkamaiUrl(url)) return null;
  return {'range': 'bytes=0-${akamaiRequestSize - 1}'};
}

// mpv applies stream-lavf-o to all tracks of one EDL entry.
bool useBoundedRanges(
  String video,
  String? audio, {
  required bool audioOnly,
}) {
  if (audio == null || audio.isEmpty) return isAkamaiUrl(video);
  return isAkamaiUrl(audio) && (audioOnly || isAkamaiUrl(video));
}
