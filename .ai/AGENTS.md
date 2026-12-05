# Agent Guidelines (AGENTS.md)

This document outlines the mandatory rules and workflow for all AI agents working within this repository. Adherence to these guidelines is required for task completion and code quality.

## 📜 Code Development Standards
Agents must adhere to standard best practices for the languages and configuration formats used in this image repository:

- **Bash:** Shell code must run on the Bash shipped by the supported Bazzite base (Bash 5.2 or newer). Every script starts with an explicit shebang (`#!/bin/bash`, matching the image-owned scripts and build helpers in this repository) and uses `set -euo pipefail` (the Containerfile build step already runs with `set -ouex pipefail`). Quote expansions, validate inputs, handle exit codes correctly, and keep operations idempotent: builds run against a moving base image, so an already-absent package or file must not fail the build. Use `rpm -q`/`command -v` guards before removals, prefer `dnf5` for package transactions, and never invoke interactive tools. Run `bash -n` while editing and `just lint` (shellcheck) / `just format` (shfmt) before finishing; do not introduce new shellcheck findings.
- **Python:** The image's Python helpers under `system_files/usr/libexec/gregos/` are **stdlib-only** and run directly against the base image's `python3`; do not add pip dependencies. Follow PEP 8, use type hints on new or substantially changed code, and keep scripts compatible with the Python 3 version shipped by Bazzite stable. Validate with `python3 -m py_compile <file>` and, where behavior is non-trivial, a temporary harness (see Testing Requirement).
- **Nix:** The shipped Home Manager templates (`system_files/usr/share/gregos/home-manager/`) and `/etc/nix/nix.custom.conf` are part of the image contract. Keep `flake.nix` on `nixpkgs-unstable` and the Home Manager ref recorded in `ref`, keep `targets.genericLinux.gpu` disabled, and never add host-wide loader variables there. New modules should follow the existing `lib.getExe`/`pkgs.writeShellApplication` style and must not assume NixOS hosts beyond the `/run/opengl-driver` contract.
- **KDL/TOML/systemd units:** Configuration is code. Validate niri KDL with `niri validate -c <file>` (the build already validates `/etc/niri/config.kdl` and `/usr/share/niri/defaults/config.kdl`), bootc kargs through `bootc container lint` and the build's own assertions, and units where practical with `systemd-analyze verify`. Keep the comments that explain *why* a setting exists; the image relies on them to survive base-image churn.

## 🧱 Image Layering & Change Placement
**Every change must live in the layer that owns it.**
- **`build_files/build.sh` owns the image build.** Package installs/removals, desktop cleanup, release downloads, `system_files` application, variant-specific configuration, and every build-time assertion belong there. Do not add package or configuration `RUN` steps directly to `Containerfile`; they would bypass the ordering, SELinux and drift checks in `build.sh`.
- **`system_files/` owns image-owned runtime files.** Its tree mirrors `/` and is applied with `cp -avf /ctx/system_files/. /` after the desktop and removal RPM transactions, so files there win over package defaults. Put systemd units and drop-ins, tmpfiles.d, sysusers.d, udev rules, bootc kargs, environment.d, sysctl and static helpers there.
- **`dotfiles/` owns desktop defaults.** Niri, Noctalia and GnuPG defaults are staged by `build.sh` into `/etc/niri`, `/usr/share/gregos/` and `/etc/skel`; edit the source files in `dotfiles/`, not the generated copies. Existing user files are seeded install-if-missing and must never be overwritten.
- **Persistent runtime state belongs under `/var`.** The deployment root is immutable; use `tmpfiles.d` to recreate directories and `system_files` only for files that should exist in the image. Never bake a populated Nix store, snap state, Flatpak app or user home into the image.
- **Keep the variant wiring in sync.** `BASE_IMAGE` and `IMAGE_VARIANT` flow from `.github/workflows/build.yml` through the `Justfile`/`Containerfile` into `build.sh`. A new variant must be added to all of them (and to `disk_config`/README where relevant); `IMAGE_VARIANT` must remain one of `standard`, `nvidia`, `nvidia-open`, `nova`.
- **Fetched assets are resolved by release, not by version.** LinuxToys and `niri-resume` come from their latest GitHub releases through `build_files/ghcurl` (the `GITHUB_TOKEN` build secret raises the API limit; anonymous local builds still work). Any new fetched asset needs a URL-resolution failure check and a post-install assertion that the expected file landed.

