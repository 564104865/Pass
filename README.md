# Pass

macOS 菜单栏工具，监控 Codex Desktop、Claude Code 和 WorkBuddy 的上下文用量。会话达到阈值且当前任务结束后，Pass 会询问是否交接。

## 使用

- **自动触发**每次都要确认。回车选择“稍后”。默认按累计 900 万 tokens 提醒，也可切换为剩余 30,000 tokens 或剩余 12%。三种模式互斥。
- **立即交接此会话**直接按设置执行，默认生成摘要并创建新会话。选择 Resume 策略时继续原会话。
- **续接原会话**会单独询问。暂停自动交接期间仍可手动操作。
- “稍后”默认等累计量再增长阈值的 5%，或窗口使用率再增长 5 个百分点。会话超过 15 分钟没有活动时不主动弹窗。

## 构建

需要 macOS 13 或更高版本、Xcode 和 Swift 5.9 或更高版本。

```sh
swift test
scripts/build-app.sh
open .build/Pass.app
```

脚本使用本机临时签名。长期使用可将生成的 Pass.app 移到 ~/Applications，再在设置中开启登录启动。命令行参数 `--settings` 打开设置，`--dump` 输出最近十个会话的本地诊断信息。

## 客户端与数据

| 客户端 | 日志位置 | 交接行为 |
| --- | --- | --- |
| Codex Desktop | `$CODEX_HOME/sessions`，默认 `~/.codex/sessions` | 需要 codex CLI 的 app-server 和 queue。通过新追加的用户消息核对投递，收到消息不代表任务已完成。 |
| Claude Code | `~/.claude/projects` | 需要支持 --bg 的 claude CLI，依据后台启动回执判断。 |
| WorkBuddy | `~/.workbuddy-ai/projects` | 通过深链打开客户端，仍需手动发送。 |

客户端日志和命令格式可能随版本变化。各平台累计量口径不同，Claude 和 WorkBuddy 窗口大小依赖模型估算。显示待确认时，请先检查目标客户端，避免重复发送。

Pass 只读查询 Codex 本地数据库，不移动原会话文件。旧版归档菜单只恢复 Pass 内的可见性。交接指令可能包含最近对话、项目路径和摘要，交由所选客户端处理。发送失败时可从菜单主动复制指令。

从 1.1.1 起，摘要默认存到 `~/Library/Application Support/Pass/handoffs`，启动时清理超过 30 天的新版私有摘要。可选 7、90 天或关闭自动清理。关闭“附带历史对话与 Git 状态”会同时停止保存摘要。项目路径、自定义模板和明确指定的占位符仍可能传给客户端。

项目存储模式使用 `.omo/handoffs/`，请加入项目的 .gitignore。此模式不会自动清理。新诊断日志位于 `~/Library/Application Support/Pass/diagnostics/Pass.log`，只记录固定事件名。旧日志和旧摘要不会自动迁移或删除。

## 升级旧版

应用标识已改为 `io.passapp.Pass`。首次打开新版前退出旧版，完成构建后执行 `scripts/migrate-settings.sh /path/to/old/Pass.app`，再用新版替换旧版。迁移只读取旧版 Pass 配置，保留已设置的新值，包含待确认投递。请重新检查登录项和通知权限。

## 许可证

[MIT](LICENSE)
