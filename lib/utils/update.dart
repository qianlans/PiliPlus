import 'dart:io' show Platform;

import 'package:PiliPlus/build_config.dart';
import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/btr_update.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

abstract final class Update {
  // 检查更新
  static Future<void> checkUpdate([bool isAuto = true]) async {
    if (kDebugMode) return;
    SmartDialog.dismiss();
    try {
      final mobile = Platform.isAndroid || Platform.isIOS;
      final res = await Request().get(
        Api.latestApp,
        queryParameters: mobile ? const {'per_page': 100} : null,
        options: Options(
          headers: {'user-agent': BrowserUa.mob},
          extra: {'account': const NoAccount()},
        ),
      );
      final releases = res.data;
      if (releases is! List || releases.isEmpty) {
        if (!isAuto) {
          SmartDialog.showToast('检查更新失败，GitHub接口未返回数据，请检查网络');
        }
        return;
      }
      final String tag;
      final String notes;
      final bool newer;
      final void Function(String? ext) download;
      if (mobile) {
        final abi = Platform.isAndroid
            ? (await DeviceInfoPlugin().androidInfo).supportedAbis.firstOrNull
            : null;
        final update = BtrUpdate.select(
          releases,
          installed: BuildConfig.versionName,
          platform: Platform.operatingSystem,
          androidAbi: abi,
        );
        if (update == null) {
          if (!isAuto) SmartDialog.showToast('未找到适用于当前设备的 BTR 正式版');
          return;
        }
        tag = update.tag;
        notes = update.notes;
        newer = update.newer;
        download = (_) {
          SmartDialog.dismiss();
          PageUtils.launchURL(update.downloadUrl);
        };
      } else {
        // Desktop packages are still built with the upstream version scheme.
        final data = releases.whereType<Map>().firstWhere(
          (r) => r['draft'] == false && r['prerelease'] == false,
        );
        tag = data['tag_name'];
        notes = data['body'] ?? '';
        final created = DateTime.parse(data['created_at']);
        newer =
            tag != BuildConfig.versionName &&
            BuildConfig.buildTime < created.millisecondsSinceEpoch ~/ 1000;
        download = (ext) => _downloadDesktop(data, ext: ext);
      }
      if (!newer) {
        if (!isAuto) {
          SmartDialog.showToast('已是最新版本');
        }
      } else {
        SmartDialog.show(
          animationType: SmartAnimationType.centerFade_otherSlide,
          builder: (context) {
            final colorScheme = ColorScheme.of(context);
            Widget downloadBtn(String text, {String? ext}) => TextButton(
              onPressed: () => download(ext),
              child: Text(text),
            );
            return AlertDialog(
              title: const Text('🎉 发现新版本 '),
              content: SizedBox(
                height: 280,
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tag,
                        style: const TextStyle(fontSize: 20),
                      ),
                      const SizedBox(height: 8),
                      Text(notes),
                      TextButton(
                        onPressed: () => PageUtils.launchURL(
                          '${Constants.sourceCodeUrl}/commits/$tag',
                        ),
                        child: Text(
                          "点此查看完整更新(即commit)内容",
                          style: TextStyle(color: colorScheme.primary),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                if (isAuto)
                  TextButton(
                    onPressed: () {
                      SmartDialog.dismiss();
                      GStorage.setting.put(SettingBoxKey.autoUpdate, false);
                    },
                    child: Text(
                      '不再提醒',
                      style: TextStyle(color: colorScheme.outline),
                    ),
                  ),
                TextButton(
                  onPressed: SmartDialog.dismiss,
                  child: Text(
                    '取消',
                    style: TextStyle(color: colorScheme.outline),
                  ),
                ),
                if (Platform.isWindows) ...[
                  downloadBtn('zip', ext: 'zip'),
                  downloadBtn('exe', ext: 'exe'),
                ] else if (Platform.isLinux) ...[
                  downloadBtn('rpm', ext: 'rpm'),
                  downloadBtn('deb', ext: 'deb'),
                  downloadBtn('targz', ext: 'tar.gz'),
                ] else
                  downloadBtn(Platform.isIOS ? '下载 IPA' : 'GitHub'),
              ],
            );
          },
        );
      }
    } catch (e) {
      if (!isAuto) SmartDialog.showToast('检查更新失败，请稍后重试');
      if (kDebugMode) debugPrint('failed to check update: $e');
    }
  }

  static void _downloadDesktop(Map data, {String? ext}) {
    SmartDialog.dismiss();
    final assets = data['assets'];
    if (assets is List) {
      for (final asset in assets.whereType<Map>()) {
        final name = asset['name'];
        final url = asset['browser_download_url'];
        if (url is String &&
            name is String &&
            name.contains(Platform.operatingSystem) &&
            (ext == null || name.endsWith('.$ext'))) {
          PageUtils.launchURL(url);
          return;
        }
      }
    }
    PageUtils.launchURL('${Constants.sourceCodeUrl}/releases/latest');
  }
}
