# Phone Plus 基线与真机验收

以下技术基线和既有验收记录来自最初的 macOS 移植；当前连接功能见 [README](../README.md)。

- 上游：[da-itda/wireless-adb-reconnect](https://github.com/da-itda/wireless-adb-reconnect/tree/bbba28b91fecc43134f0de657b3734dbd0ff5842)，Fork 基线 `bbba28b91fecc43134f0de657b3734dbd0ff5842`，保留原 MIT 许可证和版权声明。
- `0.1.0` 产物是 `dist/Phone Plus.app`，Bundle ID 为 `io.github.0xlic.phone-plus`。部署目标仍为 macOS 13，保留 arm64 和 x86_64 构建，优先在 Apple Silicon 上验证。
- 设置、应用管理的数据与日志使用新身份；没有迁移上游偏好设置。沿用同一 macOS 用户的 ADB 授权密钥及上游默认的 5037 server 行为，不为品牌隔离重建或复制密钥。测试前退出原客户端，避免两个客户端争用 ADB server。
- 应用品牌为 Phone Plus，仓库、Bundle ID、应用支持目录和日志保留原技术标识。无线连接和投屏逻辑未变。应用内不检查或安装更新；本地签名不等同于 Apple 公证。

## 本地冒烟验证

在仓库根目录构建，默认不安装到 `/Applications`。启动应用的 `--snapshot` 模式验证视图能渲染，不连接手机、不启动 ADB server。

```bash
./mac/build_app.sh
app="dist/Phone Plus.app"
plutil -lint "$app/Contents/Info.plist"
codesign --verify --deep --strict "$app"
lipo -archs "$app/Contents/MacOS/phone-plus"
PHONE_PLUS_LANG=zh-Hans "$app/Contents/MacOS/phone-plus" --snapshot "$(mktemp -d)"
```

已在 Apple Silicon（macOS 27.2）构建，确认 ad-hoc 签名、Info.plist 和双架构通过检查；简体中文快照模式成功生成 20 张界面 PNG。未在 Intel Mac 上执行，也未验证公证。用户已在 Android 真机确认可连接；其余场景仍需逐项核对。

## 待验收：Android 真机

1. 安装到 `/Applications`，允许 macOS 本地网络访问。手机开启无线调试，使用 GUI 的配对码入口，填入手机配对弹窗显示的地址、端口与六位码，确认无需扫码或打开终端。
2. 关闭并重新打开客户端，之后分别验证 Mac 休眠唤醒、手机 Wi-Fi 重连、调试连接端口变化。授权有效且无线调试可用时，确认能自动发现或一键恢复，不要求重新配对。
3. 关闭手机无线调试，确认诊断提示；手动开启后确认复用授权。点击开始镜像，确认未连接时会先尝试恢复，随后在独立窗口完整镜像。关闭窗口、退出客户端，确认手机无线调试和配对授权未被撤销。
4. 记录 macOS / Android / platform-tools / scrcpy 版本和设备型号。后续在同一设备上另行验证高清参数、应用名称和真实图标、虚拟显示器和并行会话；本基线未实现新版启动器、多窗口或自定义画质，也未验证 Android Wi-Fi 2.0 行为。

## 待验收：USB 连接

1. 关闭 Wi‑Fi 和手机上的无线调试，不授予 Phone Plus 本地网络权限。使用数据线连接手机，在向导选择 USB，并开启手机 USB 调试。
2. 在手机上未授权时，确认向导显示等待授权且不能完成连接。授权这台 Mac 后，确认能连接和投屏；拔线应断开，再插上原手机后应能重连。
3. 在原手机拔线后接入另一部手机，确认不会将另一部手机当成原手机重连。另验证已保存的 Wi‑Fi 配置仍能使用二维码／配对码及无线重连。