## 🛡️ Runtime Invariants
**These contracts are load-bearing; do not break them.**
- **Nix graphics are exposed only at the NixOS paths.** `build_files/nix-host-graphics.sh` builds `/usr/lib/gregos/nix-graphics` and `nix-graphics-32`, including the `lib/gbm/dri_gbm.so` backend that Nix's `libgbm` loads; `gregos-nix-graphics.service` bind-mounts them at `/run/opengl-driver` and `/run/opengl-driver-32`. Never export `LD_LIBRARY_PATH`, `LIBGL_DRIVERS_PATH`, `VK_DRIVER_FILES`, `VK_ICD_FILENAMES`, `__EGL_VENDOR_LIBRARY_FILENAMES`, `__GLX_VENDOR_LIBRARY_NAME` or similar system-wide: host applications must keep using the host stack, and Nix binaries find the bundle through their baked RUNPATH.
- **`/nix` is a mount point, never an image directory.** The persistent store lives at `/var/home/nix`; `nix.mount` binds it at `/nix`, and `gregos-nix-store.service` runs `nix-store --init`. Do not write store content beneath the image's `/nix`, and keep `nix-daemon.socket` masked because Fedora's socket unit cannot create its socket inside the SELinux-confined store.
- **The login screen goes through the render wrapper.** greetd runs `/usr/libexec/gregos/noctalia-greeter-render`, which retries with the software `pixman` renderer; never point greetd directly at `noctalia-greeter-session`. The wrapper is what prevents a blank login screen when the GPU renderer cannot initialize.
- **Session-ending actions save through `niri-resume`.** Log out, reboot, shut down, `Mod+Shift+E`, `Ctrl+Alt+Delete` and the power button run `niri-resume save-*` with a plain `||` fallback. Keep both the save command and the fallback; a failed save must still end the session.
- **Input is XKB-only.** gregOS ships no input-method daemon and no iBus/Fcitx packages. `GTK_IM_MODULE=simple` and `QT_IM_MODULE=compose` must stay in niri's `environment`, `/usr/lib/environment.d/10-gregos-im.conf`, and `/etc/flatpak/overrides/global`. Do not reintroduce an IME daemon or `XMODIFIERS`.
- **The GNOME Keyring is PAM-owned.** The packaged `gnome-keyring` user units stay disabled; `pam_gnome_keyring` starts the daemon during the greetd PAM session, and D-Bus activation discovers it through `GNOME_KEYRING_CONTROL`. Keep `gnome-keyring`, `gnome-keyring-pam`, `gcr3`, the D-Bus service files and the greetd PAM hooks intact.
- **Fingerprint never reaches the initial login stack.** `authselect` keeps `with-fingerprint` enabled so `system-auth` (sudo and polkit) can use `pam_fprintd`; greetd and `login` are generated password-only overrides of `password-auth`, because PAM serializes modules and a fingerprint login would leave the keyring locked. Noctalia drives fprintd directly for its lock screen.
- **Removed stacks stay removed.** The image intentionally has no preinstalled game launchers/compatibility tools, no KDE Plasma/GNOME desktop, no Bazaar, no Bold Brew, no iBus, no zram-generator and no Btrfs snapshot management stack. Every removal in `build.sh` must keep a matching assertion so base-image drift cannot silently restore it.
- **`gregos-nova` stays fully open.** It must never contain proprietary NVIDIA packages or `libnvidia-*` libraries in either graphics bundle, and it must keep `nouveau.config=NvGspRm=1`. The proprietary NVIDIA variants must keep `libcuda`, `libGLX_nvidia`, `libEGL_nvidia`, the EGL vendor descriptor and the Vulkan ICD in both bundles.
- **User configuration is sacred.** Seed only missing files, migrate only untouched old defaults, and let `~/.config` and `~/.local/state` win. Never overwrite an existing user config from a build or boot service.

## 🧪 Testing Requirement
**All changes must be accompanied by temporary test harnesses.**
1.  Before considering a task complete, the change must pass associated tests.
2.  These temporary test harnesses can be discarded once all tests have successfully passed and verified the task completion and absence of regressions.
3.  Do not submit code without demonstrable proof of correctness via tests.

## 🚫 Workflow Policy
**Agents must never commit or push code themselves.**
- All changes must remain **uncommitted** in the working directory.
- Agents should stage changes (e.g., `git add .`) but *not* commit them.
- The agent's role is to prepare the changes; human review is required for committing and pushing.

## 🚫 Repository Information Upkeep
**The [ARCHITECTURE.md](ARCHITECTURE.md) file must always be kept up-to-date.**
- Any sufficiently relevant changes must be reflected in the file.

## 🗺️ Documentation
For a detailed map of modules, functions, and application structure, please refer to [ARCHITECTURE.md](ARCHITECTURE.md).
