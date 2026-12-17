<div align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Unclam 应用图标" />
  <h1>Unclam</h1>
  <p>
    <strong>开盖用外接屏，内建屏自动休眠。</strong><br />
    面向 Apple Silicon MacBook 的超轻原生菜单栏工具：在保持笔记本开盖（保留原彩显示 True Tone、Touch ID 与键盘触控板）的前提下，接入外接显示器时将内建屏从桌面拓扑中软断开，拔线或关屏即刻恢复。
  </p>
  <p>
    <a href="https://github.com/WainWong/Unclam/releases">
      <img src="https://img.shields.io/badge/version-0.2.4-2B50EC?style=flat-square" alt="Version 0.2.4" />
    </a>
    <img src="https://img.shields.io/badge/macOS-14%2B-1D3B94?style=flat-square" alt="macOS 14+" />
    <img src="https://img.shields.io/badge/Apple_Silicon-arm64-29B6F6?style=flat-square" alt="Apple Silicon" />
    <img src="https://img.shields.io/badge/Swift-6.0-F25C36?style=flat-square" alt="Swift 6.0" />
    <a href="LICENSE">
      <img src="https://img.shields.io/badge/license-MIT-1C5C59?style=flat-square" alt="MIT License" />
    </a>
  </p>
  <p>
    <a href="README.md">English</a> · <strong>简体中文</strong>
  </p>
</div>

---

## 为什么做 Unclam？

传统 macOS 合盖模式要求合上笔记本：环境光传感器被盖住导致外接屏原彩显示（True Tone）失效、无法使用 Touch ID 与内建键鼠、散热受限，而且外接屏一关电源电脑就立刻休眠。

**Unclam** 用纯软件方式解决这个痛点：笔记本保持开盖放在桌面，只要检测到物理外接显示器在线，就把内建屏从系统在线拓扑中软断开；拔线、关外接屏或退出应用时立刻自动点亮内建屏。

---

## 核心特性

- **真正软断开，零光标迷路**：直接将内建屏从活动桌面拓扑摘除，而非调暗背光或开启镜像——无幽灵窗口、无黑边拉伸，完整保留外接屏原彩显示。
- **克制的原生菜单栏体验**：固定 `20×18pt` 纯矢量单色模板图标，一眼看清当前亮屏状态（仅外接屏 / 双屏 / 仅笔记本）；状态栏直接显示外接显示器型号名（如 `U2790B`），内置原生 `简体中文` / `English` 双语界面。
- **四重防黑屏保险**：
  1. **仅对本次登录生效（`.forSession`）**。注销或重启会结束当前会话的软断开设置。
  2. **断开前后检查外屏**。开盖使用时，只有检测到已唤醒的物理外屏才会断开内建屏。拔掉最后一台外屏时会立即尝试恢复内建屏。仅屏幕息屏后，唤醒时仍会等外屏重新连接 0.8 秒，解锁时立即检查。整机睡眠后，唤醒时会先尝试恢复内建屏。等屏幕解锁、内建屏唤醒、物理外屏在线且显示配置连续稳定 1.8 秒后，才会重新断开内建屏。
  3. **首次断开需在 15 秒内确认**。超时或确认期间显示配置失效，应用会暂停单外接屏模式并尝试恢复内建屏。若系统正在休眠，恢复会等到唤醒后执行。
  4. **免权限全局盲按热键 `⌃⌥⌘U` + CLI `--restore`**：零“辅助功能/键盘监控”权限申请，任何时候按 `Control + Option + Command + U` 立即恢复内建屏并暂停单外接屏模式。
- **超轻原生 `AppKit`**：原生 arm64 可执行文件，无 Dock 图标（`LSUIElement`），零第三方依赖；Release 包内置原生分层 Liquid Glass 图标（自动适配 macOS 26+ 默认 / 深色 / 透明玻璃外观），本地编译则仅需 Command Line Tools（无需完整版 Xcode）。

---

## 下载安装

1. 前往 [GitHub Releases](https://github.com/WainWong/Unclam/releases/latest) 下载最新的 `Unclam-v*-macos-arm64.zip`。
2. 双击 `.zip` 自动解压出 `Unclam.app`，拖入「应用程序（`/Applications`）」。
3. 由于本开源项目采用免费本地签名（未购买 Apple 付费公证），从浏览器下载后首次打开会被 macOS Gatekeeper 拦截。在终端执行一次以下命令移除下载隔离标记，即可正常双击打开：

```bash
xattr -dr com.apple.quarantine /Applications/Unclam.app
open /Applications/Unclam.app
```

---

## 从源码构建

运行环境要求：**macOS 14+** 与 **Xcode Command Line Tools**（`xcode-select --install`）。

```bash
# 1. 运行模拟显示器测试，覆盖断开、恢复和睡眠唤醒
swift test

# 2. 一键编译并打包 Release 版 dist/Unclam.app
chmod +x Scripts/build-app.sh
./Scripts/build-app.sh

# 3. 安装到「应用程序」目录（开启“登录时自动启动”需位于 /Applications）
cp -R dist/Unclam.app /Applications/
open /Applications/Unclam.app
```

> **提示**：如需从纯矢量 CoreGraphics 源码重新生成 `Resources/AppIcon.icns` 或 `docs/icon.png`，运行 `swift Scripts/generate-app-icon.swift`。

---

## 命令行诊断与紧急恢复

同一可执行文件内置命令行诊断与恢复通道：

```bash
# 查看当前显示器拓扑、安全守卫状态与持久化配置
/Applications/Unclam.app/Contents/MacOS/Unclam --status

# 强制点亮内建屏幕、暂停单外接屏模式，并实时同步常驻菜单栏状态
/Applications/Unclam.app/Contents/MacOS/Unclam --restore
```

---

## 已知硬件与系统边界

- **唤醒后外屏只显示鼠标**。macOS 可能仍把黑屏的显示器报告为已唤醒，Unclam 无法直接判断桌面是否可见。按 `⌃⌥⌘U` 可暂停自动切换并尝试恢复内建屏。确认内建屏能操作后，可尝试重新连接外屏视频线。
- **推荐显示设置**：请在 `系统设置 → 显示器` 中保持**「扩展显示器（停止镜像）」**，避免 16:9 外接屏与 16:10 内建屏互相拉伸产生黑边。
- **内建屏重新上电瞬间亮度过渡**：内建面板从断电重新上线时，Apple 显示协处理器（DCP）会先按硬件默认初始亮度通电约 `0.1–0.3s`，随后系统亮度服务同步已保存亮度，属硬件上电固定时序。
- **电池供电场景**：建议在接电源或显示器 PD 供电时使用；纯电池供电且断开内建屏时，长时间锁屏可能受 macOS `powerd` 省电策略影响进入整机休眠。

---

## 许可证

[MIT](LICENSE) © 2026 wainwong
