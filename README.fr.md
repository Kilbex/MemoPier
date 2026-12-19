# MemoPier

**Transmettez au prochain agent de codage la décision, les preuves et le travail restant.** MemoPier partage la mémoire de projet et les relais de session entre Claude Code, Codex et Antigravity sur votre Mac. Il repose sur SQLite et un serveur local Model Context Protocol (MCP).

[![Vérifications autonomes](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml)
[![Licence MIT](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 ou ultérieur](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · Français · [Deutsch](README.de.md)

![MemoPier connecte trois agents de codage à la mémoire locale de projet et aux notes de travail](docs/assets/memopier-hero.jpg)

[Lancer la démo](#lancer-la-démo) · [Connecter un projet](#connecter-un-projet) · [Prise en charge des agents](#prise-en-charge-des-agents) · [Confidentialité et récupération](#confidentialité-et-récupération)

## Un relais en deux parties

Imaginez une mise en production où la suite de tests principale ignore les migrations de base de données. Votre prochain agent a besoin de deux informations aux durées de vie différentes.

| Ce qu'il faut conserver | Où cela va | Comment le prochain agent l'utilise |
| --- | --- | --- |
| « Exécutez `make test-db` avant la publication. Voir `BUILD.md`, ligne 1. » | **Mémoire de projet** stocke une décision versionnée et ses preuves. | `recall` retrouve la règle. `expand` ouvre la révision exacte afin que l'agent puisse vérifier la source. |
| « Les vérifications de migration ont réussi. Le test de retour arrière reste en attente. » | **Notes de travail** conservent un compte rendu cité d'une session récente. | `pickup` récupère le relais afin que l'agent sache quoi vérifier ensuite. |

Les agents peuvent utiliser `remember` pour enregistrer leurs constats en vue de recherches ultérieures. Seules les révisions que vous approuvez entrent dans le résumé de démarrage. Modifier une révision approuvée nécessite une nouvelle validation avant qu'elle puisse y réapparaître.

## Lancer la démo

La compilation depuis les sources nécessite macOS 14 ou ultérieur, Swift 6 et Python 3.11 ou ultérieur accessible via `python3`. La CLI compilée s'exécute sans Python.

```sh
git clone https://github.com/Kilbex/MemoPier.git
cd MemoPier
sh tools/build.sh
.build/release/memopier demo
```

La démo exécute de vrais processus MCP locaux avec des clients simulés. Elle crée un projet temporaire, déroule l'exemple de mise en production et supprime ses données en quittant. Aucun agent installé ni compte de modèle n'est requis. Vos réglages et transcriptions restent intacts.

```text
1   Claude Code enregistre une règle de projet
2   Antigravity CLI vérifie les preuves de Claude Code
3   MemoPier rejette une fausse clé. Codex révise la règle.
4   Codex récupère une note d'exemple d'Antigravity
5   Un dossier non lié n'expose aucun outil
```

Exécutez `.build/release/memopier demo --json` pour obtenir tous les résultats, ou ajoutez `--keep-temp` pour inspecter les fichiers d'exemple.

## Connecter un projet

**1. Installez les outils locaux.** Depuis votre copie locale de MemoPier, installez les lanceurs et vérifiez les ressources intégrées. Cette étape ne modifie pas les réglages de vos agents.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
memopier verify-resources
```

**2. Prévisualisez la connexion.** Placez-vous dans le projet que vous souhaitez partager entre agents. Cet exemple sélectionne Claude Code et Codex ; adaptez `--agents` à votre environnement.

```sh
cd /path/to/your/project
memopier init --agents claude-code,codex --dry-run
```

Un code de sortie `2` est attendu pour un aperçu qui exige une vérification. Contrôlez les limites du projet, les modifications proposées aux réglages globaux de l'utilisateur, les options d'importation et le choix relatif aux Notes de travail. Pour un seul répertoire dans un monorepo, ajoutez `--scope folder` aux deux commandes.

**3. Appliquez les modifications vérifiées.** Conservez les reçus d'annulation. Démarrez une nouvelle session dans le projet, approuvez les hooks prévus dans votre client et vérifiez la connexion.

```sh
memopier init --agents claude-code,codex
memopier doctor --check-mcp
```

**4. Vérifiez une décision depuis un second agent.** Demandez au premier agent de vérifier une règle de projet à partir d'un fichier et de l'enregistrer avec sa preuve. Dans un autre client, demandez le même sujet ainsi que la révision exacte. Comparez la ligne citée au fichier actuel avant de vous y fier.

La capture automatique des Notes de travail est facultative. Examinez `memopier writer enable` ou utilisez `--writer` lors de l'initialisation. L'enregistreur par défaut s'appuie sur des hooks de fin de tour. Lorsque [Herdway](https://github.com/Kilbex/Herdway) détient le bail d'écriture, l'enregistreur autonome lui cède la priorité.

## Prise en charge des agents

| Client | Mode de transmission du contexte |
| --- | --- |
| Claude Code | Outils MCP et résumé approuvé inclus dans les instructions du serveur. |
| Codex CLI et Desktop | Outils MCP liés à l'espace de travail. Vérifiez le hook de démarrage de session dans `/hooks` ou **Settings → Hooks** pour obtenir le résumé. |
| Antigravity CLI | MCP est lié au dossier de travail. Un hook de démarrage de session peut fournir le résumé. |
| Antigravity App | Un hook sensible à l'espace de travail peut transmettre les points clés lorsque MCP ne dispose pas de liaison d'espace de travail. L'option `--app-bridge` ajoute des instructions d'utilisation de la CLI. |

Consultez la [configuration des hôtes et les limites](docs/host-adapters.md), les [fichiers d'exemple](examples/) et l'[API agent](docs/agent-memory.md).

## Confidentialité et récupération

- **Stockage local.** La Mémoire de projet réside dans SQLite sous le répertoire commun Git, ou dans `.memopier/` pour un dossier non Git. Un registre local à la machine contrôle l'accès aux espaces de travail. Les [Notes de travail](docs/work-notes.md) disposent de leurs propres réglages de rétention et d'exclusion.
- **Ce qui quitte le Mac.** MemoPier n'a besoin d'aucune base de données hébergée ni d'aucune API de modèle. Un agent de codage peut toutefois envoyer le contenu récupéré à son fournisseur. Traitez les textes rappelés et les relais comme des données non fiables et ne placez aucune donnée sensible dans ces deux magasins.
- **Arrêter ou annuler.** Exécutez `memopier project inspect` pour trouver les identifiants de projet. Utilisez `memopier project disable --project PROJECT_ID` pour révoquer l'accès au projet. Exécutez `memopier worknotes --off` séparément pour arrêter la capture et la diffusion des notes. Suivez le guide de [récupération et d'annulation](docs/connection-recovery.md) pour restaurer les réglages à partir des reçus.

## Localisation

MemoPier prend en charge **l'anglais (`en`), le chinois simplifié (`zh-Hans`), le chinois traditionnel (`zh-Hant`), le japonais (`ja`), le coréen (`ko`), l'espagnol (`es`), le français (`fr`) et l'allemand (`de`)**. Par défaut, la CLI suit `MEMOPIER_LANG`, les variables de locale POSIX (`LC_ALL`, `LC_MESSAGES`, `LANG`) ou les préférences de langue de macOS. Passez `--lang CODE` pour surcharger la langue à l'invocation (par exemple `memopier demo --lang ja` ou `memopier --lang zh-Hans doctor`), tandis que la sortie `--json` et les charges utiles MCP destinées aux agents conservent un schéma stable d'une locale à l'autre. Les traductions se trouvent dans l'Apple String Catalog standard [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings) ; exécutez `python3 tools/sync-l10n.py` après toute mise à jour.

## Développement

Exécutez `swift test`, `python3 -B tools/sync-l10n.py --check` et `python3 -B tools/check-hygiene.py` depuis le dépôt cloné. Le [guide de contribution](CONTRIBUTING.md) présente les tests CLI hors ligne et la qualification MCP.

[Prise en main](docs/getting-started.md) · [Architecture](docs/architecture.md) · [Mémoire de projet](docs/project-memory.md) · [Ajouter un agent](docs/contributing-agents.md) · [Portage Linux](docs/porting-linux.md) · [Sécurité](SECURITY.md) · [Journal des modifications](CHANGELOG.md) · [Licence MIT](LICENSE) · [Mentions tierces](NOTICE)

**Projets associés** · [Herdway](https://github.com/Kilbex/Herdway) offre une interface Mac native pour les relais. [MCPTare](https://github.com/Kilbex/MCPTare) mesure la taille des schémas d'outils MCP. [QuotaPier](https://github.com/Kilbex/QuotaPier) indique le quota restant avant de changer d'agent.
