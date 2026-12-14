---
name: apk-delivery
description: >-
    Deliver a signed release APK from an Android repository to the owner's phone over
    USB (Windows MTP), bound to a verified-fresh commit. Use when asked to put, copy,
    send or install a build on the phone, or to see whether the phone already has the
    APK for the latest repo version (verified by read-back). Handles fetch/pull, naming,
    signature check, no-overwrite copy and the saved phone record in one command.
user-invocable: true
---

# APK delivery

**Goal.** The owner's phone has, in `Internal storage\Download`, a release APK built
from the commit they expect (by default the tip of `origin/<default branch>`), signed
with the expected key, under a name that says which commit it is.

**Deliverable.** The JSON report the script prints on stdout (status, commit, target,
pull, file name, SHA-256, certificate digest, master copy, device, destination),
relayed to the owner with any deviation from the route below.

**Boundaries.**
- Never overwrite or delete files on the phone or in the master folder. The script
  refuses a different file under the same name (exit 5); a new name is `-Suffix`,
  and deleting anything on the phone is the owner's action, not yours.
- Building runs Gradle. Pass `-Build` (without `-DryRun`) only with consent from
  whoever gates Gradle runs (the coordinator or owner); otherwise deliver an existing
  APK bound to the commit.
- Signing keys, passwords and the device record stay local, never in git. Passwords are
  read from environment variables named in the config, not passed on the command line.
- Ask the owner which phone to use only when the script exits 3; do not guess.

**Default route.** This is a default, not the only permitted path: a missing
instruction is not a prohibition. If it does not fit, stay within the boundaries and
report what you did differently and why.

1. From the Android checkout, plan without writing anything (no pull, build, copy or
   config change):
   ```powershell
   $deliver = "$HOME\.copilot\skills\apk-delivery\reference\Deliver-Apk.ps1"
   powershell -NoProfile -ExecutionPolicy Bypass -File $deliver -RepoPath . -DryRun
   ```
   Add `-Pull` if the owner wants the latest remote changes: it fast-forwards a clean
   default branch (or detached HEAD) that is behind; the dry run only reports
   `pull.from`/`pull.to`. Add `-Build` if no APK exists for the commit yet: the dry run
   then skips the build and checks freshness and the phone.
2. Act on the exit code (table below). On 0, rerun without `-DryRun` with the same
   `-Pull`/`-Build`/`-Apk`/`-Suffix` choices.
3. If a later refusal (3, 4, 5) comes after a build, rerun **without** `-Build`: the
   master copy for the commit is found and reused.
4. Relay the report. Say whether the APK was built in this run or reused, name any
   `-Suffix`, and if `target` is `explicit`, say the APK is from that SHA, not the tip of
   `origin/<default>`. `already-present` means the phone already had that file and its
   read-back SHA-256 matched; nothing was copied.

| Exit | Meaning | What to do |
|---|---|---|
| 0 | `delivered`, `already-present`, or `planned` (`-DryRun`) | Report. |
| 1 | Unexpected error or failed build | Report the message; do not retry blindly. |
| 2 | Checkout dirty, stale, ahead of origin, or `-Pull` on another branch | Commit/stash/checkout is the owner's call; `-Pull` only fast-forwards. Never weaken the check. |
| 3 | No saved phone, or it matches nothing | Show the owner the candidate names from the message, ask once, rerun with `-Device '<exact name>'`; that saves the record. |
| 4 | No MTP device, locked, wrong USB mode, storage/folder not found, copy timed out, or the phone file could not be read back or read back different after a copy | Follow the message: connect, unlock and choose **File transfer**; or set `device.storage`/`device.folder`. After a timeout or a bad read-back, an incomplete file may be on the phone: ask the owner to check it before rerunning. A timed-out read-back may leave an `%TEMP%\apk-delivery-readback-*` folder; it is safe to delete. |
| 5 | A different file under that name on the phone (other size or SHA-256), in the master folder, or an orphan provenance sidecar | Tell the owner; they may delete the phone file, or you rerun with `-Suffix -2` (or similar). |
| 6 | Config missing or invalid, package or signing certificate mismatch | Fix the local config from the signing guide it names; never deliver a mismatched signature. |
| 7 | No APK bound to the commit, several different master copies, or a malformed sidecar | Pass `-Apk` for an APK made from this commit, or get consent and use `-Build`; a broken sidecar is the owner's to fix. |
| 8 | Invalid parameter combination (`-Build -Apk`, `-Pull -Commit`, non-hex `-Commit`, bad `-Suffix`) | Fix the command. |

## Local configuration

