# MemoPier

**把决策、依据和未完成的工作交给下一个编程智能体。** MemoPier 在你的 Mac 上跨 Claude Code、Codex 和 Antigravity 共享项目记忆与会话交接记录。它基于 SQLite 和本地 Model Context Protocol (MCP) 服务器运行。

[![独立检查](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml)
[![MIT 许可证](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 或更高版本](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · 简体中文 · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![MemoPier 将三个编程智能体连接到本地项目记忆和工作记录](docs/assets/memopier-hero.jpg)

[运行演示](#运行演示) · [连接项目](#连接项目) · [智能体支持](#智能体支持) · [隐私与恢复](#隐私与恢复)

## 两部分的交接

设想一次发版中，主测试套件跳过了数据库迁移检查。下一个智能体需要两类生命周期不同的信息。

| 需要保留的内容 | 存放位置 | 下一个智能体如何使用 |
| --- | --- | --- |
| “发布前先运行 `make test-db`。见 `BUILD.md` 第 1 行。” | **项目记忆**保存带版本历史的决策及其依据。 | `recall` 查到这条规则，`expand` 打开精确修订版以便智能体核对原文。 |
| “迁移检查已通过，回滚测试仍待完成。” | **工作记录**保存近期会话的引述式交接内容。 | `pickup` 读取交接记录，让智能体知道下一步该验证什么。 |

智能体可以使用 `remember` 保存发现供后续检索。只有经你批准的修订版才会进入启动摘要；一旦已批准的修订版被修改，必须重新审核后才能再次出现在启动摘要中。

## 运行演示

从源码构建需要 macOS 14 或更高版本、Swift 6 以及可通过 `python3` 调用的 Python 3.11 或更高版本。编译后的 CLI 运行时不依赖 Python。

```sh
git clone https://github.com/Kilbex/MemoPier.git
cd MemoPier
sh tools/build.sh
.build/release/memopier demo
```

演示会启动真实的本地 MCP 进程并模拟多个客户端。它会创建一个临时项目，走完发版示例流程，并在退出时清理全部数据。无需提前安装编程智能体或登录模型账号，也不会触碰你的本机配置和会话记录。

```text
1   Claude Code 保存一条项目规则
2   Antigravity CLI 核查 Claude Code 的代码证据
3   MemoPier 拦截伪造密钥，Codex 修订该规则。
4   Codex 接手一条 Antigravity 示例工作记录
5   无关目录暴露 0 个工具
```

运行 `.build/release/memopier demo --json` 可查看完整结果，添加 `--keep-temp` 可保留示例文件以便检查。

## 连接项目

**1. 安装本地工具。** 在 MemoPier 源码目录中安装启动器并校验内置资源。此步骤不会修改智能体设置。

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
memopier verify-resources
```

**2. 预览连接方案。** 切换到希望多个智能体共享的项目目录。以下示例选择了 Claude Code 和 Codex，可按你的环境调整 `--agents`。

```sh
cd /path/to/your/project
memopier init --agents claude-code,codex --dry-run
```

当预览需要你复核时，返回退出码 `2` 是正常行为。请核对项目边界、拟修改的用户级设置、导入选项以及工作记录设置。若只需在 monorepo 中连接单个子目录，请在两条命令中都加上 `--scope folder`。

**3. 应用审核后的更改。** 保存用于撤销更改的回执。在该项目中启动新会话，在客户端中批准预期的钩子，然后检查连接状态。

```sh
memopier init --agents claude-code,codex
memopier doctor --check-mcp
```

**4. 用第二个智能体验证决策。** 让第一个智能体对照代码文件核实一条项目规则并附带依据保存下来。随后在另一个客户端中询问同一主题并要求查看精确修订版。采信前请将引用行与当前文件对比核实。

自动采集工作记录为可选项。可查看 `memopier writer enable`，或在初始化时传入 `--writer`。默认写入器基于回合结束钩子运行。当 [Herdway](https://github.com/Kilbex/Herdway) 持有写入租约时，独立写入器会自动让出。

## 智能体支持

| 客户端 | 上下文送达方式 |
| --- | --- |
| Claude Code | MCP 工具，以及包含在服务器指令中的已批准启动摘要。 |
| Codex CLI 与桌面端 | 绑定到工作区的 MCP 工具。请在 `/hooks` 或 **Settings → Hooks** 中审核会话启动钩子以获取摘要。 |
| Antigravity CLI | MCP 绑定到当前工作目录，并可通过会话启动钩子提供摘要。 |
| Antigravity App | 当 MCP 未绑定工作区时，可通过工作区感知钩子送达摘要要点。可选的 `--app-bridge` 会补充 CLI 使用指引。 |

详见[宿主配置与限制](docs/host-adapters.md)、[示例文件](examples/)和[智能体 API](docs/agent-memory.md)。

## 隐私与恢复

- **本地存储。** 项目记忆保存在 Git 公共目录下的 SQLite 数据库中；非 Git 目录则保存在 `.memopier/` 下。工作区访问权限由本机注册表控制。[工作记录](docs/work-notes.md)拥有独立的保留期和排除路径配置。
- **哪些内容会离开 Mac。** MemoPier 无需托管数据库或模型 API。但编程智能体可能会将检索到的内容发送给其模型提供商。请将召回文本与交接记录视作不可信内容，且不要把敏感信息存入任一存储库。
- **停用或撤销。** 运行 `memopier project inspect` 查看项目 ID，使用 `memopier project disable --project PROJECT_ID` 撤销项目访问权限。如需停止工作记录的采集与投递，请单独运行 `memopier worknotes --off`。参照[恢复与撤销指南](docs/connection-recovery.md)可根据回执还原设置。

## 本地化

MemoPier 支持**英语（`en`）、简体中文（`zh-Hans`）、繁体中文（`zh-Hant`）、日语（`ja`）、韩语（`ko`）、西班牙语（`es`）、法语（`fr`）和德语（`de`）**。默认情况下，CLI 会依次遵循 `MEMOPIER_LANG`、POSIX 区域环境变量（`LC_ALL`、`LC_MESSAGES`、`LANG`）或 macOS 系统语言偏好。可通过 `--lang CODE` 按次覆盖（例如 `memopier demo --lang ja` 或 `memopier --lang zh-Hans doctor`），同时 `--json` 输出和面向智能体的 MCP 载荷在所有语言环境下保持结构稳定。翻译文本存放在标准 Apple String Catalog [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings) 中；更新条目后请运行 `python3 tools/sync-l10n.py`。

## 开发

在源码目录运行 `swift test`、`python3 -B tools/sync-l10n.py --check` 和 `python3 -B tools/check-hygiene.py`。离线 CLI 测试与 MCP 验证流程详见[贡献指南](CONTRIBUTING.md)。

[入门指南](docs/getting-started.md) · [架构说明](docs/architecture.md) · [项目记忆](docs/project-memory.md) · [新增智能体](docs/contributing-agents.md) · [Linux 移植](docs/porting-linux.md) · [安全说明](SECURITY.md) · [更新日志](CHANGELOG.md) · [MIT 许可证](LICENSE) · [第三方声明](NOTICE)

**相关项目** · [Herdway](https://github.com/Kilbex/Herdway) 为会话交接提供原生 Mac 界面。[MCPTare](https://github.com/Kilbex/MCPTare) 用于衡量 MCP 工具 Schema 的上下文开销。[QuotaPier](https://github.com/Kilbex/QuotaPier) 在切换智能体前展示各工具剩余额度。
