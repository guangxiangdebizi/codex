# Codex provider switcher

This directory contains a Windows PowerShell switcher for Codex CLI 0.144.1
and newer.

It keeps the ChatGPT/OpenAI subscription profile as the baseline:

1. Use the official profile while both the 5-hour and weekly windows have
   quota.
2. Switch to the configured proxy profile when either structured rate-limit
   window reaches 100%.
3. Remember every exhausted window and wait for all relevant reset timestamps.
4. Switch back to the official profile after the strictest reset timestamp.
5. Allow manual `official`, `proxy`, and `auto` overrides at any time.

The repository never stores credentials. Installation copies the existing local
proxy profile from:

```text
~/.codex/backups/official
~/.codex/backups/proxy
```

For the official profile, the installer first selects the newest local
`config*.toml*` snapshot whose provider is exactly `openai` and the newest
ChatGPT `auth*.json*` snapshot. It falls back to
`~/.codex/backups/official`.

into the private runtime directory:

```text
~/.codex/switcher/profiles
```

## Install

Open PowerShell in this directory and run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass `
  -File .\codex-switcher.ps1 install
```

Installation creates:

- `codex-switch.cmd` in the npm global command directory.
- `codex-auto.cmd` in the npm global command directory.
- A per-user logon task named `CodexProviderAutoSwitcher`.
- Private profile/state files under `~/.codex/switcher`.

## Commands

```powershell
codex-switch status
codex-switch auto
codex-switch official
codex-switch proxy
```

Use `codex-auto` instead of `codex` when you want the launcher to restart and
resume the latest interactive session after an official-to-proxy transition:

```powershell
codex-auto
codex-auto exec "Fix the failing tests"
```

## Seamless behavior boundary

The background watcher atomically changes `config.toml` and `auth.json`.
Existing Codex processes normally retain the provider and authentication loaded
at process startup.

`codex-auto` handles both official-to-proxy exhaustion and proxy-to-official
recovery by terminating the managed child after the profile transition and
starting:

```text
codex resume --last
```

This preserves the session but can interrupt an in-flight turn during a provider
transition. A fully transparent retry of the exact same turn requires native
Codex support.

## Validation

```powershell
powershell -NoProfile -ExecutionPolicy Bypass `
  -File .\tests\test-codex-switcher.ps1
```

The tests use isolated temporary homes and fake structured rate-limit events.
They do not read or print real credentials.

When the proxy profile is active, `rate-limit-probe.mjs` starts an isolated
official `codex app-server` and calls `account/rateLimits/read` once per minute.
This allows automatic recovery to the official profile without waiting for a
new official interactive session.
