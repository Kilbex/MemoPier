<p align="center">
  <img src="docs/assets/memopier-hero.jpg" alt="MemoPier — 面向编程智能体的本地共享记忆与会话交接引擎" width="100%">
</p>

<h1 align="center">MemoPier</h1>

<p align="center">
  <strong>在 Mac 上为 Claude Code、Codex 和 Antigravity 共享本地项目记忆与会话交接记录。</strong>
</p>

<p align="center">
  <a href="README.md"><img src="https://img.shields.io/badge/lang-English-blue.svg" alt="English"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT License"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B-black.svg" alt="macOS 14+">
  <img src="https://img.shields.io/badge/swift-6.0-F05138.svg" alt="Swift 6">
  <img src="https://img.shields.io/badge/cloud-zero-10B981.svg" alt="零云端">
</p>

---

## 为什么选择 MemoPier

在 Claude Code、Codex 和 Antigravity 之间切换工作时，下一个智能体往往“彻底失忆”——重复踩坑、反复重读文件，并追问上一次会话到底改了什么。

- **Claude Code** 发现 `make test` 会跳过数据库迁移检查并记录规则与代码证据；
- **Antigravity** 可即时检索规则并核对来源；
- **Codex** 通过 `pickup` 读取上次会话交接摘要，清楚知道改了哪些文件、还有什么未测试。

**无需账号、无需云端数据库、无需额外模型调用。** 核心 3 个 MCP 工具仅占约 **524 tokens**（可选 `pickup` 约 149 tokens），未启用目录暴露 **0 个工具**。

---

## 快速开始

需要 **macOS 14+**。从源码目录安装需要 Swift 6 和 Python 3.11 或更高版本，安装完成后请按提示将 `~/.local/bin` 加入 `PATH`：

```sh
git clone https://github.com/Kilbex/MemoPier.git
cd MemoPier
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
```

先运行离线演示（启动真实本地 MCP 子进程模拟三个智能体，退出自动清理，**绝不触碰本机配置**）：

```sh
memopier demo
```

在项目目录中预览并启用（所有改动均有差异预览与原子备份，可一键撤销）：

```sh
cd /path/to/your/project
memopier init --dry-run
memopier init
memopier doctor
```

> 预览需要你检查更改时，退出码为 2。请保存用于撤销更改的回执。Codex 用户需在 `/hooks` 中确认信任；当 Antigravity App 全局 MCP 未绑定工作区时，可选择 `memopier init --app-bridge`。

---

## 数据与隐私边界

- **项目记忆（Project Memory）：** 保存在本地 SQLite 中。智能体写入后立即可检索，但**只有经你明确批准的版本**才会进入启动摘要；任何修订都需要重新批准。
- **工作记录（Work Notes）：** 独立保存会话交接引用并标记为待核实。开关对整台 Mac 生效，可通过 `memopier worknotes --exclude /绝对路径` 排除敏感目录。
- **自动采集可选：** `memopier init --writer` 默认基于会话钩子，无需常驻后台进程；当可选桌面应用 [Herdway](https://github.com/Kilbex/Herdway) 运行时，独立写入器会自动让出写入租约。
- **零遥测与本地安全：** 仅使用本地文件与 stdio，内置 18 条敏感凭证拦截规则，绝不自动信任克隆的第三方仓库，也不改动 `AGENTS.md` / `CLAUDE.md` / `GEMINI.md`。编程智能体可能会将检索到的内容发给模型提供商，请勿保存敏感信息。

---

## Kilbex 本地智能体套件

| 项目 | 定位 | 形态 |
|---|---|---|
| [**Herdway**](https://github.com/Kilbex/Herdway) | 统一会话交接、额度余量、Doctor 修复与 MCP 诊断的原生 macOS 应用 | macOS App |
| [**MemoPier**](https://github.com/Kilbex/MemoPier) | 本地 SQLite 项目记忆与跨智能体会话交接引擎 | CLI + Swift Kit |
| [**MCPTare**](https://github.com/Kilbex/MCPTare) | 只读 MCP 发现与 stdio/HTTP/SSE Token 称重体检工具 | CLI + Swift Kit |
| [**QuotaPier**](https://github.com/Kilbex/QuotaPier) | 本地额度窗口、状态栏、历史曲线与 API 定价工具 | CLI + Swift Kit |

---

参阅[入门指南](docs/getting-started.md) · [配置与恢复](docs/connection-recovery.md) · [架构说明](docs/architecture.md) · [安全说明](SECURITY.md) · [贡献指南](CONTRIBUTING.md) · [MIT 许可证](LICENSE) · [第三方声明](NOTICE)
