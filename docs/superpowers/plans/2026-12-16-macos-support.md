# macOS 支持实施计划

> **For agentic workers:** 按任务顺序在当前会话实施，使用 superpowers:executing-plans 的逐项验证方式；本任务不委派子代理。

**Goal:** 在现有插件中新增 macOS 窗口跟随、隐藏、转移和恢复能力。

**Architecture:** 保持插件的 JSON 通信协议，按平台启动 PowerShell 或打包的 Swift 助手。macOS 状态管理与原生窗口接口分开，便于在不操作用户窗口的条件下验证所有权和恢复规则。

**Tech Stack:** CommonJS、Node test runner、Swift、AppKit、ApplicationServices、CoreGraphics、GitHub Actions。

**Spec:** `docs/superpowers/specs/2026-12-16-macos-support-design.md`

## 全局约束

- macOS 最低版本 11.0，架构 arm64 和 x86_64；运行时无 npm、Swift 或 Xcode 依赖。
- 保留 Windows 行为、逐行 JSON 协议和单 Codex 主窗口限制。
- 不使用私有窗口层级接口；线上验证使用 `codex/macos-support-validation` 分支，版本号保持 0.1.2。

## 任务 1：平台入口

- [x] 在 `test/extension.test.cjs` 记录启动命令并验证 darwin 启动、visibility、stop、恢复和启动失败；先运行 `node --test test/extension.test.cjs` 确认新增用例失败。
- [x] 在 `src/extension.js` 按平台启动 `bin/codex-window-bridge`，扩展支持检查至 win32/darwin，并给出 macOS 助手缺失和权限错误说明。
- [x] 重跑入口测试，确认 Windows 用例保持通过。

## 任务 2：原生助手

- [x] 新增 `test/macos-state.test.swift`，覆盖所有权转移保留原始位置、文件锁冲突、进程身份、失败恢复保留记录；由 `test/macos.test.cjs` 编译运行。
- [x] 新增 `scripts/macos/BridgeState.swift`：保存 Codable 状态、进程身份、flock 与原子写入。
- [x] 新增 `scripts/macos/WindowBridge.swift`：辅助功能权限、单窗口识别、编辑区标记定位、前台判断、窗口同步与恢复。
- [x] 新增 `scripts/macos/main.swift`：环境参数、逐行 JSON 输入输出和退出清理；正常退出、stdin 关闭、宿主退出和 SIGTERM 均执行恢复。
- [x] 使用 `node --test test/macos.test.cjs` 验证状态与原生构建，未经授权不操作用户真实窗口。

## 任务 3：构建与分发

- [x] 新增 `scripts/build-macos.cjs`，使用 xcrun swiftc 分别编译两个架构、lipo 合并并签名，临时产物自动清理。
- [x] 更新 `package.json` 的测试和构建命令、平台描述；更新忽略文件以排除设计、测试与生成中间产物。
- [x] 更新 `.github/workflows/release.yml`，新增 macOS 构建任务，发布任务下载二进制并恢复可执行权限。
- [x] 更新 `.github/scripts/release.sh` 和发布测试，在构建 VSIX 前拒绝缺少 macOS 助手的包；处理本机 Bash 3.2 已复现的数组和变量兼容问题，以完成 macOS 发布回归。
- [x] 更新 README 的平台、权限、构建、限制和验收步骤。
- [x] 运行 `npm test`、发布测试、`npm run build:macos`、签名和架构检查、VSIX 文件清单及 `git diff --check`；清理临时验证产物。

## 验证结果

- `npm test`：11 项通过，3 项 Windows 原生测试在 macOS 上跳过。
- 发布流程测试：14 项通过。
- 通用助手签名、双架构及 Rosetta 下 Intel 启动检查通过。
- VSIX 包含可执行的原生助手，内容与本次构建一致。
- 实际 VS Code 开发宿主验证了入口、面板与缺少辅助功能权限的提示；完整实际窗口验收需在授权后完成。
