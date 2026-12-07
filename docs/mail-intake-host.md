# Mail-Intake Host Isolation and Secret Custody

Live untrusted mail intake requires host-level credential separation outside `$FM_HOME`.
Hermetic CI validates the broker IPC protocol, closed operation enum, static error codes, and `$FM_HOME` ACL hardening without root, while host network namespaces (`ip netns` and `nftables`) and systemd units are provisioned separately.

## Dedicated OS Identity and Secret Paths

Create a dedicated `fm-mail-intake` user and group with no membership in `agents` or `docker`, no `sudo` access, and no `$FM_HOME` or project mounts.
Store all credentials outside `$FM_HOME`, owned by `fm-mail-intake:fm-mail-intake` with mode `0700` on directories, `0600` on files, and zero group, other, or default POSIX ACLs:

- `/etc/firstmate-mail-intake/mail.env` - `FM_MAIL_USER`, `FM_MAIL_PASS`, `FM_IMAP_HOST`, and `FM_SMTP_HOST`.
- `/etc/firstmate-mail-intake/model.env` - `FM_LITELLM_BASE_URL` and a budget-capped LiteLLM key (separate from `/etc/agentic/.env`).
- `/var/lib/firstmate-mail-intake/keys/` - per-review read-only Ed25519 deploy private keys.

The broker socket lives at `/run/firstmate-mail-intake/broker.sock` and accepts connections only from the `agentic` UID via `SO_PEERCRED`.

## Local Verification

Run `bin/fm-mail-intake-sandbox.sh secret-paths` to inspect the external secret custody contract.
Run `bin/fm-mail-intake-sandbox.sh harden-home <FM_HOME>` and `bin/fm-mail-intake-sandbox.sh verify-home <FM_HOME>` to harden and verify non-secret `$FM_HOME` intake directories.
See [docs/mail-intake.md](mail-intake.md) for the broker IPC boundary.