`$env:APK_DELIVERY_CONFIG`, else `~\.apk-delivery\config.json`. Start from
[`reference/config.example.json`](reference/config.example.json). `repos` is keyed by the
origin repository name (for example `md-reader-android`). Required per repo: `app`
(file-name prefix) and `certSha256` (64 hex digits, colons allowed: the release
certificate's SHA-256 from `apksigner verify --print-certs` on a known-good release).
Optional: `package`, `module` (default `app`), `defaultBranch` (default: `origin/HEAD`,
else `main`), `releaseDir` (default `D:\Copilot\<repo>\release`), `signingGuide`, and for
signing an unsigned build `keystore`, `keyAlias`, `ksPassEnv`, `keyPassEnv`. `sdkDir`
(top level) locates `build-tools`; otherwise `ANDROID_HOME`, `ANDROID_SDK_ROOT` or
`%LOCALAPPDATA%\Android\Sdk`. `device` holds `name`, `vendorId`, `productId`, and
`storage`/`folder` (defaults `Internal storage`, `Download`; edit them if the phone shows
localized names). The script writes only `device` (after `-Device`). `-CopyTimeoutSec`
(default 180) bounds the copy and, separately, the read-back, so a run can wait up to
twice that.

## What the script enforces

Each line names the test in `reference/Deliver-Apk.Tests.ps1` that exercises it.

- Freshness: `git fetch origin`, clean worktree including untracked files, `HEAD` equal
  to `origin/<default>` or a hex `-Commit` (report `target: explicit`) — *dirty…,
  stale…, refusal does not move HEAD, -Commit HEAD is refused*. `-NoFetch` checks only
  the last fetched state and reports `fetched: false`.
- `-Pull` is fast-forward only, on the default branch or a detached HEAD; a dry run
  does not move HEAD — *-Pull fast-forwards…, refuses a non-default branch, refuses…
  local commits, -DryRun -Pull reports…*.
- An existing APK is bound to the commit by its `<apk>.provenance.json` sidecar if one
  exists, else by `-<sha7>` in its name — *not bound / sidecar binds / sidecar naming
  another commit wins*. This is a naming contract, not proof of what Gradle compiled;
  build with `-Build` when in doubt.
- `-Build` takes the APK named in Gradle's `output-metadata.json` (else the single APK),
  whether or not Gradle rewrote it — *a rerun with -Build accepts an UP-TO-DATE output*
  (fake `gradlew.bat`). Gradle output goes to stderr.
- Name `<app>-<versionName>-<sha7>[<Suffix>].apk`, versionName read from the APK
  (`aapt2 dump badging`) — *name is…, suffix…, versionName with a space…, versionName
  is not taken from platformBuildVersionName* (real aapt2 36 output).
- Package must match; every signing certificate must equal `certSha256` — *different
  signing certificate / extra signer / different package is refused*.
- Master copy: created (never overwriting the APK or an existing sidecar) with a
  provenance sidecar; an identical file is reused; a different one is refused; a copy
  made with a suffix is found later; a malformed sidecar is exit 7 — *differing master
  copy…, orphan sidecar…, master copy… only with a suffix is found, several different
  master copies…, malformed sidecar…*.
- Config: missing file, missing repo entry or placeholder digest is exit 6 — *missing
  config…, empty repos…, placeholder certSha256…*.
- Device: chosen by saved exact name, else by saved USB VID/PID if exactly one matches;
  never by the shell's `Type` column, because a phone may appear under a computer-like
  MTP name and be invisible to adb — *Device selection*.
- Phone: a name present with or without `.apk` but another reported size is exit 5 and
  left untouched (no reported size: the read-back decides). Otherwise the phone file
  (existing or just copied) is read back into a temp folder and its SHA-256 must equal
  the master's: an existing match is `already-present` (also under `-DryRun`), an
  existing mismatch exit 5, an unreadable file or a fresh copy that differs exit 4 —
  *a different-size file…, same file… verified by read-back, cannot be read back…, no
  size…, same name and size but different content…, a copy whose read-back differs…,
  listing without extensions…*.

Not covered by the tests (they replace these functions): Windows Shell COM
(`CopyHere` flags 1028, never "yes to all"; waiting for a stable full size; the
read-back copy into `%TEMP%`), `aapt2`/`apksigner` invocation, real Gradle and signing
an unsigned build. The COM size polling, `aapt2` and `apksigner` paths were exercised
once, before the review fixes, on the owner's phone (see `SL-041` in the journal); the
MTP read-back of an existing file was exercised on that phone with the final script
(`SL-046`). `-Build` and signing an unsigned build have not been run for real. The phone listing shows
names without `.apk`.

## Report and feedback

Report: verified results (the JSON fields), deviations from the default route with
reasons, and for each discrepancy *observed → expected → proposed change* with an
anchor (exit code, message, file). Leave feedback for this skill in the decision
journal named in the `stop-cran/ai-knowledge` README (`skill-lessons.md`); the owner
decides on proposals. Facts about one phone or one checkout belong in the local config
or a run note, not in this skill.
