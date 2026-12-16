# ChatGPT Windows 安装与工作区修复

一个面向 Windows PowerShell 5.1 的非官方脚本，用于处理新版 ChatGPT 桌面端安装失败，以及 Codex 已登录但个人工作区未选中的问题。

> [!WARNING]
> **不带参数运行会进入完整清理模式。** 输入 `DELETE` 后，脚本会关闭当前会话中来自已识别桌面包的进程，卸载所有 Windows 用户的匹配应用包，并永久删除当前用户的本地数据及旧备份。没有自动回滚。请先保存任务，并把需要保留的文件备份到清理范围以外。共享电脑上其他用户的应用和本地应用数据也可能受影响。

## 选择运行模式

| 当前情况 | 推荐参数 | 操作 |
| --- | --- | --- |
| 想确认会清理哪些目录 | `-Preview` | 列出应用包和目录，写入诊断日志 |
| CLI 显示已登录，桌面端提示无法获取账户身份验证信息 | `-RepairOnly` | 关闭相关进程，检查登录和个人工作区，保留现有安装及配置 |
| 出现 `0x80073D05` 或 `0x80073CF6`，已决定清理重装 | 无参数 | 移开旧应用数据，卸载、清理、重装，再检查工作区 |
| 已清理，安装时意外中断 | `-Resume` | 跳过清理，从安装继续，已安装的桌面端会跳过 |
| 清理后只需要桌面端 | `-SkipCli` | 跳过最后的 npm CLI 安装。完整清理仍会卸载原有 npm CLI |
| 已从官方渠道获取本地安装包 | `-MsixPath` | 用指定的 MSIX / APPX 文件安装，可与 `-Resume` 一起使用 |

## 快速开始

1. 下载并解压仓库，检查 [PowerShell 脚本](./GPT-Clean-Reinstall-Repair.ps1)。请将文件放在下载目录等不会被清理的位置。
2. 以自己的 Windows 账户打开管理员 **Windows PowerShell 5.1**，进入脚本所在目录。先保存其他任务。请手动退出独立 CLI。脚本只会强制关闭当前会话中来自已识别桌面包的进程。
3. 先预览，再根据上表选择一种模式。下面各条命令独立运行。

### 预览清理范围

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\GPT-Clean-Reinstall-Repair.ps1" -Preview
```

### 只修复登录和工作区

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\GPT-Clean-Reinstall-Repair.ps1" -RepairOnly
```

### 完整清理并重装

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\GPT-Clean-Reinstall-Repair.ps1"
```

默认流程在卸载前会先用 WinGet 查询商店，查询失败则保留现有安装。查询成功也无法保证后续下载一定成功。确认清单后输入大写 `DELETE`。如果浏览器弹出登录页，请本人完成 OAuth 和必要的多因素验证。WinGet 无法完成安装时，脚本会尝试打开 Microsoft Store，按提示安装后回到终端。

### 从安装阶段继续

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\GPT-Clean-Reinstall-Repair.ps1" -Resume
```

若已有可信的官方安装包，可在上述命令末尾追加 `-MsixPath "C:\Downloads\OpenAI.Codex.msix"`，替换为实际路径。脚本依赖 Windows 的包签名校验，不额外检查本地安装包的发布者。请自行核对来源。

## 清理和安装范围

- **所有用户**：卸载匹配的 `OpenAI.Codex`、`OpenAI.CodexPrimaryRuntime.*`、`OpenAI.ChatGPT` 和 `OpenAI.ChatGPT-Desktop`。只重装当前账户的新版桌面端。旧版 Classic 不会重新安装。
- **当前用户**：清理 `%USERPROFILE%\.codex`、`%APPDATA%` 和 `%LOCALAPPDATA%` 下的 `OpenAI`、`ChatGPT`、`Codex` 目录，以及 `%LOCALAPPDATA%\Packages` 下指定发布者标识的应用数据和脚本生成的旧备份。目录内的本地会话、技能、代码和凭据也会被删除。检测到自定义 `CODEX_HOME` 时，完整清理会停止。
- **应用安装**：通过 WinGet 安装 Microsoft Store 产品 `9PLM9XGG6VKS`，自动接受该来源和应用的协议。必要时临时切换系统默认应用安装卷，结束时尝试恢复。请避免在安装期间强制关闭终端。
- **独立 CLI**：依赖现有 npm，卸载全局 `@openai/codex`，再安装最新版。其他方式安装的 CLI 可能保留。桌面端修复使用应用自带的引擎。
- 脚本不主动删除云端聊天，不手动修改 WindowsApps 权限。清理仅覆盖上述位置，不提供全盘擦除或凭据吊销。

## 工作区修复原理

脚本启动桌面端内置的 `codex.exe app-server`，通过标准输入输出调用实验性账户接口。

1. 使用 `accountSession/list` 刷新工作区列表，核对活动会话。
2. 已选中工作区时直接检查账户和路由。仅在当前会话只有一个可用的个人工作区、且尚未选中时，才调用 `accountSession/switch`。
3. 通过 `account/read` 检查账户和路由是否存在。多个工作区、额外登录要求或接口不兼容时会停止自动切换。

典型的成功输出如下。

```text
Workspace 已选中：True
账户信息可用：True
Workspace 路由可用：True
```

最后打开桌面端，确认可以加载历史聊天并发送消息。上述检查只覆盖本地服务返回的状态。

## 故障排查与限制

- 安装仍失败时，运行 `Get-AppxLog`，查看最近部署中最早出现的具体错误。若清理已完成，重启后用 `-Resume` 继续。
- 工作区切换超时时，切换有可能已生效。重新打开桌面端检查，必要时再运行 `-RepairOnly`。
- 退出码为 0 表示正常结束或用户取消，1 表示操作失败，2 表示桌面验证通过但独立 CLI 有警告。
- 日志位于 `%TEMP%\GPT-Repair-*.log`。提交问题前移除用户名、本地路径和其他敏感信息。不要上传 `auth.json`、登录链接、令牌或验证码。
- 远程控制授权、Passkey 创建及 Windows Hello 故障不在修复范围内。
- **验证范围**：工作区切换流程在一次 Windows 故障排查中手动验证成功。整套脚本尚未在 Windows 上端到端测试。实验性接口及内置引擎路径可能随应用更新而变化。

## 参考资料

- [OpenAI 的 Windows 部署指南](https://learn.chatgpt.com/docs/enterprise/windows-deployment)
- [Codex app-server 接口文档](https://github.com/openai/codex/blob/main/codex-rs/app-server/README.md)
- [工作区路由错误 432 的社区排查记录](https://github.com/openai/codex/issues/62572)
