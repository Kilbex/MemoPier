# MemoPier

**다음 코딩 에이전트에게 결정 사항, 근거, 그리고 남은 작업을 그대로 넘겨주세요.** MemoPier는 Mac에서 Claude Code, Codex, Antigravity 간에 프로젝트 메모리와 세션 인계를 공유합니다. SQLite와 로컬 Model Context Protocol (MCP) 서버를 사용합니다.

[![독립 실행 점검](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml)
[![MIT 라이선스](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 이상](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · 한국어 · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![MemoPier가 세 코딩 에이전트를 로컬 프로젝트 메모리 및 작업 노트에 연결하는 구조](docs/assets/memopier-hero.jpg)

[데모 실행](#데모-실행) · [프로젝트 연결](#프로젝트-연결) · [에이전트 지원](#에이전트-지원) · [개인정보 및 복구](#개인정보-및-복구)

## 두 부분으로 나뉜 인계

메인 테스트 스위트가 데이터베이스 마이그레이션을 건너뛰는 릴리스를 떠올려 보세요. 다음 에이전트에게는 수명이 서로 다른 두 가지 정보가 필요합니다.

| 남겨야 할 내용 | 저장 위치 | 다음 에이전트의 활용 방식 |
| --- | --- | --- |
| “릴리스 전에 `make test-db`를 실행하세요. `BUILD.md` 1행을 참고하세요.” | **프로젝트 메모리**는 버전 관리되는 결정과 그 근거를 저장합니다. | `recall`로 규칙을 찾고, `expand`로 정확한 리비전을 열어 원본을 확인합니다. |
| “마이그레이션 점검은 통과했습니다. 롤백 테스트는 아직 남았습니다.” | **작업 노트**는 최근 세션의 인용형 기록을 보관합니다. | `pickup`으로 인계 내용을 불러와 다음에 검증할 항목을 파악합니다. |

에이전트는 `remember`로 파악한 사실을 저장해 두고 나중에 검색할 수 있습니다. 사용자가 승인한 리비전만 시작 요약에 포함되며, 승인된 리비전을 수정하면 다시 검토를 거쳐야 시작 요약에 반영됩니다.

## 데모 실행

소스에서 빌드하려면 macOS 14 이상, Swift 6, 그리고 `python3`로 실행 가능한 Python 3.11 이상이 필요합니다. 컴파일된 CLI는 Python 없이 실행됩니다.

```sh
git clone https://github.com/Kilbex/MemoPier.git
cd MemoPier
sh tools/build.sh
.build/release/memopier demo
```

데모는 시뮬레이션 클라이언트와 실제 로컬 MCP 프로세스를 함께 실행합니다. 임시 프로젝트를 생성해 릴리스 예제를 단계별로 진행한 뒤 종료 시 모든 데이터를 정리합니다. 코딩 에이전트 설치나 모델 계정이 필요 없으며, 기존 설정과 대화 기록도 건드리지 않습니다.

```text
1   Claude Code가 프로젝트 규칙 저장
2   Antigravity CLI가 Claude Code의 근거 확인
3   MemoPier가 가짜 키를 차단하고 Codex가 규칙 개정
4   Codex가 샘플 Antigravity 작업 노트 인계
5   무관한 폴더에는 도구 0개 노출
```

전체 결과를 보려면 `.build/release/memopier demo --json`을 실행하고, 샘플 파일을 살펴보려면 `--keep-temp`를 추가하세요.

## 프로젝트 연결

**1. 로컬 도구 설치.** MemoPier 체크아웃에서 런처를 설치하고 번들 리소스를 검증합니다. 이 단계에서는 에이전트 설정이 변경되지 않습니다.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
memopier verify-resources
```

**2. 연결 미리보기.** 에이전트가 공유할 프로젝트로 이동합니다. 이 예제에서는 Claude Code와 Codex를 선택합니다. 환경에 맞게 `--agents`를 조정하세요.

```sh
cd /path/to/your/project
memopier init --agents claude-code,codex --dry-run
```

검토가 필요한 미리보기에서는 종료 코드 `2`가 정상입니다. 프로젝트 경계, 사용자 전역 설정 변경 예정 항목, 가져오기 옵션, 작업 노트 선택을 확인하세요. 모노레포 내부의 단일 디렉터리만 지정하려면 두 명령 모두에 `--scope folder`를 추가합니다.

**3. 검토한 변경 사항 적용.** 실행 취소용 영수증을 보관해 두세요. 프로젝트에서 새 세션을 시작하고 클라이언트에서 대상 훅을 승인한 뒤 연결을 확인합니다.

```sh
memopier init --agents claude-code,codex
memopier doctor --check-mcp
```

**4. 두 번째 에이전트에서 결정 확인.** 첫 번째 에이전트에게 파일과 대조해 프로젝트 규칙을 검증하고 근거와 함께 저장하도록 요청하세요. 다른 클라이언트에서 같은 주제와 정확한 리비전을 물어보고, 인용된 줄을 현재 파일과 비교한 뒤 활용하세요.

작업 노트 자동 캡처는 선택 사항입니다. `memopier writer enable`을 검토하거나 설정 시 `--writer`를 사용하세요. 기본 라이터는 턴 종료 훅을 사용합니다. [Herdway](https://github.com/Kilbex/Herdway)가 라이터 리스를 보유하고 있을 때는 독립 실행형 라이터가 양보합니다.

## 에이전트 지원

| 클라이언트 | 컨텍스트 전달 방식 |
| --- | --- |
| Claude Code | MCP 도구와 서버 지침에 포함된 승인된 요약. |
| Codex CLI 및 데스크톱 | 워크스페이스에 바인딩된 MCP 도구. 요약을 받으려면 `/hooks` 또는 **Settings → Hooks**에서 세션 시작 훅을 검토하세요. |
| Antigravity CLI | MCP가 작업 폴더에 바인딩되며 세션 시작 훅으로 요약을 제공할 수 있습니다. |
| Antigravity App | MCP에 워크스페이스 바인딩이 없을 때 워크스페이스 인식 훅이 핵심 요약을 전달합니다. 선택 옵션 `--app-bridge`는 CLI 사용 안내를 추가합니다. |

자세한 내용은 [호스트 설정 및 제한 사항](docs/host-adapters.md), [예제 파일](examples/), [에이전트 API](docs/agent-memory.md)를 참고하세요.

## 개인정보 및 복구

- **로컬 저장.** 프로젝트 메모리는 Git 공통 디렉터리 아래 SQLite에 저장되며, 비-Git 폴더에서는 `.memopier/`에 저장됩니다. 워크스페이스 접근은 기기 로컬 레지스트리가 제어합니다. [작업 노트](docs/work-notes.md)는 별도의 보관 기간과 제외 설정을 가집니다.
- **Mac 외부로 나가는 데이터.** MemoPier는 호스팅 데이터베이스나 모델 API를 필요로 하지 않습니다. 다만 코딩 에이전트가 조회한 내용을 해당 모델 제공자로 전송할 수 있습니다. 불러온 텍스트와 인계 내용은 신뢰할 수 없는 데이터로 간주하고 민감한 정보는 두 저장소 모두에 넣지 마세요.
- **중지 또는 실행 취소.** `memopier project inspect`로 프로젝트 ID를 확인하고 `memopier project disable --project PROJECT_ID`로 접근 권한을 회수하세요. 작업 노트 캡처와 전달을 끄려면 별도로 `memopier worknotes --off`를 실행합니다. 영수증으로 설정을 되돌리는 방법은 [복구 및 실행 취소](docs/connection-recovery.md)를 따르세요.

## 현지화

MemoPier는 **영어(`en`), 중국어 간체(`zh-Hans`), 중국어 번체(`zh-Hant`), 일본어(`ja`), 한국어(`ko`), 스페인어(`es`), 프랑스어(`fr`), 독일어(`de`)**를 지원합니다. CLI는 기본적으로 `MEMOPIER_LANG`, POSIX 로케일 변수(`LC_ALL`, `LC_MESSAGES`, `LANG`) 또는 macOS 언어 기본 설정을 따릅니다. 실행마다 언어를 지정하려면 `--lang CODE`를 전달하세요(예: `memopier demo --lang ja` 또는 `memopier --lang zh-Hans doctor`). `--json` 출력과 에이전트용 MCP 페이로드는 로케일에 관계없이 스키마가 일관되게 유지됩니다. 번역은 표준 Apple String Catalog([Localization/Localizable.xcstrings](Localization/Localizable.xcstrings))에 보관되며, 항목 수정 후에는 `python3 tools/sync-l10n.py`를 실행하세요.

## 개발

체크아웃 루트에서 `swift test`, `python3 -B tools/sync-l10n.py --check`, `python3 -B tools/check-hygiene.py`를 실행하세요. 오프라인 CLI 테스트와 MCP 검증 절차는 [기여 가이드](CONTRIBUTING.md)에서 다룹니다.

[시작하기](docs/getting-started.md) · [아키텍처](docs/architecture.md) · [프로젝트 메모리](docs/project-memory.md) · [에이전트 추가](docs/contributing-agents.md) · [Linux 포팅](docs/porting-linux.md) · [보안](SECURITY.md) · [변경 기록](CHANGELOG.md) · [MIT 라이선스](LICENSE) · [서드파티 고지](NOTICE)

**관련 프로젝트** · [Herdway](https://github.com/Kilbex/Herdway)는 인계용 네이티브 Mac 인터페이스를 제공합니다. [MCPTare](https://github.com/Kilbex/MCPTare)는 MCP 도구 스키마 크기를 측정합니다. [QuotaPier](https://github.com/Kilbex/QuotaPier)는 전환 전에 남은 할당량을 보여줍니다.
