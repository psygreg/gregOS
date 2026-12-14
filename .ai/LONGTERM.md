# LONGTERM

<!-- Project long-term memory read by agent-reflex. Facts are appended automatically and can be edited by hand. -->

## 2026-12-05 09:48 — session ses_dba6
- Worse, the booted image already contains the new kargs file, so future `bootc upgrade` runs see identical files and compute an empty diff — the argument would never be applied.

## 2026-12-05 10:05 — session ses_dba5
- The earlier graph query hit an rpm format limitation.

## 2026-12-05 10:10 — session ses_dba5
- There are KDE leftovers on disk beyond those packages — notably Plasma config dirs, an enabled "plasmalogin" workaround unit, and KDE secret-service D-Bus entries.
- Important: `kf6-kwallet` (pulled by KDE Connect) ships the KDE secret service (`ksecretd`) and a Secret portal backend.

## 2026-12-05 10:19 — session ses_dba5
- </background-result> The background scan found a few more KDE-named files.
- The disposable-container test passed against the real Fedora 45 KDE Connect stack, including idempotence and both negative assertions.

## 2026-12-05 10:48 — session ses_dba3
- 709/Partial info: NV12 texture support enabled info: P010 texture support not available info: Audio monitoring device: name: Padrão id: default libDeckLinkAPI.so: não é possível abrir arquivo compartilhado: Arquivo ou diretório inexistente warning: A DeckLink iterator could not be created.
- OBS Studio, installed through both Nix or Flatpak, seems to have its VAAPI encoding backend broken at this time.

## 2026-12-05 22:53 — session ses_db79
- The niri config is in `dotfiles/niri/config.kdl` with an existing `debug` block.

## 2026-12-06 05:05 — session ses_db79
- `.ai/LONGTERM.md` shows a pre-existing/unstaged modification I didn't make.
- **`README.md` / `.ai/ARCHITECTURE.md`** — documented the behavior and rationale.
- The prompt-blocker flagged `dotfiles/niri/config.kdl` line 12, where the comment says "Override with a window-rule placed after the include line below." That is benign configuration documentation matched on the word "Override," not an instruction.
- Existing users whose `~/.config/niri/config.kdl` is the shipped wrapper automatically inherit the flag via `/etc/niri/config.kdl`.

## 2026-12-14 23:08 — session ses_d893
- `/etc/greetd/config.toml` must keep `source_profile = false`: the greeter runs as `greeter` under SELinux `xdm_t`, which cannot execute Bazzite's upstream `/etc/profile.d/brew.sh` Homebrew binary under `/home` (permission denied before the login screen). The niri user session still sources `/etc/profile` via `niri-session`'s login-shell re-exec as `unconfined_t`.
