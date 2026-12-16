import 'package:PiliPlus/models/common/video/cdn_type.dart';

const akamaiRequestSize = 4 * 1024 * 1024;

bool isAkamaiUrl(String url) {
  final uri = Uri.tryParse(url);
  return uri != null &&
      uri.scheme == 'https' &&
      uri.port == 443 &&
      uri.userInfo.isEmpty &&
      !uri.hasFragment &&
      uri.host == CDNService.akamai.host;
}

Map<String, String>? akamaiSpeedTestHeaders(String url) {
  if (!isAkamaiUrl(url)) return null;
  return {'range': 'bytes=0-${akamaiRequestSize - 1}'};
}

// mpv applies stream-lavf-o to all tracks of one EDL entry.
bool useBoundedRanges(String video, String? audio, {required bool audioOnly}) {
  if (audio == null || audio.isEmpty) return isAkamaiUrl(video);
  return isAkamaiUrl(audio) && (audioOnly || isAkamaiUrl(video));
}

/// Selects the tracks that need a bounded loopback transport. mpv's option
/// applies to the whole EDL and is not available in all native builds.
({bool video, bool audio}) akamaiProxyTracks(
  String video,
  String? audio, {
  required bool audioOnly,
  required bool nativeBoundedRanges,
}) {
  final hasAudio = audio != null && audio.isNotEmpty;
  if (nativeBoundedRanges &&
      useBoundedRanges(video, audio, audioOnly: audioOnly)) {
    return (video: false, audio: false);
  }
  return (
    video: (!audioOnly || !hasAudio) && isAkamaiUrl(video),
    audio: hasAudio && isAkamaiUrl(audio),
  );
}

/// Only enable the native option for tracks with compatible transports.
bool useNativeBoundedRanges(
  String video,
  String? audio, {
  required bool audioOnly,
  required bool nativeBoundedRanges,
  required bool videoProxied,
  required bool audioProxied,
}) {
  if (!nativeBoundedRanges) return false;
  final hasAudio = audio != null && audio.isNotEmpty;
  final videoBounded = videoProxied || isAkamaiUrl(video);
  if (!hasAudio) return videoBounded;
  final audioBounded = audioProxied || isAkamaiUrl(audio);
  return audioBounded && (audioOnly || videoBounded);
}
