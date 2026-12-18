# Contributing to MemoPier

Use a Mac running macOS 14 or later with a Swift 6 toolchain, Git and Python 3.11 or later. The standalone build needs no other repository or running coding agent.

```sh
python3 -B tools/check-hygiene.py
sh tools/build.sh
swift test
.build/release/memopier demo --json
(cd qualification && python3 -B -m unittest test_build test_work_notes test_project_memory test_memory_language test_include_names test_engine test_standalone)
```

Use private temporary fixture homes with `MEMOPIER_HOME` and `MEMOPIER_DATA`. Keep fixture repositories for Work Notes under an owned folder such as `~/Library/Caches`. The real policy rejects system temporary directories. Never use a live transcript, pay for model calls in tests or check in diagnostic receipts.

Keep agent tool schemas small and owner actions separate. Test unauthorized folders, malformed input and revocation in an open session. Show exact-version behavior and byte-for-byte restoration where appropriate. Run `python3 qualification/worknote_performance.py` on an idle Mac for changes to startup, status or pickup. Regenerate `BuildInfo.swift` with `python3 tools/prepare-build.py` after changing runtime sources.

Read the [agent adapter guide](docs/contributing-agents.md), [Linux porting guide](docs/porting-linux.md) or [release checklist](docs/releasing.md) before starting related work. Include a short explanation of the behavior change and commands you ran. Report security issues [privately](SECURITY.md).
