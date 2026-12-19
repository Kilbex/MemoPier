# MemoPier

**把決策、依據和未完成的工作交給下一個程式設計代理。** MemoPier 在你的 Mac 上跨 Claude Code、Codex 與 Antigravity 共享專案記憶與工作階段交接紀錄。它採用 SQLite 與本機 Model Context Protocol (MCP) 伺服器運作。

[![獨立檢查](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml)
[![MIT 授權](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 或更新版本](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · 繁體中文 · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![MemoPier 將三個程式設計代理連線至本機專案記憶與工作紀錄](docs/assets/memopier-hero.jpg)

[執行示範](#執行示範) · [連接專案](#連接專案) · [代理支援](#代理支援) · [隱私與復原](#隱私與復原)

## 兩部分的交接

設想一次釋出中，主測試套件略過了資料庫遷移檢查。下一個代理需要兩類生命週期不同的資訊。

| 需要保留的內容 | 存放位置 | 下一個代理如何使用 |
| --- | --- | --- |
| 「釋出前先執行 `make test-db`。參見 `BUILD.md` 第 1 行。」 | **專案記憶**保存具備版本歷史的決策及其依據。 | `recall` 查出規則，`expand` 開啟確切修訂版讓代理核對原始檔案。 |
| 「遷移檢查已通過，回復測試仍待進行。」 | **工作紀錄**保留近期工作階段的引述式交接說明。 | `pickup` 讀取交接紀錄，讓代理知道下一步要驗證什麼。 |

代理可以使用 `remember` 儲存發現以供日後檢索。只有經你核准的修訂版才會進入啟動摘要；編輯已核准的修訂版後，必須重新審查才能再次出現在啟動摘要中。

## 執行示範

從原始碼建置需要 macOS 14 或更新版本、Swift 6，以及可透過 `python3` 執行的 Python 3.11 或更新版本。編譯後的 CLI 執行時不需要 Python。

```sh
git clone https://github.com/Kilbex/MemoPier.git
cd MemoPier
sh tools/build.sh
.build/release/memopier demo
```

示範會啟動真實的本機 MCP 程序並搭配模擬用戶端。它會建立暫存專案、完整演示釋出範例，並在結束時清除所有資料。不需要預先安裝程式設計代理或登入模型帳號，你的本機設定與對話紀錄都保持不變。

```text
1   Claude Code 儲存一條專案規則
2   Antigravity CLI 核對 Claude Code 的程式碼證據
3   MemoPier 攔截偽造金鑰，Codex 修訂該規則。
4   Codex 接手一條 Antigravity 範例工作紀錄
5   無關資料夾暴露 0 個工具
```

執行 `.build/release/memopier demo --json` 可檢視完整結果，或加上 `--keep-temp` 保留範例檔案以便檢查。

## 連接專案

**1. 安裝本機工具。** 在 MemoPier 原始碼目錄中安裝啟動器並驗證隨附資源。這個步驟不會修改代理設定。

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
memopier verify-resources
```

**2. 預覽連線計畫。** 切換至想讓代理共享的專案目錄。此範例選取了 Claude Code 與 Codex，請依你的環境調整 `--agents`。

```sh
cd /path/to/your/project
memopier init --agents claude-code,codex --dry-run
```

當預覽需要審查時，退出碼 `2` 是預期行為。請確認專案邊界、預計更動的使用者層級設定、匯入選項以及工作紀錄設定。若要在 monorepo 中只針對單一子目錄啟用，請在兩個指令中都加上 `--scope folder`。

**3. 套用審查後的變更。** 保存復原用的回執。在該專案中啟動新工作階段，於用戶端核准預期的掛鉤，然後檢查連線狀態。

```sh
memopier init --agents claude-code,codex
memopier doctor --check-mcp
```

**4. 由第二個代理查驗決策。** 請第一個代理依據檔案核實一條專案規則並連同依據一起儲存。接著在另一個用戶端中查詢相同主題與確切修訂版。在採信前，請先將引用行與目前檔案內容比對確認。

自動擷取工作紀錄為選用功能。請檢視 `memopier writer enable` 或在設定時加上 `--writer`。預設寫入器使用回合結束掛鉤。當 [Herdway](https://github.com/Kilbex/Herdway) 持有寫入租約時，獨立寫入器會自動禮讓。

## 代理支援

| 用戶端 | 上下文送達方式 |
| --- | --- |
| Claude Code | MCP 工具，以及包含於伺服器指示中的已核准摘要。 |
| Codex CLI 與桌面版 | 繫結至工作區的 MCP 工具。請在 `/hooks` 或 **Settings → Hooks** 檢視工作階段啟動掛鉤以取得摘要。 |
| Antigravity CLI | MCP 繫結至工作資料夾，並可透過工作階段啟動掛鉤提供摘要。 |
| Antigravity App | 當 MCP 缺乏工作區繫結時，工作區感知掛鉤可傳遞重點摘要。選用的 `--app-bridge` 會補充使用 CLI 的指引。 |

詳見[宿主設定與限制](docs/host-adapters.md)、[範例檔案](examples/)與[代理 API](docs/agent-memory.md)。

## 隱私與復原

- **本機儲存。** 專案記憶儲存在 Git 共用目錄下的 SQLite 資料庫中；非 Git 資料夾則存於 `.memopier/`。工作區存取權限由本機登錄檔控管。[工作紀錄](docs/work-notes.md)具備獨立的保留期限與排除設定。
- **哪些資料會離開 Mac。** MemoPier 不需要託管資料庫或模型 API。但程式設計代理可能會將檢索到的內容傳送給其模型供應商。請將喚回的文字與交接內容視為不受信任的資料，且不要在兩處儲存區中放入敏感資訊。
- **停用或復原。** 執行 `memopier project inspect` 查詢專案 ID，並使用 `memopier project disable --project PROJECT_ID` 撤銷專案存取權限。請另外執行 `memopier worknotes --off` 以停止擷取與傳遞工作紀錄。依循[復原與撤銷指南](docs/connection-recovery.md)可透過回執還原設定。

## 在地化

MemoPier 支援**英文（`en`）、簡體中文（`zh-Hans`）、繁體中文（`zh-Hant`）、日文（`ja`）、韓文（`ko`）、西班牙文（`es`）、法文（`fr`）與德文（`de`）**。CLI 預設會依序跟隨 `MEMOPIER_LANG`、POSIX 語系變數（`LC_ALL`、`LC_MESSAGES`、`LANG`）或 macOS 系統語言偏好。可在每次呼叫時透過 `--lang CODE` 覆寫（例如 `memopier demo --lang ja` 或 `memopier --lang zh-Hans doctor`），而 `--json` 輸出與面向代理的 MCP 承載內容在各語系間皆維持結構穩定。翻譯條目存放於標準 Apple String Catalog [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings)；更新條目後請執行 `python3 tools/sync-l10n.py`。

## 開發

於原始碼目錄執行 `swift test`、`python3 -B tools/sync-l10n.py --check` 與 `python3 -B tools/check-hygiene.py`。離線 CLI 測試與 MCP 驗證流程詳見[貢獻指南](CONTRIBUTING.md)。

[入門指南](docs/getting-started.md) · [架構說明](docs/architecture.md) · [專案記憶](docs/project-memory.md) · [新增代理](docs/contributing-agents.md) · [Linux 移植](docs/porting-linux.md) · [安全性](SECURITY.md) · [變更日誌](CHANGELOG.md) · [MIT 授權](LICENSE) · [第三方聲明](NOTICE)

**相關專案** · [Herdway](https://github.com/Kilbex/Herdway) 提供原生的 Mac 交接介面。[MCPTare](https://github.com/Kilbex/MCPTare) 用於量測 MCP 工具 Schema 大小。[QuotaPier](https://github.com/Kilbex/QuotaPier) 在切換代理前顯示剩餘額度。
