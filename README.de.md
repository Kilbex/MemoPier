# MemoPier

**Übergib dem nächsten Coding-Agenten die Entscheidung, die Belege und die offenen Arbeiten.** MemoPier teilt Projektgedächtnis und Sitzungsübergaben zwischen Claude Code, Codex und Antigravity auf deinem Mac. Es arbeitet mit SQLite und einem lokalen Model-Context-Protocol-(MCP-)Server.

[![Eigenständige Prüfungen](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml)
[![MIT-Lizenz](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 oder neuer](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · Deutsch

![MemoPier verbindet drei Coding-Agenten mit lokalem Projektgedächtnis und Arbeitsnotizen](docs/assets/memopier-hero.jpg)

[Demo ausführen](#demo-ausführen) · [Projekt verbinden](#projekt-verbinden) · [Unterstützte Agenten](#unterstützte-agenten) · [Datenschutz und Wiederherstellung](#datenschutz-und-wiederherstellung)

## Eine Übergabe in zwei Teilen

Stell dir ein Release vor, bei dem die Haupt-Testsuite Datenbankmigrationen überspringt. Dein nächster Agent braucht zwei Arten von Informationen mit unterschiedlicher Lebensdauer.

| Was erhalten bleiben soll | Wohin es gehört | Wie der nächste Agent es nutzt |
| --- | --- | --- |
| „Vor dem Release `make test-db` ausführen. Siehe `BUILD.md`, Zeile 1.“ | **Projektgedächtnis** speichert eine versionierte Entscheidung samt Beleg. | `recall` findet die Regel. `expand` öffnet die exakte Revision, damit der Agent die Quelle prüfen kann. |
| „Migrationsprüfungen bestanden. Der Rollback-Test steht noch aus.“ | **Arbeitsnotizen** halten einen zitierten Bericht einer aktuellen Sitzung fest. | `pickup` ruft die Übergabe ab, damit der Agent weiß, was als Nächstes zu prüfen ist. |

Agenten können Erkenntnisse mit `remember` für spätere Suchen sichern. Nur von dir freigegebene Revisionen gelangen in die Startzusammenfassung. Wird eine freigegebene Revision bearbeitet, ist eine erneute Prüfung erforderlich, bevor sie dort wieder erscheint.

## Demo ausführen

Für den Build aus den Quellen sind macOS 14 oder neuer, Swift 6 und Python 3.11 oder neuer als `python3` erforderlich. Die kompilierte CLI läuft ohne Python.

```sh
git clone https://github.com/Kilbex/MemoPier.git
cd MemoPier
sh tools/build.sh
.build/release/memopier demo
```

Die Demo startet echte lokale MCP-Prozesse mit simulierten Clients. Sie legt ein temporäres Projekt an, geht das Release-Beispiel durch und löscht ihre Daten beim Beenden wieder. Weder ein installierter Coding-Agent noch ein Modellkonto ist nötig. Deine Einstellungen und Transkripte bleiben unberührt.

```text
1   Claude Code speichert eine Projektregel
2   Antigravity CLI prüft die Belege von Claude Code
3   MemoPier lehnt einen gefälschten Schlüssel ab. Codex überarbeitet die Regel.
4   Codex übernimmt eine Beispiel-Arbeitsnotiz von Antigravity
5   Ein nicht verknüpfter Ordner stellt null Tools bereit
```

Führe `.build/release/memopier demo --json` für die vollständigen Ergebnisse aus oder füge `--keep-temp` hinzu, um die Beispieldateien anzusehen.

## Projekt verbinden

**1. Lokale Werkzeuge installieren.** Installiere aus dem MemoPier-Checkout die Starter und prüfe die mitgelieferten Ressourcen. Dieser Schritt ändert keine Agenten-Einstellungen.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
memopier verify-resources
```

**2. Verbindung in der Vorschau prüfen.** Wechsle in das Projekt, das mehrere Agenten teilen sollen. Dieses Beispiel wählt Claude Code und Codex; passe `--agents` an deine Umgebung an.

```sh
cd /path/to/your/project
memopier init --agents claude-code,codex --dry-run
```

Exit-Code `2` ist bei einer prüfungsbedürftigen Vorschau erwartet. Kontrolliere Projektgrenze, vorgeschlagene Änderungen an benutzerweiten Einstellungen, Importoptionen und die Einstellung für Arbeitsnotizen. Für ein einzelnes Verzeichnis innerhalb eines Monorepos füge beiden Befehlen `--scope folder` hinzu.

**3. Geprüfte Änderungen anwenden.** Bewahre die Rückgängig-Quittungen auf. Starte eine neue Sitzung im Projekt, bestätige die vorgesehenen Hooks in deinem Client und prüfe die Verbindung.

```sh
memopier init --agents claude-code,codex
memopier doctor --check-mcp
```

**4. Eine Entscheidung mit einem zweiten Agenten prüfen.** Bitte den ersten Agenten, eine Projektregel anhand einer Datei zu verifizieren und mit Beleg zu speichern. Frage in einem anderen Client nach demselben Thema und der genauen Revision. Vergleiche die zitierte Zeile mit der aktuellen Datei, bevor du dich darauf stützt.

Die automatische Erfassung von Arbeitsnotizen ist optional. Prüfe `memopier writer enable` oder nutze `--writer` bei der Einrichtung. Der Standard-Writer verwendet Turn-End-Hooks. Solange [Herdway](https://github.com/Kilbex/Herdway) das Writer-Lease hält, tritt der eigenständige Writer zurück.

## Unterstützte Agenten

| Client | Wie der Kontext ankommt |
| --- | --- |
| Claude Code | MCP-Tools sowie die freigegebene Zusammenfassung in den Server-Anweisungen. |
| Codex CLI und Desktop | Workspace-gebundene MCP-Tools. Prüfe für die Zusammenfassung den Session-Start-Hook unter `/hooks` oder **Settings → Hooks**. |
| Antigravity CLI | MCP bindet sich an den Arbeitsordner. Ein Session-Start-Hook kann die Zusammenfassung liefern. |
| Antigravity App | Ein Workspace-bewusster Hook kann die wichtigsten Punkte liefern, wenn MCP keine Workspace-Bindung hat. Das optionale `--app-bridge` ergänzt Hinweise zur Nutzung der CLI. |

Siehe [Host-Konfiguration und Einschränkungen](docs/host-adapters.md), [Beispieldateien](examples/) und die [Agenten-API](docs/agent-memory.md).

## Datenschutz und Wiederherstellung

- **Lokale Speicherung.** Das Projektgedächtnis liegt in SQLite unter dem gemeinsamen Git-Verzeichnis oder in `.memopier/` bei einem Nicht-Git-Ordner. Eine gerätelokale Registry steuert den Workspace-Zugriff. [Arbeitsnotizen](docs/work-notes.md) haben eigene Aufbewahrungs- und Ausschlussregeln.
- **Was den Mac verlässt.** MemoPier benötigt weder eine gehostete Datenbank noch eine Modell-API. Ein Coding-Agent kann jedoch abgerufene Inhalte an seinen Anbieter senden. Behandle abgerufene Texte und Übergaben als nicht vertrauenswürdig und halte sensible Daten aus beiden Speichern fern.
- **Stoppen oder rückgängig machen.** Ermittle Projekt-IDs mit `memopier project inspect`. Nutze `memopier project disable --project PROJECT_ID`, um den Projektzugriff zu entziehen. Führe `memopier worknotes --off` separat aus, um Erfassung und Auslieferung von Notizen zu beenden. Folge [Wiederherstellung und Rückgängigmachen](docs/connection-recovery.md), um Einstellungen anhand von Quittungen wiederherzustellen.

## Lokalisierung

MemoPier unterstützt **Englisch (`en`), Chinesisch (vereinfacht, `zh-Hans`), Chinesisch (traditionell, `zh-Hant`), Japanisch (`ja`), Koreanisch (`ko`), Spanisch (`es`), Französisch (`fr`) und Deutsch (`de`)**. Standardmäßig folgt die CLI `MEMOPIER_LANG`, POSIX-Locale-Variablen (`LC_ALL`, `LC_MESSAGES`, `LANG`) oder den macOS-Spracheinstellungen. Mit `--lang CODE` lässt sich die Sprache pro Aufruf überschreiben (zum Beispiel `memopier demo --lang ja` oder `memopier --lang zh-Hans doctor`), während `--json`-Ausgaben und agentenseitige MCP-Payloads über alle Locales hinweg schemastabil bleiben. Die Übersetzungen liegen im standardmäßigen Apple String Catalog unter [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings); führe nach Änderungen an Einträgen `python3 tools/sync-l10n.py` aus.

## Entwicklung

Führe im Checkout `swift test`, `python3 -B tools/sync-l10n.py --check` und `python3 -B tools/check-hygiene.py` aus. Der [Leitfaden für Mitwirkende](CONTRIBUTING.md) beschreibt Offline-CLI-Tests und die MCP-Qualifizierung.

[Erste Schritte](docs/getting-started.md) · [Architektur](docs/architecture.md) · [Projektgedächtnis](docs/project-memory.md) · [Agent hinzufügen](docs/contributing-agents.md) · [Linux-Portierung](docs/porting-linux.md) · [Sicherheit](SECURITY.md) · [Änderungsprotokoll](CHANGELOG.md) · [MIT-Lizenz](LICENSE) · [Hinweise zu Drittanbietern](NOTICE)

**Verwandte Projekte** · [Herdway](https://github.com/Kilbex/Herdway) bietet eine native Mac-Oberfläche für Übergaben. [MCPTare](https://github.com/Kilbex/MCPTare) misst die Größe von MCP-Tool-Schemas. [QuotaPier](https://github.com/Kilbex/QuotaPier) zeigt vor dem Wechsel das verbleibende Kontingent.
