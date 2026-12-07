# Untrusted Mail-Intake Architecture

Firstmate's untrusted mail-intake pipeline separates credential custody and network-bearing operations from the tool-capable supervisor.
Every inbound message, attachment, repository reference, model output, and image is treated as untrusted data.

## Privilege-Crossing Broker Seam

All secret-bearing operations cross a single root-owned Unix-socket broker seam at `/run/firstmate-mail-intake/broker.sock`.
The broker authenticates the caller on every connection using `SO_PEERCRED` and accepts only the `agentic` user's UID.
Requests use a bounded 4-byte length-prefixed JSON frame (`1 MiB` request cap) naming an operation from a closed enum:

- `imap_poll_opaque`
- `imap_fetch_headers`
- `imap_fetch_bodystructure`
- `imap_fetch_part`
- `imap_find_sent`
- `smtp_send`
- `model_analyze`
- `repo_keygen`
- `repo_ls_remote`
- `repo_fetch`
- `repo_extract`
- `image_decode`
- `secret_cleanup`

Arbitrary commands, paths, environment variables, URLs, and secret reads are refused with closed static error codes.
The broker client and server implementation live in `bin/fm-mail-intake-sandbox.py`, with ACL and CLI helpers in `bin/fm-mail-intake-sandbox.sh`.

## Non-Secret Home Storage

Non-secret intake state lives under `$FM_HOME/config/mail-intake`, `$FM_HOME/data/mail-intake`, and `$FM_HOME/state/mail-intake`.
Because `$FM_HOME` inherits permissive default POSIX ACLs, `bin/fm-mail-intake-sandbox.sh harden-home` creates those directories, strips POSIX ACLs with `setfacl -b`, enforces `0700` on directories and `0600` on files, and verifies that zero group, other, or default ACL entries survive.
The hardening helper never strips ACLs recursively from `$FM_HOME` itself.

Host-level secret custody and root isolation prerequisites live in [docs/mail-intake-host.md](mail-intake-host.md).
