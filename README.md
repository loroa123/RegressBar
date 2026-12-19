# RegressBar

**中文** · [English](README.en.md)

macOS 菜单栏系统监视器：CPU / 内存与 swap / 磁盘 / 温度与电池 / 网络质量，鼠标悬停弹出详细面板。原生 Swift，无第三方依赖。

![panel](docs/screenshot.png)

<details><summary>深色模式</summary>

![panel dark](docs/screenshot-dark.png)

</details>

## 功能

- **菜单栏**：迷你 CPU 走势 + 百分比，可追加网络延迟/速率；左上角点 = 内存/磁盘/温度告警，右下角点 = 网络告警。
- **CPU**：总占用、每核、CPU 大户。
- **内存与磁盘**：swap、内存压力、压缩内存、磁盘剩余；按应用归并的“真实内存”榜（phys_footprint，含压缩/换出）；磁盘 I/O 榜与累计写入榜。
- **温度与电池**：CPU/SSD/电池温度（IOHID，无需 sudo）、电量、循环次数、健康度。
- **网络质量**：Wi-Fi 链路（信号/SNR/速率）、国内直连/经隧道/海外延迟走势与丢包、DNS；自动发现本机代理端口并分别测国内/海外 TLS 首字节；按端口的流量表。
- **系统吞吐**：整机磁盘读写、换页速率（paging）、GPU 利用率。
- **可自定义面板布局**：拖动调整顺序、在列之间移动，可显示/隐藏各模块。
- **界面语言与外观**：语言可选 中文 / English / 跟随系统；外观可选 浅色 / 深色 / 跟随系统。
- **测试进度面板（可选）**：读取一个 `status.json`，显示测试集进度与“谁在跑测试”（pytest/vitest/jest 等进程归因到启动者）。
- 悬停即开、移开即收，不抢焦点；面板关闭时约 0.5% 单核、24 MB。

## 面板布局

支持单栏、双栏和三栏。点击面板底部的「自定义布局」，拖动模块到目标栏，或点击眼睛图标隐藏模块。某栏没有可见模块时会自动收起；调整完成后点击「完成」。内容超过屏幕高度时，将鼠标放在对应栏内滚动，该栏独立滚动。

下图使用模拟数据。单栏和双栏示例仅展示部分模块，其他模块可以在布局编辑中显示或移动。

| 单栏 | 双栏 |
| --- | --- |
| ![单栏布局示例](docs/layout-one.png) | ![双栏布局示例](docs/layout-two.png) |

三栏示例如页面顶部所示。

## 安装

1. 从 [Releases](../../releases) 下载 `RegressBar-<版本>.dmg`，把 RegressBar 拖进“应用程序”。
2. **首次打开**：本项目没有 Apple Developer ID 签名与公证（ad-hoc 签名），macOS 会拦截。任选其一：
   - 在“应用程序”里右键 RegressBar → 打开 → 再点“打开”；
   - 或终端执行：`xattr -dr com.apple.quarantine /Applications/RegressBar.app`
3. 新图标可能落在菜单栏隐藏区，按住 ⌘ 把它拖到可见位置。

校验：Release 里附 `.sha256`，`shasum -a 256 -c RegressBar-<版本>.dmg.sha256`。

要求：macOS 13+（用到 Swift Charts），Apple 芯片与 Intel 通用。

## 从源码构建

只需 Xcode 或 Command Line Tools：

```bash
bash build.sh        # 本机架构，产物 build/RegressBar.app，并跑内置自测
bash build.sh dist   # universal + DMG，产物 dist/RegressBar-<版本>.dmg
```

默认 ad-hoc 签名，每次构建的签名都不同，Bartender、Barbee 之类的菜单栏管理器会把重装后的图标当成新图标并藏起来。自用时可建一个自签代码签名证书，构建时指定：`RB_SIGN_IDENTITY="证书名" bash build.sh`，签名身份稳定后图标位置就不会丢。

调试参数：`--dump`（无界面打印一次采样）、`--snapshot <目录>`（渲染面板为 PNG）、`--selftest`（确定性自测）、`--open`（启动即展开面板）。

公开分享截图时使用 `--snapshot <目录> --demo --lang zh`（英文用 `--lang en`）。演示模式使用模拟数据。省略 `--demo` 会显示本机进程、网络和测试信息。

## 配置（可选）

`~/.config/regressbar/config.json`，全部字段可省略：

```json
{
  "statusPath": "~/.config/regressbar/live/status.json",
  "runsPath": "~/.config/regressbar/runs",
  "externalDrive": { "name": "MyDisk", "dependents": ["模型缓存", "备份"] },
  "forbiddenHosts": ["192.0.2.1"]
}
```

- `statusPath` / `runsPath`：测试进度文件与产物目录，不配则测试面板为空。
- `externalDrive`：配置后面板显示外置盘是否挂载与剩余空间；未挂载时点名 `dependents`。不配则不显示。
- `forbiddenHosts`：网络探测绝不连接的主机（IPv4 字面量）。

网络自定义探测：`~/.config/regressbar/net.json`

```json
{"targets":[{"label":"我的服务","host":"127.0.0.1","port":8000},
            {"label":"网关 ICMP","host":"192.168.1.1","kind":"icmp"}]}
```

配置里只接受 IPv4 字面量。探测局域网地址会触发 macOS“本地网络”授权，所以默认不探路由器。

## 测试进度文件格式

RegressBar 只读 `status.json`，任何测试调度器写成下面的结构就能显示（样例见 [`docs/status.example.json`](docs/status.example.json)，字段定义见 `Sources/RegressBar.swift` 的 `LiveStatus` / `LiveSuite`；文件需原子写入，运行中约每 1.5 秒更新一次，超过 15 秒不更新视为中断）。

## 已知限制

- 温度读取使用 IOKit 私有符号（`dlsym`），取不到时整体降级为“传感器不可用”；因此不适合上架 App Store。
- 网络探测量的是 RegressBar 进程自己的体验；代理软件若按进程名分流，可能与浏览器不同。
- `phys_footprint` 与“谁在跑测试”只能看同一用户的进程。
- 无外置盘 SMART/温度。

## 更新日志

见 [CHANGELOG.md](CHANGELOG.md)。

## 许可

MIT
