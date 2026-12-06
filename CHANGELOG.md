# 更新日志 / Changelog

格式参考 [Keep a Changelog](https://keepachangelog.com/)。

## [0.5.1] - 2026-12-06

### 新增
- **CPU 温度趋势图**：「温度与电池」区块第一行改为大号 CPU 温度读数，下方是约 20 分钟的趋势图
  （实线 = 各传感器最高值，虚线 = 平均值）。纵轴自动贴合数据（至少 20°C 跨度），小幅波动也看得见；
  85°C 偏高线进入范围时画出。SSD、电池温度降为下方的小字，避免和 CPU 读数混淆。

### 修复
- **新版 macOS 上「端口流量」表为空**：在 macOS 26（Darwin 25）上，`netstat -anv -p tcp` 的 pid 列
  变成 `进程名:pid`，旧解析直接丢弃所有行，表为空，且 `--selftest` 失败导致 `build.sh` 中止。
  现在同时接受纯数字和 `进程名:pid`（进程名含空格也行）。
  Thanks to [@moshangsang24](https://github.com/moshangsang24) — [#1](https://github.com/loroa123/RegressBar/pull/1).
- **摆在主屏左边（或下边）的副屏上悬停无反应**：此前把图标全局坐标 `x < 0` 当成「被菜单栏管理器挤出屏幕」，
  而副屏的全局坐标本来就可以是负数。现在改为：图标中心在某块屏内，且贴着该屏顶部菜单栏带才算可见；
  真正被挤出屏幕、或落在屏幕中间的图标仍被排除。
  Thanks to [@moshangsang24](https://github.com/moshangsang24) — [#1](https://github.com/loroa123/RegressBar/pull/1).

### 已知限制
- 如果系统只在一块屏幕上放置真实的菜单栏图标，鼠标在另一块屏的菜单栏上悬停无法触发面板（那里没有我们的窗口）。

## [0.5.0] - 2026-12-06

首个公开版本：菜单栏 CPU / 内存与 swap / 磁盘 / 温度与电池 / 网络质量监视，悬停弹出详细面板；
可选的测试进度面板；universal（arm64 + x86_64）DMG，ad-hoc 签名、未公证。
