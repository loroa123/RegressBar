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
- **本机测试任务** 支持手动提交，也可按需接入 Codex 和 Claude Code。面板显示用例进度、排队原因、耗时、预计剩余时间和失败摘要。
- 悬停即开、移开即收，不抢焦点。收起后暂停刷新面板图表和读取任务历史，降低进程采样频率。菜单栏只检查小型进度文件。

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

如果从本仓库维护 `~/Applications` 里的安装，下载同一 Release 的 DMG 和 `.sha256`，运行 `bash scripts/install-release.sh /路径/RegressBar-<版本>.dmg`。脚本会核对安装包、替换应用、重新启动，并确认指定路径运行的是新版本。只构建或发布 DMG 不会更新已经运行的应用。

要求：macOS 13+（用到 Swift Charts），Apple 芯片与 Intel 通用。

## 从源码构建

只需 Xcode 或 Command Line Tools：

```bash
bash build.sh        # 本机架构，产物 build/RegressBar.app，并跑内置自测
bash build.sh dist   # universal + DMG，产物 dist/RegressBar-<版本>.dmg
```

构建后运行 `python3 scripts/test-task-runner.py` 和 `python3 scripts/test-agent-hooks.py`，可在临时目录验证队列、中断、自动接入、进度和结果记录。测试使用独立的客户端配置。

只读任务面板也可以用模拟数据独立验证。

```bash
swiftc -swift-version 5 -parse-as-library Sources/{TestTasks,TestProgress,TestHooks,TestlockReader}.swift scripts/test-task-feed.swift -o build/test-task-feed
build/test-task-feed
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

- `statusPath` 和 `runsPath` 用于外部调度器的进度文件与产物目录。本机任务无需配置这两项。
- `externalDrive`：配置后面板显示外置盘是否挂载与剩余空间；未挂载时点名 `dependents`。不配则不显示。
- `forbiddenHosts`：网络探测绝不连接的主机（IPv4 字面量）。

网络自定义探测：`~/.config/regressbar/net.json`

```json
{"targets":[{"label":"我的服务","host":"127.0.0.1","port":8000},
            {"label":"网关 ICMP","host":"192.168.1.1","kind":"icmp"}]}
```

配置里只接受 IPv4 字面量。探测局域网地址会触发 macOS“本地网络”授权，所以默认不探路由器。

## 本机测试任务

**手动运行** 在测试项目目录执行 `/path/to/RegressBar.app/Contents/MacOS/RegressBar --run-test -- pytest -v`，把应用路径换成实际位置。

**自动接入** 默认关闭。把支持该功能的应用放到固定位置，右键菜单栏图标，在“自动接入测试”里分别选择 Codex 或 Claude Code。再次选择可关闭。移动或删除应用前请先关闭。

- 开关在当前用户的 `~/.codex/hooks.json` 或 `~/.claude/settings.json` 添加一条 Bash `PreToolUse` Hook，保留其他设置。支持 `CODEX_HOME` 和 `CLAUDE_CONFIG_DIR` 目录。Codex 需要在 `/hooks` 中审阅并信任该条目。Claude Code 请开启新会话。勾选表示已配置，客户端仍会执行自己的权限检查。
- Hook 在本机检查 Bash 命令，识别 `pytest`、`python -m unittest`、`python tests/test_demo.py`、`uv run pytest`、`go test`、`swift test`、`cargo test`、`node --test`、`npm test` 等简单调用。管道、重定向、多行命令、监听模式和已识别的调度包装器会跳过。其他终端、MCP 工具和已启动的进程不会自动入队。
- 也可在同一可执行文件后使用 `--test-hooks status codex` 查询配置。把 `status` 换成 `enable` 或 `disable` 即可切换，把 `codex` 换成 `claude` 可操作另一个客户端。

**进度与排队** 两种入口共享本机队列，逐条执行。标准输出、错误输出和退出码返回调用方。退出菜单栏应用不影响运行器，按 Ctrl+C 可中断当前命令。强制杀死运行器可能留下子进程。自动入口无法建立队列时直接执行原命令。

进度来自测试工具实际输出。`pytest -v` 通常能显示已完成数、筛选后的总数和百分比。`pytest -q` 或 `unittest` 可能只输出进度点，面板先显示完成数。没有可解析的输出时显示状态和用时。预计时间取同一目录下同一命令最近五次成功运行的耗时中位数，首次显示未知。

**最近结果** 每次打开面板时默认折叠。点击标题可展开或收起，按结束时间展示最近四条结果，每条最多显示三个失败用例。运行中和排队的任务始终显示在标题上方。

**单独记录 Python 脚本** 使用 `/path/to/RegressBar.app/Contents/MacOS/RegressBar --record-script -- python3 -u example.py`。脚本直接运行，保留标准输出、错误输出和退出码。它不占测试队列，面板只显示文件名、状态、时间和退出结果。普通 Python 命令仍需主动选择记录。

**显示已有的 Testlock 任务** 右键菜单栏图标，勾选“显示 Testlock 任务（只读）”。此项默认关闭，与自动接入开关互相独立。启用后，本机和 Testlock 共用四条最近结果的名额。`Codex · Testlock` 表示该条记录来自 Testlock，发起客户端为 Codex。开启显示不会改变其他测试的启动方式。普通脚本通常只有运行时间和退出结果。有可靠总数时才显示百分比，有运行时长估计时才显示预计剩余时间。

面板按现有约 3 秒的周期读取 `~/.local/state/testlock` 下的活动状态。历史文件变化时只读取末尾 64 KiB。每次最多检查 8 条运行记录、每类队列 8 条记录，文件不完整或格式不兼容时可能少显示几条。面板收起或隐藏“回归测试”后暂停读取。点击失败项的退出码时，RegressBar 按需读取一份有限大小的作业摘要，只显示识别出的故障类型。摘要不可用时可查原终端或 Testlock 作业输出。RegressBar 不启动 Testlock，不参与外部调度，也不会把这些记录写进自己的历史。使用 `--task-counts` 可单独检查一次开关状态和任务数量，输出不含命令内容。

**本机记录** 自动入口和单独记录的脚本在 macOS 用户临时目录共享最近 100 条已结束任务，系统清理后历史可能消失。记录包含来源、框架或脚本文件名、时间、状态、退出码和用于匹配历史的命令摘要。自动接入的测试另存用例统计和可识别的失败名称。完整参数、工作目录和原始输出不写入临时记录。`--run-test` 手动记录在 `~/.local/state/regressbar/tasks`，包含参数、工作目录和结果摘要，请避免在其中放入密钥。RegressBar 不上传测试数据。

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
