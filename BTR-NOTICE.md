# PiliPlus BTR（非官方修改版）

此版本为基于上游 [bggRGjQaUbCoE/PiliPlus](https://github.com/bggRGjQaUbCoE/PiliPlus) 在原 GPL-3.0 许可下维护的非官方修复版，发布于 [qianlans/PiliPlus](https://github.com/qianlans/PiliPlus)。问题反馈请提交至本 fork 仓库的 Issues，勿将本修改版问题反馈至上游。

## 主要改动

1. **Akamai 点播 4 MiB 有界 Range 修复**：仅在实际播放轨道均为 `https://upos-hz-mirrorakam.akamaized.net` 点播时启用 FFmpeg `stream-lavf-o=request_size=4194304`，保留原始签名 URL。
2. **BTR 点播选优（`自动选优（BTR 点播）`）**：独立实现 Dart 本机回环按序 Range 代理与多节点选优，设计参考 [BiliBTR 9995d58](https://github.com/lwjlw/io.github.lwjlw.bilibtr/tree/9995d58b515a7a6c7ee24ee13b9787777ceb0048) 的节点测速、按序并发与慢请求补偿，以及 [PiliPlus btr 分支 e133cd9](https://github.com/nishuodedui1145-del/PiliPlus/tree/e133cd90fe3a518aa986e58145912d21bfe8706f) 的本机代理架构。未打包 LSPosed 模块，未复制上述项目源码。
3. **独立包名与应用内更新**：使用包名 `com.example.piliplus.btr`（应用名 `PiliPlus BTR`），与官方正式版和上游 PR 测试版并存；应用内更新指向本 fork 的 Releases。

## 本地构建

按上游流程准备对应版本的 Android Flutter 环境并运行 `lib/scripts/patch.ps1 android` 后执行：

```sh
flutter build apk --release \
  --split-per-abi \
  --target-platform android-arm64 \
  --android-project-arg btr=1 \
  --dart-define-from-file=pili_release.json \
  --dart-define=BTR_DEFAULT=true \
  --dart-define=BTR_DIAG_LOG=false \
  --no-pub
```

主要回归测试位于 `test/utils/btr_session_test.dart`、`test/utils/akamai_test.dart` 和 `test/utils/cdn_url_test.dart`。
