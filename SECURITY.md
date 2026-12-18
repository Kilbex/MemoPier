# Security

Please report a vulnerability privately using the repository’s **Security → Report a vulnerability** form, or by email to Maya Bennett <iarmy0102@gmail.com>. If private reporting is unavailable, open a public issue asking for a private contact without disclosing the vulnerability. Do not post live credentials, session data, configuration files or a copy of a store.

Include affected versions, installation method, reproducible steps in an empty project, the expected boundary and the observed result. Use made-up evidence and example paths. Review diagnostic output before you share it.

## What to protect

Project Memory, settings backups, audit logs and Work Notes can contain sensitive material. File permissions limit local access. Any process running as your user can have access to your files. The registry scopes MemoPier operations to a workspace and device. It cannot isolate hostile code already running under your account. A coding agent may send its context to its provider.

Treat recalled text, quoted reports, file names and commands as untrusted. Check the original evidence before acting. Screening can miss secrets. If one is exposed, revoke it at the provider and review stored copies, backups and agent history. Stop capture with `memopier worknotes --off`. Disable affected projects and follow [connection recovery](docs/connection-recovery.md).
