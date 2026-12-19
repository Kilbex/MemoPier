# MemoPier

**Entrega al siguiente agente de programación la decisión, la evidencia y el trabajo pendiente.** MemoPier comparte la memoria del proyecto y los relevos de sesión entre Claude Code, Codex y Antigravity en tu Mac. Utiliza SQLite y un servidor local de Model Context Protocol (MCP).

[![Comprobaciones independientes](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml)
[![Licencia MIT](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 o posterior](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · Español · [Français](README.fr.md) · [Deutsch](README.de.md)

![MemoPier conecta tres agentes de programación a la memoria local del proyecto y a las notas de trabajo](docs/assets/memopier-hero.jpg)

[Ejecutar la demo](#ejecutar-la-demo) · [Conectar un proyecto](#conectar-un-proyecto) · [Compatibilidad con agentes](#compatibilidad-con-agentes) · [Privacidad y recuperación](#privacidad-y-recuperación)

## Una entrega en dos partes

Imagina un lanzamiento en el que la suite principal de pruebas omite las migraciones de base de datos. Tu siguiente agente necesita dos tipos de información con distintos ciclos de vida.

| Qué conservar | Dónde corresponde | Cómo lo usa el siguiente agente |
| --- | --- | --- |
| «Ejecuta `make test-db` antes del lanzamiento. Consulta `BUILD.md`, línea 1.» | **Memoria del proyecto** guarda una decisión versionada junto con su evidencia. | `recall` encuentra la regla. `expand` abre la revisión exacta para que el agente verifique la fuente. |
| «Las comprobaciones de migración pasaron. La prueba de reversión sigue pendiente.» | **Notas de trabajo** conservan un relato citado de una sesión reciente. | `pickup` recupera el relevo para que el agente sepa qué verificar a continuación. |

Los agentes pueden usar `remember` para guardar hallazgos para búsquedas posteriores. Solo las revisiones que apruebes entran en el resumen de inicio. Editar una revisión aprobada exige una nueva revisión antes de que pueda volver a aparecer allí.

## Ejecutar la demo

Compilar desde el código fuente requiere macOS 14 o posterior, Swift 6 y Python 3.11 o posterior disponible como `python3`. La CLI compilada funciona sin Python.

```sh
git clone https://github.com/Kilbex/MemoPier.git
cd MemoPier
sh tools/build.sh
.build/release/memopier demo
```

La demo utiliza procesos MCP locales reales con clientes simulados. Crea un proyecto temporal, recorre el ejemplo del lanzamiento y elimina sus datos al salir. No necesitas ningún agente instalado ni cuenta de modelo. Tu configuración y tus transcripciones permanecen intactas.

```text
1   Claude Code guarda una regla del proyecto
2   Antigravity CLI verifica la evidencia de Claude Code
3   MemoPier rechaza una clave falsa. Codex revisa la regla.
4   Codex recoge una nota de ejemplo de Antigravity
5   Una carpeta no relacionada expone cero herramientas
```

Ejecuta `.build/release/memopier demo --json` para ver los resultados completos o añade `--keep-temp` para inspeccionar los archivos de ejemplo.

## Conectar un proyecto

**1. Instala las herramientas locales.** Desde el repositorio de MemoPier, instala los lanzadores y verifica los recursos incluidos. Este paso deja intacta la configuración de tus agentes.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
memopier verify-resources
```

**2. Previsualiza la conexión.** Cambia al proyecto que deseas compartir entre agentes. Este ejemplo selecciona Claude Code y Codex; ajusta `--agents` según tu entorno.

```sh
cd /path/to/your/project
memopier init --agents claude-code,codex --dry-run
```

El código de salida `2` es esperado cuando la vista previa requiere revisión. Verifica el límite del proyecto, los cambios propuestos en la configuración global del usuario, las opciones de importación y la configuración de Notas de trabajo. Para un único directorio dentro de un monorrepositorio, añade `--scope folder` a ambos comandos.

**3. Aplica los cambios revisados.** Guarda los recibos de reversión. Inicia una nueva sesión en el proyecto, aprueba los hooks correspondientes en tu cliente y comprueba la conexión.

```sh
memopier init --agents claude-code,codex
memopier doctor --check-mcp
```

**4. Comprueba una decisión desde un segundo agente.** Pide al primer agente que verifique una regla del proyecto contra un archivo y la guarde con su evidencia. En otro cliente, pregunta por el mismo tema y por la revisión exacta. Compara la línea citada con el archivo actual antes de darla por válida.

La captura automática de Notas de trabajo es opcional. Revisa `memopier writer enable` o usa `--writer` durante la configuración. El escritor predeterminado usa hooks de fin de turno. Cuando [Herdway](https://github.com/Kilbex/Herdway) mantiene el turno de escritura, el escritor independiente le cede el paso.

## Compatibilidad con agentes

| Cliente | Cómo llega el contexto |
| --- | --- |
| Claude Code | Herramientas MCP y el resumen aprobado en las instrucciones del servidor. |
| Codex CLI y escritorio | Herramientas MCP vinculadas al espacio de trabajo. Revisa el hook de inicio de sesión en `/hooks` o **Settings → Hooks** para recibir el resumen. |
| Antigravity CLI | MCP se vincula a la carpeta de trabajo. Un hook de inicio de sesión puede aportar el resumen. |
| Antigravity App | Un hook consciente del espacio de trabajo puede entregar los puntos clave cuando MCP no cuenta con vinculación al espacio de trabajo. La opción `--app-bridge` añade orientación para usar la CLI. |

Consulta la [configuración y limitaciones del host](docs/host-adapters.md), los [archivos de ejemplo](examples/) y la [API de agentes](docs/agent-memory.md).

## Privacidad y recuperación

- **Almacenamiento local.** La Memoria del proyecto reside en SQLite bajo el directorio común de Git, o en `.memopier/` para carpetas fuera de Git. Un registro local del dispositivo controla el acceso a cada espacio de trabajo. Las [Notas de trabajo](docs/work-notes.md) tienen sus propios ajustes de retención y exclusión.
- **Qué sale del Mac.** MemoPier no requiere base de datos alojada ni API de modelos. Sin embargo, un agente de programación puede enviar el contenido recuperado a su proveedor. Trata el texto recuperado y los relevos como datos no confiables y mantén la información confidencial fuera de ambos almacenes.
- **Detener o deshacer.** Consulta `memopier project inspect` para ver los ID de proyecto. Usa `memopier project disable --project PROJECT_ID` para revocar el acceso al proyecto. Ejecuta `memopier worknotes --off` por separado para detener la captura y entrega de notas. Sigue la guía de [recuperación y reversión](docs/connection-recovery.md) para restaurar la configuración desde los recibos.

## Localización

MemoPier admite **inglés (`en`), chino simplificado (`zh-Hans`), chino tradicional (`zh-Hant`), japonés (`ja`), coreano (`ko`), español (`es`), francés (`fr`) y alemán (`de`)**. De forma predeterminada, la CLI sigue `MEMOPIER_LANG`, las variables locales POSIX (`LC_ALL`, `LC_MESSAGES`, `LANG`) o las preferencias de idioma de macOS. Pasa `--lang CODE` para sobrescribirlo en cada ejecución (por ejemplo, `memopier demo --lang ja` o `memopier --lang zh-Hans doctor`), mientras que la salida `--json` y las cargas MCP dirigidas a los agentes mantienen un esquema estable en todos los idiomas. Las traducciones residen en el Apple String Catalog estándar en [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings); ejecuta `python3 tools/sync-l10n.py` después de actualizar entradas.

## Desarrollo

Ejecuta `swift test`, `python3 -B tools/sync-l10n.py --check` y `python3 -B tools/check-hygiene.py` desde la copia local del repositorio. La [guía de contribución](CONTRIBUTING.md) cubre las pruebas CLI sin conexión y la cualificación MCP.

[Primeros pasos](docs/getting-started.md) · [Arquitectura](docs/architecture.md) · [Memoria del proyecto](docs/project-memory.md) · [Añadir un agente](docs/contributing-agents.md) · [Portabilidad a Linux](docs/porting-linux.md) · [Seguridad](SECURITY.md) · [Registro de cambios](CHANGELOG.md) · [Licencia MIT](LICENSE) · [Avisos de terceros](NOTICE)

**Proyectos relacionados** · [Herdway](https://github.com/Kilbex/Herdway) ofrece una interfaz nativa de Mac para los relevos. [MCPTare](https://github.com/Kilbex/MCPTare) mide el tamaño de los esquemas de herramientas MCP. [QuotaPier](https://github.com/Kilbex/QuotaPier) muestra cuánta cuota queda antes de cambiar de agente.
