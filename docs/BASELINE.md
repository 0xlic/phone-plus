# Paneo 基线与真机验收

本页区分最初的 macOS 移植基线和 Paneo 改名后的验证结果；当前连接功能见 [README](../README.md)。

- 上游：[da-itda/wireless-adb-reconnect](https://github.com/da-itda/wireless-adb-reconnect/tree/bbba28b91fecc43134f0de657b3734dbd0ff5842)，Fork 基线 `bbba28b91fecc43134f0de657b3734dbd0ff5842`，保留原 MIT 许可证和版权声明。
- 最初移植的版本为 `0.1.0`。现在的构建产物为 `dist/Paneo.app`，Bundle ID 仍为 `io.github.0xlic.phone-plus`。部署目标仍为 macOS 13，保留 arm64 和 x86_64 构建，优先在 Apple Silicon 上验证。
- 首次从上游移植时未迁移上游偏好设置。改名为 Paneo 后，应用支持目录和日志路径保留原技术标识；仍沿用同一 macOS 用户的 ADB 授权密钥，无需重建或复制密钥。当前版本使用独立的 `5038` ADB 服务。
- 应用内不检查或安装更新；本地签名不等同于 Apple 公证。

## 本地冒烟验证

在仓库根目录构建，默认不安装到 `/Applications`。启动应用的 `--snapshot` 模式验证视图能渲染，不连接手机、不启动 ADB server。

```bash
./mac/build_app.sh
app="dist/Paneo.app"
plutil -lint "$app/Contents/Info.plist"
codesign --verify --deep --strict "$app"
lipo -archs "$app/Contents/MacOS/paneo"
PANEO_LANG=zh-Hans "$app/Contents/MacOS/paneo" --snapshot "$(mktemp -d)"
```

- **改名前的验证记录**：在 Apple Silicon（macOS 27.2）上通过签名、Info.plist 和双架构检查，生成 20 张简体中文界面快照。用户在 Android 真机上确认可连接。
- **改名后的 Paneo 冒烟验证**：在 Apple Silicon（macOS 27.2）上验证了 Info.plist、ad-hoc 签名及 `arm64` 和 `x86_64` 双架构；简体中文快照模式生成 22 张界面 PNG。本次未复测 Android 真机连接，未在 Intel Mac 上运行，也未验证公证。

## 待验收：Android 真机

1. 安装到 `/Applications`，允许 macOS 本地网络访问。手机开启无线调试，使用 GUI 的配对码入口，填入手机配对弹窗显示的地址、端口与六位码，确认无需扫码或打开终端。
2. 关闭并重新打开客户端，之后分别验证 Mac 休眠唤醒、手机 Wi-Fi 重连、调试连接端口变化。授权有效且无线调试可用时，确认能自动发现或一键恢复，不要求重新配对。
3. 关闭手机无线调试，确认诊断提示；手动开启后确认复用授权。点击开始镜像，确认未连接时会先尝试恢复，随后在独立窗口完整镜像。关闭窗口、退出客户端，确认手机无线调试和配对授权未被撤销。
4. 记录 macOS / Android / platform-tools / scrcpy 版本和设备型号。后续在同一设备上另行验证高清参数、应用名称和真实图标、虚拟显示器和并行会话；本基线未实现新版启动器、多窗口或自定义画质，也未验证 Android Wi-Fi 2.0 行为。

## 待验收：投屏尺寸

1. 用支持 `--flex-display` 的 scrcpy 打开一个适配平板的应用，把窗口从窄竖屏拖成宽横屏；确认内容重新排版，而非仅拉伸画面。打开第二个应用并设置不同的尺寸，退出 Paneo 后重新启动，确认两个应用分别恢复尺寸。
2. 点击第一个投屏窗口右上角的重置按钮，确认只有它恢复默认值，菜单栏面板不再显示重置菜单。切换手机配置，验证另一份配置的同包名应用不受影响。
3. 单独打开整屏投屏，在非全屏状态下拖动窗口，关闭并重新打开。确认恢复 Mac 窗口大小、手机画面不变形、应用的独立尺寸不变。另用不支持 `--flex-display` 的旧版 scrcpy 确认仍可按原方式启动应用窗口。

4. 对飞牛和小红书分别选择「高清平板（横屏）」，关闭原投屏窗口后重新打开。对比自由拖动模式下相近大小的窗口，检查 Retina 上文字与图标的清晰度。进入支持大屏的详情页验证是否切换布局；未适配的页面仍是原布局，但缩放时不应变形。

## 待验收：USB 连接

1. 关闭 Wi‑Fi 和手机上的无线调试，不授予 Paneo 本地网络权限。使用数据线连接手机，在向导选择 USB，并开启手机 USB 调试。
2. 在手机上未授权时，确认向导显示等待授权且不能完成连接。授权这台 Mac 后，确认能连接和投屏；拔线应断开，再插上原手机后应能重连。
3. 在原手机拔线后接入另一部手机，确认不会将另一部手机当成原手机重连。另验证已保存的 Wi‑Fi 配置仍能使用二维码／配对码及无线重连。
