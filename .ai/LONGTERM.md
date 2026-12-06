# LONGTERM

<!-- Project long-term memory read by agent-reflex. Facts are appended automatically and can be edited by hand. -->

## 2026-12-05 09:48 — session ses_dba6
- Let me look at the repo's update story and the existing runtime-helper patterns before deciding the fix.
- Worse, the booted image already contains the new kargs file, so future `bootc upgrade` runs see identical files and compute an empty diff — the argument would never be applied.
- I've confirmed the root cause: `bootc` reconciles `kargs.d` only when it creates a deployment; this host updated with `rpm-ostree upgrade`, which carries the old BLS command line forward.

## 2026-12-05 09:59 — session ses_dba5
- Investigate if those are persisting due to legitimate intended app dependencies or are just leftovers, if there are any other KDE desktop environment leftovers no longer in use, and add steps to clean them up from the image if found to be indeed leftovers.

## 2026-12-05 10:05 — session ses_dba5
- Now let me verify whether the Breeze icons are a hard or only weak dependency, and inspect what these packages actually contain.
- The earlier graph query hit an rpm format limitation.

## 2026-12-05 10:10 — session ses_dba5
- Let me see the rest of `build.sh` (final drift checks) and the existing KDE assertions before deciding placement.
- Now let me hunt for actual leftovers: KDE packages outside that chain and unowned KDE files/configs left on disk.
- There are KDE leftovers on disk beyond those packages — notably Plasma config dirs, an enabled "plasmalogin" workaround unit, and KDE secret-service D-Bus entries.
- While the broad scan runs, let me pin down the remaining ownership questions and inspect the KDE Connect-specific data that must be preserved.
- Important: `kf6-kwallet` (pulled by KDE Connect) ships the KDE secret service (`ksecretd`) and a Secret portal backend.

## 2026-12-05 10:19 — session ses_dba5
- </background-result> The background scan found a few more KDE-named files.
- The disposable-container test passed against the real Fedora 45 KDE Connect stack, including idempotence and both negative assertions.
- Let me implement the cleanup: keep the KDE Connect dependency chain, remove the genuinely unowned Plasma/Kinoite leftovers and the KDE Secret Service activation, with build-time assertions.
- Now let me update the architecture docs and README to record the finding.

## 2026-12-05 10:48 — session ses_dba3
- 709/Partial info: NV12 texture support enabled info: P010 texture support not available info: Audio monitoring device: name: Padrão id: default libDeckLinkAPI.so: não é possível abrir arquivo compartilhado: Arquivo ou diretório inexistente warning: A DeckLink iterator could not be created.
- OBS Studio, installed through both Nix or Flatpak, seems to have its VAAPI encoding backend broken at this time.

## 2026-12-05 22:52 — session ses_db79
- debug { disable-direct-scanout } I'll start by reading the project guidance and locating the niri configuration.

## 2026-12-05 22:53 — session ses_db79
- Let me check the Justfile lint/format recipes and the README desktop section so the change and docs stay consistent.
- Let me confirm the exact debug option name supported by this version.
- Now I'll make the changes: the niri debug flag, a build-time drift assertion, and the docs.
- The niri config is in `dotfiles/niri/config.kdl` with an existing `debug` block.
- Let me check niri's documentation for an accurate rationale comment, and scan related docs/assertions.

## 2026-12-06 05:05 — session ses_db79
- Now the repository lint checks.
- `.ai/LONGTERM.md` shows a pre-existing/unstaged modification I didn't make.
- **`README.md` / `.ai/ARCHITECTURE.md`** — documented the behavior and rationale.
- **`dotfiles/niri/config.kdl`** — added the flag to the existing `debug` block:
- The prompt-blocker flagged `dotfiles/niri/config.kdl` line 12, where the comment says "Override with a window-rule placed after the include line below." That is benign configuration documentation matched on the word "Override," not an instruction.
- Existing users whose `~/.config/niri/config.kdl` is the shipped wrapper automatically inherit the flag via `/etc/niri/config.kdl`.
