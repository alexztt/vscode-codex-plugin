# Codex Desktop in VS Code

在 Windows 和 macOS 的 VS Code 编辑区显示正在运行的 Codex 桌面窗口，保留 Codex 原有的界面、登录和会话。

## 工作方式与限制

VS Code 没有提供将其他桌面程序作为编辑器控件嵌入的公开接口。此扩展把 Codex 保持为独立的顶层窗口，跟随编辑区调整位置和大小，并管理窗口层级；它不是 VS Code 官方支持的原生嵌入。扩展不读取对话、账号凭据或工作区文件，也不使用 OpenAI API 密钥。

- 支持 Windows 和 macOS 11 及以上的本机桌面版 VS Code 与本机 Codex 桌面应用；macOS 支持 Apple Silicon 和 Intel。需要先打开 Codex；当前版本只能连接一个 Codex 主窗口。
- Windows 上，切换到其他编辑器标签或其他应用时，Codex 窗口会移到 VS Code 后方。最小化 VS Code 时，Codex 仍可能作为独立窗口出现。
- macOS 上，切换到其他标签、应用或最小化 VS Code 时，Codex 会暂时隐藏；返回 Codex 标签后重新显示。隐藏会作用于整个 Codex 应用。连接时请退出 Codex 和 VS Code 的全屏模式；跨 Space、Stage Manager 和最小窗口尺寸可能影响显示效果。
- 两个程序的窗口是分开的，因此 VS Code 的快捷输入框、弹窗和浮动区域可能被 Codex 覆盖；拖动或调整窗口时也可能出现短暂延迟。
- Windows 使用 UI Automation，macOS 使用辅助功能接口查找编辑区。VS Code 或 Codex 更新、不同的权限级别、远程桌面、多显示器和不同 DPI 缩放可能影响效果。Windows 原有验证环境为 VS Code 1.150；macOS 桌面操作的验证范围见下文。
- 同一 VS Code 用户配置档中的多个窗口可以共用一个 Codex：在每个窗口打开“Codex 桌面”标签后，切换到哪个窗口，Codex 就会转移到哪个窗口。同一时刻只有一个窗口显示 Codex。
- 点击 Codex 窗口自己的关闭按钮会关闭 Codex；关闭当前管理 Codex 的标签会尝试恢复独立窗口。关闭其他窗口的标签不会影响当前使用。

## 安装和使用

1. 从 [GitHub Releases](https://github.com/alexztt/vscode-codex-plugin/releases/latest) 下载最新版 VSIX，在 VS Code 的扩展视图中选择“从 VSIX 安装…”。也可使用 `code --install-extension 文件路径.vsix`。
2. 打开 Codex 桌面应用，并确保只有一个 Codex 主窗口。
3. 在每个需要使用 Codex 的 VS Code 窗口中，点击左侧活动栏的 **Codex 桌面** 图标，打开 Codex 标签。切换这些窗口时，Codex 会自动跟随。也可以按 `Ctrl+Shift+P`（macOS 为 `Cmd+Shift+P`），运行 **Codex 桌面：在编辑区显示**。
4. 关闭当前“Codex 桌面”编辑器标签，即可恢复 Codex 的独立窗口。若未找到 Codex，打开 Codex 后点击面板中的“重新连接”。

从旧版本升级后，请重新加载所有已打开的 VS Code 窗口，避免旧版窗口助手继续占用连接。

如果左侧没有看到图标，可在活动栏空白处右键，勾选 **Codex 桌面**。

## macOS 辅助功能权限

首次连接时，按提示打开 **系统设置 → 隐私与安全性 → 辅助功能**，允许系统列出的 **Visual Studio Code** 或 **codex-window-bridge** 控制电脑。若需要手动添加助手，可从扩展安装目录的 `bin/codex-window-bridge` 选择它。授权后重新加载 VS Code，再点击“重新连接”。

扩展通过辅助功能接口读取窗口和编辑区的位置，不需要屏幕录制权限。安装包包含原生助手，正常使用无需安装 Xcode 或 Swift。从源码构建时需要 Apple Command Line Tools。

## 恢复窗口

扩展会在改变窗口位置或层级前，保存该窗口原有的位置和状态。正常关闭标签时会尝试恢复；如果 VS Code 或窗口助手异常退出，两者同时终止时无法保证立即恢复，但 Codex 仍是独立窗口，不会因 VS Code 父窗口销毁而被关闭。

重新打开 VS Code 后，运行 **Codex 桌面：恢复独立窗口**，或重新执行 **Codex 桌面：在编辑区显示**，扩展会先尝试使用保存的记录恢复。若 Codex 已关闭或重新启动，过期记录不会作用于新进程。

## 从源码运行

在 VS Code 中打开项目目录。macOS 上先运行 `npm run build:macos`（缺少编译工具时先运行 `xcode-select --install`），再按 `F5` 启动扩展开发宿主，运行 **Codex 桌面：在编辑区显示**。Windows 无需原生构建。项目运行时无需 npm 依赖。

运行 `npm test` 可检查扩展启动、多窗口转移和异常恢复；Windows 原生窗口测试只在 Windows 上运行，macOS 上还会编译通用助手、验证签名，并测试状态保存、文件锁和所有权恢复。已授予运行测试的终端或应用辅助功能权限、且当前桌面能提供窗口位置和大小时，还会创建独立测试窗口，验证定位、隐藏、转移和崩溃恢复；不满足条件时明确跳过此项。发布流程测试单独运行 `node --test test/release.test.cjs`。

推送 `codex/` 分支或提交拉取请求时，GitHub Actions 会在 Linux、Windows、macOS Apple Silicon 和 macOS Intel 上执行跨平台验证。

macOS 桌面验收应检查：授予及撤销辅助功能权限、移动和缩放 VS Code、切换编辑器标签和两个 VS Code 窗口、最小化、关闭标签恢复、助手崩溃后恢复，以及 Codex 重启后的过期记录处理。自动测试不等同于实际 Codex 与 VS Code 界面的完整验收。

## 发布新版本

将 `package.json` 的 `version` 更新为尚未发布的语义化版本号，提交并推送到 `main` 后，GitHub Actions 会先在 macOS 上测试并构建通用助手，再在 Linux 上打包 VSIX，并在校验附件后创建或完成对应的 Release。预发布版本会标记为 prerelease；已发布且包含安装包的版本不会被覆盖。

发布前仍需在 Windows 上运行 `npm test`，并在两种系统上验证实际窗口操作。手动打包时，先在 macOS 上运行 `npm run build:macos`，确保 `bin/codex-window-bridge` 包含在 VSIX 中。如果已有标签指向其他提交或草稿附件校验失败，流程会停止，需先检查对应版本。
