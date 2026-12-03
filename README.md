# Paneo

<img src="assets/icon.png" width="128" height="128" alt="Paneo 应用图标">

**通过 Wi‑Fi 或 USB 将 Android 手机连接到 Mac，并用 scrcpy 投屏和操控手机。**

[快速开始](#快速开始) · [排障指南](docs/TROUBLESHOOTING.md) · [项目计划](docs/PLAN.md) · [验证基线](docs/BASELINE.md)

Paneo 是仅面向 macOS 的菜单栏应用，构建目标为 macOS 13 及以上，优先在 Apple Silicon 上验证。改名后的版本已在 Apple Silicon 上完成构建和界面冒烟验证。用户曾在旧版上确认可连接 Android 真机；本次未复测真机连接。Android 的无线调试在 Wi‑Fi 切换或重新开启时可能换 IP 或端口。Paneo 会尝试重新发现当前选中的手机，不会在失败后自动切换到别的手机。

## 目前可用

- **界面语言**：支持英文、简体中文和繁体中文。Paneo 跟随 macOS 的语言偏好，找不到匹配语言时使用英文。
- **Wi‑Fi 配对与重连**：需要手机具备 Android 11 起提供的无线调试功能；这不是已验证的 Android 版本范围。可以用二维码或配对码配对。菜单栏提供连接状态、手动重连、IP 与端口复制和诊断。
- **USB 连接**：使用支持数据传输的 USB 线，开启手机的 USB 调试并在手机上授权这台 Mac。无需 Wi‑Fi、无线配对或 macOS 本地网络权限。
- **屏幕镜像**：通过 [scrcpy](https://github.com/Genymobile/scrcpy) 经 Wi‑Fi 或 USB 投屏和操作手机。启动镜像时如已断连，应用会先尝试重连。保留既有的码率档位、声音、窗口置顶、关闭手机屏幕和录制选项。
- **多手机设置**：在菜单栏的「设置…」中添加、切换、重连或移除手机。每个手机配置有独立的镜像设置；同一部手机可分别保存 Wi‑Fi 和 USB 配置。浏览配置不会改变连接；Paneo 同一时间只使用一个手机配置。安装和添加手机时，应用会按需打开向导。
- **投屏应用**：在已连接手机的「投屏应用」中搜索并添加应用，设置显示名和顺序，然后从菜单栏或 Finder 启动独立投屏窗口。每个手机配置独立保存 macOS `.app` 快捷方式，`~/Applications/Paneo` 只链接到当前使用的配置；应用仍在手机上运行。详见[添加和打开投屏应用](#添加和打开投屏应用)。

**尚未完成**：手动指定编码分辨率、帧率和编码器的高级配置。应用内更新检查和自动更新暂时禁用。

## 快速开始

1. 从 [0xlic/phone-plus](https://github.com/0xlic/phone-plus) 的[发布页](https://github.com/0xlic/phone-plus/releases)下载 `paneo-<version>-mac.zip`（如有）并解压，或[从源码构建](#从源码构建)。打开 `Paneo.app`，按向导安装到 `/Applications`。
2. 在向导的「连接方式」页面选择 **Wi‑Fi** 或 **USB**。应用只在 `/Applications` 中运行时进行配对、连接和镜像。
   - **Wi‑Fi**：将 Mac 和手机连到同一 Wi‑Fi。当 macOS 提示时允许访问本地网络；如果曾拒绝，可在「系统设置 → 隐私与安全性 → 本地网络」开启。在手机上打开「设置 → 开发者选项 → 无线调试」，选择「使用二维码配对设备」并扫描应用中的二维码；也可在双方切换到配对码方式，再将手机弹窗显示的 IP:端口和六位配对码填入应用。
   - **USB**：用支持数据传输的 USB 线将手机接到 Mac，在手机上打开「设置 → 开发者选项 → USB 调试」。解锁手机，在「允许 USB 调试吗？」提示中授权这台 Mac。向导检测到手机后，点「连接」。USB 不需要 Wi‑Fi、无线调试或 macOS 本地网络权限；拔线后，重新插上数据线即可再次连接。
3. 要投屏，确认已安装 scrcpy，然后点击菜单栏中的 Paneo 图标，在卡片中点击「投屏」。未安装时，可以使用向导，或自行运行 `brew install scrcpy`。

添加手机后，Paneo 会在 `~/Applications/Paneo Devices` 中自动生成以手机命名的 Mac App。同名设备会在文件名后加编号。双击设备 App 会打开 Paneo、切换到该手机，并在连接后开始整屏投屏。如果正在投屏另一台设备，Paneo 会结束原来的投屏。再次打开同一设备的 App 会把现有投屏窗口切到前台。重命名或移除手机配置时，对应的 App 会同步更新或删除。

> Paneo 沿用用户级 ADB 密钥，但使用独立的本机 ADB 服务（`5038`），不会停止 Android Studio 或终端在默认端口 `5037` 启动的 ADB 服务。

## 添加和打开投屏应用

1. 在菜单栏打开「设置…」，选中已连接的手机，再到「投屏应用 → 添加应用…」搜索并选择要添加的应用。连接手机时会自动刷新已安装的应用列表，也可以在选择窗口中点按「刷新应用」。读取列表需要支持 `--list-apps` 的 scrcpy。
2. 添加后，Paneo 会在 `~/Library/Application Support/Paneo/Shortcuts.noindex/<配置 UUID>/` 生成快捷方式，以应用名命名，并从手机读取应用图标。切换当前手机时，`~/Applications/Paneo` 会改为链接到新配置的目录；没有选用手机时会移除链接。只在设置中浏览其他手机不会切换链接。未连接或暂时无法读取图标时，会保留已有图标，没有缓存才使用默认图标。在「投屏应用」中点按「在 Finder 中显示」即可找到快捷方式。更改名称会同步更新快捷方式；只有同一配置目录内重名才需要编号。移除手机配置会清理它生成的快捷方式，不影响其他配置，也不会卸载手机上的应用。
3. 每个快捷方式都绑定到添加该应用时所选的手机。打开快捷方式时，如果手机已断开连接，Paneo 会先尝试重新连接；如果需要从另一部正在投屏的手机切换，会先询问是否结束那部手机的投屏。
4. 独立投屏窗口在 Dock 中使用该 Android 应用的图标。图标尚未缓存或 scrcpy 不支持自定义图标时，保留默认图标；整机投屏不受影响。

### 调整和记住投屏大小

- **跟随手机（默认）**：单应用投屏按手机主屏的尺寸和像素密度创建虚拟屏；手机是竖屏时默认按竖屏比例打开。Mac 窗口只等比缩放，不套用以前自由调整保存的尺寸；点击窗口右上角的重置按钮可恢复默认大小。
- **自由调整**：在「设置… → 投屏应用」为指定应用选择该模式后，窗口解除比例锁定并可自由拖动。Paneo 会将 Android 虚拟屏与 Mac 逻辑窗口点数解耦，按窗口比例创建贴近手机原生 DPI 的高分辨率虚拟屏（保留 Retina 清晰度，并避免低 DPI 导致的微信等应用排版异常）。仅等比缩放窗口时直接高清缩放不闪烁；大幅改变宽高比或跨越大屏断点后，松手稳定时会在原位重应用匹配的高清虚拟屏，并按手机配置和应用分别记住窗口大小。点击窗口右上角的重置按钮可恢复默认比例。
- **高清平板模式**：在「设置… → 投屏应用」为指定应用选择该模式，关闭原来的投屏窗口后重新打开。虚拟屏采用 16:10 高 DPI 宽屏（高密度手机为 2560 × 1600 / 420 dpi，常规手机为 1920 × 1200 / 320 dpi，约 960 × 600 dp，与 960 × 600 点 Mac 窗口 1:1 匹配并满足 Retina 清晰度），并在创建后锁定该虚拟屏的横屏方向（类似实体 Android 平板，不影响手机主屏）。是否出现列表＋详情等布局取决于应用本身；强制竖屏应用会在宽屏内居中显示。等比缩放后同样可点击窗口右上角的重置按钮恢复默认大小；如果更偏好手机竖屏，可以切回「跟随手机（默认）」。
- **整屏投屏**：拖动调整的是 Mac 窗口大小，画面仍保持手机的宽高比。Paneo 按手机配置记住这个窗口的大小；它不会更改手机分辨率，也不会覆盖单应用的尺寸。

### 手动添加 Android 应用图标

需要已安装新版 Paneo 并通过 Wi‑Fi 或 USB 添加手机，以及支持 `--new-display` 和 `--start-app` 的 scrcpy（3.0 或更新版）。准备要启动的 Android **包名**、图标显示名，以及该应用的正方形 PNG（建议 512 × 512 或以上）或 ICNS。这个手动安装工具不读取手机图标；要从手机枚举应用，请使用「设置… → 投屏应用」。

```bash
helper="/Applications/Paneo.app/Contents/Helpers/paneo-native-installer"
"$helper" install --package com.example.android --name '示例应用' --icon "$HOME/Pictures/example.png"
```

把示例包名、名称和图标路径换成自己的。在 Finder 的「应用程序 → Paneo」中打开生成的「示例应用」。即使 Paneo 未启动，图标也会先打开它，再通过该手机保存的连接方式（Wi‑Fi 或 USB）启动指定应用的虚拟显示器窗口。实际能否启动和并行运行取决于手机与应用对虚拟显示器的支持。

用同一包名和名称再次安装可更新图标；改名时先移除旧名称对应的快捷方式，再以新名称安装。移除只删除 Mac 上的 `.app`，不会卸载手机应用：

```bash
"$helper" remove --package com.example.android --name '示例应用'
```

如当前用户无法写入 `/Applications`，可在安装和移除命令后加 `--directory "$HOME/Applications/Paneo Manual"`。这只改变快捷方式的存放位置，Paneo 主应用仍按快速开始安装到 `/Applications`。

## 截图

以下为 Paneo 的 macOS 菜单栏面板预览，设备信息为示例。

<img src="docs/images/mac-zh-Hans-panel.png" width="360" alt="Paneo 简体中文菜单栏面板">

## 从源码构建

目录职责、性能体检结果和 Windows 移植步骤见[仓库架构说明](docs/ARCHITECTURE.md)。

安装 Xcode 命令行工具后，在仓库根目录运行：

```bash
./mac/build_app.sh
```

产物为 `dist/Paneo.app`。首次打开后按安装向导继续；不要把构建目录中的副本用于本地网络权限验证。本地构建如果使用临时签名，重新构建后 macOS 可能再次要求授权。

本地可运行 `python3 tools/i18n.py check` 检查翻译、`bash mac/test_phone_profiles.sh` 验证手机配置逻辑；构建后运行 `./mac/test_native_launchers.sh` 验证快捷方式安装、更新、移除和签名。快捷方式测试不会启动 adb 或修改 `/Applications`。

真机验收时，可在未授予本地网络权限、未连接 Wi‑Fi 的情况下选择 USB，确认授权前无法连接、授权后可投屏，并验证拔线、重新插线和重连。另用 Wi‑Fi 验证二维码、配对码和重连。测试快捷方式时，可退出 Paneo 后从 Finder 首次点击快捷方式，再添加另一个应用，验证两个窗口可独立开关且不影响手机主屏幕操作。

从 `Phone Plus.app` 或更早的 `phone-plus.app` 升级时，请退出旧版，先在 Finder 的「应用程序」中将旧应用包移到废纸篓，再安装 `Paneo.app`。不要清理设置、应用支持目录或 ADB 密钥；Bundle ID 保持不变，已有设置和手机授权会保留。

旧版 Phone Plus 生成的快捷方式不再受支持，Paneo 不会迁移、更新或删除它们。已添加到手机配置的应用会在 Paneo 中重新生成快捷方式；手动安装的快捷方式请用 Paneo 安装工具重新创建。如果旧快捷方式占用了同一路径，请先在 Finder 中将它移走。原有的 Paneo 快捷方式仍会按手机配置迁移。如果 `~/Applications/Paneo` 被其他内容占用，请在 Finder 中将该目录或链接改名，再重启 Paneo。

## 数据与网络

配对、重连和镜像在 Mac 与手机之间进行。选择安装依赖时，会联网获取 Google 的 Platform-Tools 或 Homebrew 的 scrcpy。录制文件和诊断日志保存在本机；分享日志前请按[排障指南](docs/TROUBLESHOOTING.md)遮盖设备信息。

## 上游与许可证

本项目基于 [da-itda/wireless-adb-reconnect](https://github.com/da-itda/wireless-adb-reconnect) 的提交 [`bbba28b91fecc43134f0de657b3734dbd0ff5842`](https://github.com/da-itda/wireless-adb-reconnect/commit/bbba28b91fecc43134f0de657b3734dbd0ff5842)。保留上游版权声明和 [MIT 许可证](LICENSE)。
