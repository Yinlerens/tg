# Telegram-iOS Turbo Video Engine

针对 `Telegram-iOS` 官方主线（基线 commit `4334a025cfdfcbf10ed5d98d5f07914797e7c19f`）视频播放卡顿问题（起播慢、播几秒转圈、拖动进度条卡死、非 FastStart MP4 冷启动慢、多实例硬解争抢）的全链路重设计。

## 架构概览

1. **三级“空间换时间”缓存金字塔**：
   - **L1（iOS 内存热窗，32–64 MiB）**：当前播放点前后零磁盘读取延迟，支持内存警告自动释放。
   - **L2（iOS 大容量稀疏磁盘缓存，10–50 GiB LRU）**：512 KiB 对齐分片，打开即后台全速吃满整片，频道滑动静默预加热。
   - **L3（私人边缘 VPS SSD + RAM 缓存，可选）**：通过机房骨干网并发拉取 Telegram DC（自动处理 `FILE_MIGRATE` / `FLOOD_WAIT`），后台零转码重封装非 FastStart MP4（`ffmpeg -c copy -movflags +faststart`），并以 HTTP/2 & HTTP/3 Range 供流。
2. **双上游 + 自动熔断 + 隐私铁律**：
   - 支持私人边缘节点多连接并发 Range 拉流，1.5s 异常自动熔断无感回落到本地 `Postbox.MediaBox`（`.maximum` 优先级）直连 MTProto。
   - **Secret Chat / `SecretFileMediaResource` 强制本地直连，永不经过外部服务器**。
3. **原生硬件管线 + 异形格式兜底**：
   - 本地 `Network.framework` (`NWListener`) 零拷贝 `127.0.0.1` HTTP Range 代理直喂 Apple 原生 `AVPlayer`（硬件解码、HDR、120Hz ProMotion、原生 `AVPictureInPictureController` PiP）与滞回缓冲状态机。
   - 可选接入 `KSPlayer` XCFramework 处理离线 MKV / VP9 / 旧机型软解 AV1。

## 目录结构

- `edge-server/` — Go 私人媒体边缘加速服务（`gotd/td` + 稀疏块缓存 + 零转码 FastStart Remux + Range/Prefetch/Seek API + systemd/Nginx 模板）
- `ios-module/submodules/TurboVideoEngine/` — 独立 Bazel Swift 子模块（低侵入、`-warnings-as-errors` 规范）
- `ios-patches/telegram-ios-turbo.patch` — 经 `git apply --check` 验证的官方主线微创补丁（仅修改 7 个文件）
- `scripts/apply-to-telegram-ios.sh` — macOS 一键注入补丁脚本

---

## 快速上手

### 1. 部署私人边缘加速服务（可选，推荐）

在你的 VPS 上安装 Go 1.24+ 与 `ffmpeg`：

```bash
cd edge-server
go test ./...
CGO_ENABLED=0 go build -ldflags="-s -w" -o tgmedia-edge ./cmd/tgmedia-edge
sudo install -m 0755 tgmedia-edge /usr/local/bin/tgmedia-edge
```

配置 systemd 与 Nginx TLS 反向代理（参考 `edge-server/deploy/tgmedia-edge.service` 与 `tgmedia-edge.nginx.conf.example`，务必保留 `proxy_buffering off;`），然后运行一次副设备登录：

```bash
tgmedia-edge login
sudo systemctl enable --now tgmedia-edge
tgmedia-edge print-token   # 复制 Token 填入 iOS App（安全存于 Keychain）
```

### 2. 使用 Codemagic 云端打包 IPA（推荐，无需 Mac）

仓库根目录已内置 [codemagic.yaml](codemagic.yaml)（使用 `mac_mini_m2` + `fake-codesigning` 自动出 SideStore / AltStore / TrollStore / Feather 可直接重签安装的 `Telegram-Turbo-arm64.ipa`）：

1. 在 Codemagic 导入仓库 `https://github.com/Yinlerens/tg.git`。
2. 在 **Environment variables** 新建分组 **`telegram_creds`**，添加两个加密变量（从 https://my.telegram.org 获取）：
   - `TG_API_ID`
   - `TG_API_HASH`
3. 选择工作流 **`Telegram-iOS Turbo Video (Sideload IPA)`** 点击 **Start new build**。
4. 构建完成后直接下载 Artifacts 中的 `Telegram-Turbo-arm64.ipa` 用 SideStore / AltStore / TrollStore 安装（首次冷编译约 40–60 分钟，后续命中 Bazel 缓存约 5–10 分钟）。

### 2b. 本地 macOS 编译（可选）

```bash
chmod +x scripts/apply-to-telegram-ios.sh
./scripts/apply-to-telegram-ios.sh ~/Telegram-iOS
cd ~/Telegram-iOS
python3 build-system/Make/Make.py \
  --cacheDir="$HOME/telegram-bazel-cache" \
  generateProject \
  --configurationPath="build-system/template_minimal_development_configuration.json" \
  --xcodeManagedCodesigning
```

（可选）如需为离线 MKV / VP9 / 旧机型 AV1 开启 `KSPlayer` Metal 兜底，参考 `ios-module/third-party/KSPlayer/BUILD.example`。

### 3. App 内配置与验收

打开 **设置 -> 数据与存储 -> Turbo 极速视频**：
- 填入你的边缘节点 HTTPS 地址与 Bearer Token，点击 **测试连通性与延迟**。
- 开启实时诊断 HUD 查看 **TTFF / Seek 耗时 / 卡顿次数 / 活跃路径（`L1-RAM`/`L2-SSD`/`KR-VPS`/`LOCAL-MT`/`SECRET-LOCAL`）**，并可随时一键关闭总开关与原版做 A/B 对比。
