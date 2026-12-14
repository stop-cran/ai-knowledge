---
name: apk-delivery
description: >-
    Deliver a signed release APK from an Android repository to the owner's phone over
    USB (Windows MTP), bound to a verified-fresh commit. Use when asked to put, copy,
    send or install a build on the phone, or to check that a phone APK matches the
    latest repo version. Handles fetch/pull, naming, signature check, no-overwrite
    copy and the saved phone record in one command.
user-invocable: true
---

# APK delivery

**Goal.** The owner's phone has, in `Internal storage\Download`, a release APK built
from the commit they expect (by default the tip of `origin/<default branch>`), signed
with the expected key, under a name that says which commit it is.

**Deliverable.** The JSON report the script prints (status, commit, file name,
SHA-256, certificate digest, master copy, device, destination), relayed to the owner
with any deviation from the route below.

**Boundaries.**
- Never overwrite or delete files on the phone or in the master folder. The script
  refuses a name collision (exit 5); choose a new name with `-Suffix`, never delete.
- Building runs Gradle. Pass `-Build` only with consent from whoever gates Gradle runs
  (the coordinator or owner); otherwise deliver an existing APK bound to the commit.
- Signing keys, passwords and the device record stay local, never in git. Passwords are
  read from environment variables named in the config, not passed on the command line.
- Ask the owner which phone to use only when the script exits 3; do not guess.

**Default route.** This is a default, not the only permitted path: a missing
instruction is not a prohibition. If it does not fit, stay within the boundaries and
report what you did differently and why.

1. From the Android checkout, plan without writing anything:
   ```powershell
   $deliver = "$HOME\.copilot\skills\apk-delivery\reference\Deliver-Apk.ps1"
   powershell -NoProfile -ExecutionPolicy Bypass -File $deliver -RepoPath . -DryRun
   ```
   Add `-Pull` if the owner wants the latest remote changes: it fast-forwards a clean
   checkout that is behind and refuses one with local commits.
2. Act on the exit code (table below). On 0, rerun without `-DryRun` (and with the same
   `-Pull`/`-Build`/`-Apk` choices).
3. Relay the report. Say whether the APK was built in this run or reused from the
   master folder, and name any `-Suffix` you added.

| Exit | Meaning | What to do |
|---|---|---|
| 0 | Delivered (`planned` with `-DryRun`) | Report. |
| 1 | Unexpected error or failed build | Report the message; do not retry blindly. |
| 2 | Checkout dirty, stale, or ahead of origin | Commit/stash is the owner's call; `-Pull` only fast-forwards. Never weaken the check. |
| 3 | No saved phone, or it matches nothing | Show the owner the candidate names from the message, ask once, rerun with `-Device '<exact name>'`; that saves the record. |
| 4 | No MTP device, locked, wrong USB mode, or copy timed out | Ask the owner to connect, unlock and choose **File transfer**; rerun. |
| 5 | Same name already on the phone or a different master file | Ask whether a new name is wanted; if so, rerun with `-Suffix -2` (or similar). |
| 6 | Config missing, package or signing certificate mismatch | Fix the local config from the signing guide it names; never deliver a mismatched signature. |
| 7 | No APK bound to the commit | Get consent and rerun with `-Build`, or pass `-Apk` for an APK made from this commit. |

## Local configuration

`$env:APK_DELIVERY_CONFIG`, else `~\.apk-delivery\config.json`. Start from
[`reference/config.example.json`](reference/config.example.json). `repos` is keyed by the
origin repository name (`md-reader-android`). Required per repo: `app` (file-name
prefix) and `certSha256` (the release certificate's SHA-256, from
`apksigner verify --print-certs` on a known-good release). Optional: `package`,
`module` (default `app`), `defaultBranch` (default: `origin/HEAD`, else `main`),
`releaseDir` (default `D:\Copilot\<repo>\release`), `signingGuide`, and for signing an
unsigned build `keystore`, `keyAlias`, `ksPassEnv`, `keyPassEnv`. `sdkDir` (top level)
locates `build-tools`; otherwise `ANDROID_HOME`, `ANDROID_SDK_ROOT` or
`%LOCALAPPDATA%\Android\Sdk`. The script writes only `device` (after `-Device`).

## What the script enforces

Each line names the test in `reference/Deliver-Apk.Tests.ps1` that exercises it.

- Freshness: `git fetch origin`, clean worktree including untracked files, `HEAD` equal
  to `origin/<default>` or `-Commit` — *dirty/stale/refusal does not move HEAD*.
  `-NoFetch` checks only the last fetched state and reports `fetched: false`.
- `-Pull` is fast-forward only — *-Pull fast-forwards…*, *-Pull refuses… local commits*.
- An existing APK is accepted only if its file name contains `-<sha7>` or a
  `<apk>.provenance.json` sidecar names the commit — *not bound / sidecar binds*. This is
  a naming contract, not proof of what Gradle compiled; build with `-Build` when in doubt.
- Name `<app>-<versionName>-<sha7>[<Suffix>].apk`, versionName read from the APK
  (`aapt2 dump badging`) — *name is…, suffix…, versionName with a space…, versionName
  is not taken from platformBuildVersionName* (real aapt2 36 output).
- Package and certificate digest must match the config — *different signing
  certificate / package is refused*.
- Master copy: created with a provenance sidecar; an identical file is reused; a
  different one is refused — *differing master copy is a collision…*.
- Device: chosen by saved exact name, else by saved USB VID/PID if exactly one matches;
  never by the shell's `Type` column (the owner's Huawei phone shows as
  `LAPTOP-I0LGLLA8 6338`, VID `12d1`, and is not visible to adb) — *Device selection*.
- Phone: a name present with or without `.apk` is a collision; `CopyHere` never uses
  "yes to all"; success only when the phone reports the full size — *existing file on
  the phone…, listing without extensions…*.

Not covered by the tests: Windows Shell COM, `aapt2`/`apksigner` invocation and
Gradle (the tests replace them). They were exercised once on 2026-12-14 (md-reader
f1bf385, aapt2/apksigner 36.0.0, the Huawei phone): dry run without a record → exit 3
listing the phone; `-Device` → delivered `md-reader-0.1.0-f1bf385-e2e1.apk` with
matching size and saved the record; rerun → saved name matched, exit 5. The phone
lists files without `.apk`. `-Build` and signing an unsigned build have not been run.

A device refusal (3/4/5) after a successful master step leaves the master copy in
place; a rerun reuses it.

## Report and feedback

Report: verified results (the JSON fields), deviations from the default route with
reasons, and for each discrepancy *observed → expected → proposed change* with an
anchor (exit code, message, file). Leave feedback for this skill in the decision
journal named in the `stop-cran/ai-knowledge` README (`skill-lessons.md`); the owner
decides on proposals. Facts about one phone or one checkout belong in the local config
or a run note, not in this skill.
