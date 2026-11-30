# Phone Plus 排障指南

安装和连接步骤见 [README](../README.md#快速开始)。遇到断连时，先打开菜单栏中的「诊断」，再按连接方式排查。

## USB

USB 不需要 Wi‑Fi、无线调试或 macOS 本地网络权限。请在向导中选择「USB」，而不是进入二维码或配对码页面。

| 症状 | 建议 |
|---|---|
| 向导一直等待手机或找不到设备 | 检查手机「设置 → 开发者选项 → USB 调试」是否开启；更换支持数据传输的 USB 线，或尝试直接连接 Mac 上的另一个 USB 端口。仅充电的线无法用于连接。 |
| Android Studio 或终端能发现手机，但 Phone Plus 找不到 | USB 接口可能已被另一套 ADB 服务占用。先结束其他工具的调试会话，按需停止它们的 ADB 服务，再重新插线。Phone Plus 不会停止其他工具的 ADB 服务。 |
| 手机已检测到，但等待授权（`unauthorized`） | 解锁手机，在「允许 USB 调试吗？」提示中授权这台 Mac。没有提示时，先拔线重插；如果之前拒绝过，可在开发者选项中撤销 USB 调试授权，再重新连接并授权。撤销会影响此前授权的其他电脑。 |
| 拔线后断连或镜像关闭 | 重新插上原来的手机，在 Phone Plus 中重连；如需投屏，再从菜单栏启动镜像。 |

## Wi‑Fi

| 症状 | 建议 |
|---|---|
| `No route to host`，但能发现手机 | 确认从 `/Applications` 打开 `Phone Plus.app`，并在「系统设置 → 隐私与安全性 → 本地网络」允许 Phone Plus，然后从应用内重连。 |
| 找不到手机、连接超时 | 确认 Mac 和手机连接同一 Wi‑Fi；保持手机的「无线调试」页面打开。访客网络的设备隔离或 mDNS 被阻断也可能导致发现失败。 |
| `failed to authenticate`、`unauthorized` 或 `CERTIFICATE_UNKNOWN` | 打开应用内的手机配对窗口并重新配对，可用二维码或配对码。如果手机上有已失效的配对记录，先移除该记录。 |
| 切换 Wi‑Fi 后断连或配对超时 | IP 或端口可能已变动。先在应用中重新连接；如在配对中，重新打开配对界面，使用新的二维码或手机新生成的配对码。 |
| `doesn't match this client` 或重连后很快又掉线 | 退出上游应用和可能启动另一版本 ADB 服务的工具，再从 Phone Plus 重连。不要并行运行争用 `5037` 的多个工具。 |
| 提示缺少 scrcpy | 安装 Homebrew 并运行 `brew install scrcpy`，或在安装向导里勾选同时安装屏幕镜像。 |
| 镜像中途关闭 | 无线调试断开时 scrcpy 会退出。再次选择「开始屏幕镜像」，应用会先尝试重连；不会自动重新打开已有的镜像窗口。 |
| 关闭了重连失败弹窗 | 手动重连失败时，macOS 原生弹窗提供「重试」和「查看诊断」。关闭弹窗后，仍可从菜单栏的「日志 → 应用日志」查看连接记录。 |

## 投屏声音

- 「同时传输声音」对整屏和单应用投屏都生效。修改后请关闭并重新打开投屏窗口。开启后，scrcpy 将手机的整体声音转发到 Mac，而不是只转发所投应用的声音。
- 同一台手机有多个投屏窗口时，由第一个启用了声音的会话转发。关闭该窗口后，请重新打开一个投屏窗口来恢复声音。若要在整屏录制中收录声音，请先关闭正在转发声音的单应用窗口，再启动整屏投屏。

## 本地网络权限（仅 Wi‑Fi）

应用直接启动并拥有运行在 `5038` 端口上的 ADB 服务，使该服务沿用应用的本地网络权限；终端或 Android Studio 默认使用 `5037`。可在诊断中查看服务归属，再从应用重连。系统工具 `nc` 或 `dns-sd` 能够访问网络，不代表 ADB 服务也拥有相同权限。

应用通过 Bonjour 的 `PolicyDenied` 或网络路径的 `localNetworkDenied` 判断明确的权限拒绝。**普通 TCP 超时并不是权限拒绝的证据**；应先排查 Wi‑Fi、手机当前地址和无线调试状态。如果权限确实被拒，应用会引导你开启权限，不会为此打开终端。

如果系统设置显示多个同名授权项，请退出并移除不再使用的构建副本，只保留 `/Applications/Phone Plus.app`。macOS 可能保留旧的权限记录，不建议直接修改系统权限数据库。开发时请用已安装的应用检查权限，不要直接从终端运行包内可执行文件，否则可能观察到终端自己的权限：

```bash
open -n "/Applications/Phone Plus.app" --args --check-network
```

在应用日志中查看 `allowed` 或 `denied`。

## 为什么设备名不是 IP 和端口？

`adb-…._adb-tls-connect._tcp` 是通过 mDNS 自动连接时显示的服务名。应用会发现当前地址；需要手动排查时，可用以下 macOS 命令依次查看广播、解析服务和查找主机地址：

```bash
dns-sd -B _adb-tls-connect._tcp
dns-sd -L '<服务名>' _adb-tls-connect._tcp
dns-sd -G v4 '<主机名>'
```

每条命令查到所需信息后可按 `Ctrl+C` 结束，再运行下一条。

## 日志和设置

| 路径 | 内容 |
|---|---|
| `~/Library/Logs/PhonePlus/phone-plus.log` | 应用和重连诊断 |
| `~/Library/Logs/PhonePlus/phone-plus-server.log` | ADB 服务日志 |
| `~/Library/Logs/PhonePlus/phone-plus-mirror.log` | scrcpy 输出 |
| `~/Library/Application Support/phone-plus` | 应用支持目录 |

分享日志前，检查并遮盖设备名称、序列号、IP 地址和本地路径。Phone Plus 使用现有用户级 ADB 密钥；不要把删除或重建密钥作为一般排障步骤，以免影响其他工具已建立的配对。
