# macOS 支持设计

用户已确认新增 macOS 原生助手，以及离开 Codex 标签时隐藏、返回时显示、关闭时恢复独立窗口的交互。

## 范围与边界

- 支持 Windows 和 macOS 本机 VS Code；macOS 最低版本为 11.0，覆盖 arm64 和 x86_64。
- 保留现有 Windows PowerShell 助手和逐行 JSON 协议，不读取对话、凭据和工作区文件。
- macOS 使用 Swift、AppKit、ApplicationServices 和 CoreGraphics 的公开接口。发布包包含通用二进制，用户无需安装 Xcode 或 Swift。
- 只连接一个 Codex 主窗口；Codex 或 VS Code 全屏时明确拒绝连接，避免改变 Space。
- 首次连接检查辅助功能权限，缺失时给出授权及重新连接说明。

## 数据与行为

插件入口按平台选择助手，继续发送 visibility、stop，接收 status、error。macOS 助手通过随机 aria 标记定位编辑区，按点坐标同步 Codex 窗口。

共享状态文件保存目标进程启动时间、窗口 ID、原始位置、大小、隐藏和最小化状态，以及当前助手身份和标记。文件锁保护多窗口交接，原子写入必须先于窗口变更。仅前台 VS Code 窗口可接管；操作 Codex 时保持当前所有者。失去活动状态时仅所有者隐藏 Codex，其他助手不干预。

正常退出仅由所有者或在所有者已退出时恢复窗口。显式恢复拒绝干扰仍存活的所有者。恢复核验目标进程启动时间和窗口 ID，恢复失败保留记录。

## 构建与验证

本地构建生成已作 ad hoc 签名的通用助手。GitHub Actions 在 macOS 构建和运行原生状态测试，再传递构建产物至 Linux 发布任务。打包前检查助手存在，防止发布不完整安装包。

验证包括平台分流和错误消息的 Node 测试、真实文件锁和原子保存的 Swift 测试、双架构编译和 VSIX 文件清单。实际辅助功能授权、编辑区定位、窗口切换仍需 macOS 桌面验收；Windows 原生窗口测试需 Windows 环境。
