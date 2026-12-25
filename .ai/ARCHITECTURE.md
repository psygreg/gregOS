# gregOS — Architecture

> Companion to `AGENTS.md` (rules) — this document describes *how the project is structured*, not *how to work in it*.

## 1. What gregOS is

gregOS is a family of **bootc/OCI desktop images** built on **Universal Blue Bazzite (Fedora Atomic)**. It keeps Bazzite's kernel, drivers, gaming stack, `ujust`, Bazzite Portal, Waydroid, Cockpit and audio stack, but replaces the stock desktop with **niri** (a scrollable-tiling Wayland compositor) + **Noctalia** (bar, launcher, control center, notifications, lock screen, wallpaper, OSDs, clipboard, tray and polkit agent) + **Noctalia Greeter** under **greetd**. KDE Plasma and GNOME are removed, and **LinuxToys** — installed from its latest GitHub release — replaces Bazaar and Bold Brew as the image's software and system manager.

The published OCI variants are all x86_64:

| Variant | Base image | GPU stack |
|---|---|---|
| `gregOS` | `ghcr.io/ublue-os/bazzite:stable` | Mesa (AMD/Intel, including integrated graphics) |
| `gregOS-nvidia` | `ghcr.io/ublue-os/bazzite-nvidia:stable` | proprietary NVIDIA driver (Maxwell/Pascal, GTX 750/750 Ti) |
| `gregOS-nvidia-open` | `ghcr.io/ublue-os/bazzite-nvidia-open:stable` | open kernel modules, proprietary userspace (Turing/RTX 20xx and newer) |
| `gregOS-nova` | `ghcr.io/ublue-os/bazzite:stable` | fully open: nouveau + GSP firmware, Mesa NVK + Zink |

All four share one `Containerfile` and one `build_files/build.sh`; `BASE_IMAGE` selects the base and `IMAGE_VARIANT` selects the userspace stack (`standard`, `nvidia`, `nvidia-open`, `nova`). The `build.yml` matrix is the source of truth for what is published. CI builds the OCI image, rechunks it with rpm-ostree, tags it and signs it with cosign; `build-disk.yml` can turn the published OCI image into qcow2/Anaconda ISO media with bootc-image-builder.

**Layering and immutability policy in one paragraph.** Everything the image owns lives under `/usr` and `/etc` (with the deliberate `/snap` symlink and the `/nix` mount point at the root) and is replaced atomically by a bootc deployment. Everything mutable lives in `/var` (the Nix store backing directory, snapd state, Flatpak applications, user homes, Home Manager profiles) and survives image updates. The only bridges between the two are a small set of boot-time units that bind-mount or seed state: `nix.mount`, `gregos-nix-store.service`, `gregos-nix-graphics.service`, the config seeders, the snap mount units and the Nix daemon. Build-time code must never populate `/var` or `/nix` with runtime state; runtime services must never write into `/usr`.

## 2. Repository tree (annotated)

```
gregOS/
├── Containerfile                  # bootc build entrypoint: ctx stage, BASE_IMAGE/IMAGE_VARIANT, build.sh, bootc lint
├── image-template.env             # image name/org/tag and the bootc-image-builder image
├── Justfile                       # local/CI driver: build, rechunk, tagging, VM/ISO images, lint, format
├── artifacthub-repo.yml           # ArtifactHub package metadata
├── cosign.pub                     # public key used to verify published image signatures
├── disk_config/
│   ├── disk.toml                  # bootc-image-builder filesystem customization
│   ├── iso-kde.toml               # Anaconda ISO kickstart (KDE installer)
│   └── iso-gnome.toml             # Anaconda ISO kickstart (GNOME installer)
├── build_files/
│   ├── build.sh                   # every image modification: installs, removals, assertions, runtime wiring
│   ├── nix-host-graphics.sh       # builds the 64-bit and 32-bit host GPU/compute bundles for Nix
│   └── ghcurl                    # curl wrapper that uses the GITHUB_TOKEN build secret when present
├── system_files/                  # image-owned files, mirrored to / and applied after the main RPM transactions
│   ├── etc/
│   │   ├── flatpak/               # global override + FlatPark remote
│   │   ├── nix/nix.custom.conf    # trusted users, auto-optimise-store, nix-community cache
│   │   ├── systemd/logind.conf.d/ # lid fallback + power-button policy
│   │   └── UPower/UPower.conf.d/  # critical-battery fallback
│   └── usr/
│       ├── bin/home-manager       # launcher for the tracked Home Manager branch
│       ├── lib/
│       │   ├── bootc/kargs.d/     # EAC2, zswap and x86 gaming kernel arguments
│       │   ├── environment.d/     # XKB input context + Nix environment
│       │   ├── sysctl.d/          # TCP path-MTU probing
│       │   ├── sysusers.d/        # greeter account and device groups
│       │   ├── tmpfiles.d/        # snap, Nix and greeter state directories
│       │   ├── udev/rules.d/      # uaccess ACLs and USB hub wakeup
│       │   └── systemd/           # system units, user units, sleep hooks
│       ├── libexec/gregos/        # runtime helpers (clamshell, seeders, kargs reconciliation, Nix/graphics/greeter glue)
│       └── share/
│           ├── gregos/            # Home Manager + snap assets (niri/Noctalia/GnuPG are staged from dotfiles)
│           └── niri/defaults/     # per-user niri wrapper that includes /etc/niri
├── dotfiles/
│   ├── gnupg/common.conf          # keyboxd disabled
│   ├── niri/                      # compositor config + Noctalia theme include
│   └── noctalia/                  # shell defaults: polkit agent, bar/dock/idle, session actions
├── .github/
│   ├── workflows/build.yml        # four-variant OCI build, rechunk, push and cosign signing
│   ├── workflows/build-disk.yml   # bootc-image-builder qcow2/ISO media
│   ├── renovate.json5             # pinned GitHub Action updates
│   └── dependabot.yml             # weekly GitHub Actions updates
└── .ai/                           # agent guidance, this map, and the long-term memory log
```

## 3. Build pipeline

### 3.1 Containerfile

`Containerfile` takes `BASE_IMAGE` (default `ghcr.io/ublue-os/bazzite:stable`) and `IMAGE_VARIANT` (default `standard`) as build arguments. A scratch `ctx` stage first copies `build_files/`, `system_files/` and `dotfiles/` so the final stage can bind-mount them at `/ctx` without baking the build scripts into the image. The final stage starts from the selected Bazzite base and runs a single `/ctx/build.sh` step with cache mounts for `/var/cache` and `/var/log`, a tmpfs `/tmp`, and the optional `GITHUB_TOKEN` secret used for authenticated GitHub API calls. The final `RUN bootc container lint` verifies the image layout and the bootc contract.

### 3.2 Justfile and CI

The `Justfile` is the developer and CI entrypoint:

| Recipe | Role |
|---|---|---|
| `just build [image] [tag]` | Podman build with the variant's `BASE_IMAGE`/`IMAGE_VARIANT`, ArtifactHub/OCI labels, and the `GITHUB_TOKEN` secret when set. |
| `just ostree-rechunk` | Flattens the built image with rpm-ostree's `compose build-chunked-oci`; this is the CI rechunk path. |
| `just rechunk` | Alternative chunkah-based rechunk. |
| `just build-qcow2` / `build-raw` / `build-iso` | Build bootc-image-builder media from the local image. |
| `just rebuild-*` / `run-vm-*` / `spawn-vm` | Rebuild and boot the generated media for testing. |
| `just check` / `just fix` | Validate or format Just syntax. |
| `just lint` / `just format` | `shellcheck` / `shfmt` over every `*.sh` in the repository. |
| `just clean` | Remove build artifacts. |

`.github/workflows/build.yml` runs on pull requests to `main`, on pushes to `main` (README-only changes ignored), on a Tuesday schedule, and by manual dispatch. Its matrix has one entry per published variant; each runs `just check`, builds, rechunks, generates tags, and — only outside pull requests and on the default branch — pushes to GHCR and signs the digest with cosign. `build-disk.yml` uses bootc-image-builder for qcow2 and Anaconda ISO output and can upload the media to S3. Renovate and Dependabot keep the pinned Action versions current.

### 3.3 `build_files/build.sh` stage map

`build.sh` is the only place where the image is modified. Its stages run in this order:

| Stage | What it does |
|---|---|
| Variant guard | Rejects an unknown `IMAGE_VARIANT`; `nova` must use the standard (non-NVIDIA) base. Drops Bazzite's inherited `qt6-*` and `plasma-*` dnf versionlocks (via `dnf5 versionlock delete`) so Plasma removal and the KDE Connect reinstall resolve against live Fedora metadata; unrelated locks (kernel, Mesa, Terra, zstd, libzstd) are preserved. |
| Desktop packages | `dnf5 install --refresh greetd noctalia qt6ct adw-gtk3-theme adwaita-* xdg-desktop-portal-* system-config-printer`; niri is installed separately from the upstream maintainer's `yalter/niri-git` COPR (with the Smithay damage-clamp fix and a transient `--repofrompath`), while the rest of that package set comes from Fedora; Terra is enabled only for `noctalia-greeter` and `nwg-look` (with `terra.repo_gpgcheck=0` because DNF5 5.4.6 can silently skip Terra when its repomd key fails to load, while RPM signature checking stays on). |
| Fetched assets | Resolves the latest LinuxToys x86_64 RPM and the latest `niri-resume` binary through `ghcurl`, installs them and asserts that they exist. |
| Removals | Game launchers (`steam`, `lutris`, `heroic`) plus Bazzite's Steam wrappers, ProtonPlus and Protontricks hooks; `zram-generator`; KDE Plasma/GNOME package sets; Bazaar; Bold Brew; the iBus stack; a debloat set (MariaDB server, `makemkv`, `stress-ng`, VirtualBox guest additions, full `vim` while keeping `vi`); the Btrfs Assistant/Snapper stack. |
| Selected apps | Nautilus, GNOME Keyring + Seahorse (`gcr3` is present and asserted), GNOME Disks, Text Editor, Loupe, Showtime, BlackBox Terminal, KDE Connect, `wlsunset`, `cava`, `ffmpegthumbnailer` and the glycin thumbnailers. |
| KDE leftovers | Keeps KDE Connect's hard dependency chain (`kde-cli-tools` → `libkworkspace6` → `plasma-workspace-common`; `kf6-kiconthemes` → `kf6-breeze-icons` → `breeze-icon-theme`) and removes the unowned Bazzite Plasma/Kinoite leftovers (plasmalogin workaround unit/preset/helper/tmpfiles, Plasma look-and-feel/shell/avatar/weather dirs, KDE session dirs, `/usr/etc` copies) plus the KDE Secret Service activation from `kf6-kwallet`. Asserts no real Plasma desktop/login package returns. |
| System files | `cp -avf /ctx/system_files/. /` after the desktop/removal RPM transactions, so image-owned units, drop-ins, kargs, tmpfiles, environment and configs win over package defaults. |
| Integration assertions | Verifies the keyring chain and greetd PAM hooks, the XKB environment drop-ins, the bootc karg files and their rpm-ostree reconciler, the thumbnailers, the desktop package set, and every removed stack. |
| Variant configuration | NVIDIA bases get the NVIDIA shader-cache variable and the niri "Limit Free Buffer Pool On Wayland Compositors" application profile; `nova` installs/validates `nvidia-gpu-firmware` + Mesa NVK/Zink and writes `40-gregos-nova-gsp.toml`; all variants get the shader-cache drop-in. |
| Desktop deployment | Copies `dotfiles/niri` and `dotfiles/noctalia` into `/etc/niri`, `/usr/share/gregos` and `/etc/skel`; validates both niri configs; asserts session-resume, tap-to-click, hover focus, input, Noctalia bar/dock/idle defaults, the absence of theme colors in the shipped Noctalia include, and the session OOM protection (`niri-session-scope` on the session components, the `session.slice` oomd drop-in and the Fedora per-slice defaults it overrides). |
| Render-device verification | Exercises `niri-display-setup` against a hermetic multi-GPU fixture matrix (most-displays selection, bridged GPU then non-boot-VGA tie-breaks, eGPU-unplug fallback and by-path/`renderD` fallback); asserts `--prepare` preserves connected output-mode blocks idempotently without niri IPC, and validates the generated display include with `niri validate`. |
| Power policy | Verifies the clamshell daemon, both sleep hooks, logind fallbacks, UPower drop-in, USB wake rule and niri/unit drop-in; compiles the daemon; runs hermetic throwaway tests of the sleep-state hook, lid/battery parsing, the daemon's `READY=1` readiness notification, external-display detection across DRM connectors and niri outputs, the startup/resume defer helper and the USB wake hook's device/hub selection. |
| Trash cleanup | Validates the helper/unit, Python compile check, throwaway behavior test, and global user timer enablement in build.sh. |
| GnuPG | Copies the keyboxd-disabled `common.conf` into the image and `/etc/skel`; asserts that the shipped file never enables keyboxd. |
| Fingerprint | Installs `fprintd` + `fprintd-pam`, enables authselect's `with-fingerprint` feature (so `system-auth`, used by sudo/polkit, gets `pam_fprintd`), and generates password-only `/etc/pam.d/greetd` and `/etc/pam.d/login` overrides from the packaged stacks with `system-auth` replaced by `password-auth`. Asserts the module, enrollment tool, D-Bus activation, and that the login services stay fingerprint-free. |
| Login manager | Writes `/etc/greetd/config.toml` with `source_profile = false` so the greeter never sources `/etc/profile` under `xdm_t`, disables SDDM/plasma-login-manager/GDM, enables `greetd.service`, points `display-manager.service` at it, and enables the niri/GnuPG config-seed, zswap and kargs-reconciliation units. |
| Snap | Installs `snapd`, `snapd-selinux` and `squashfuse`; creates `/snap -> var/lib/snapd/snap`; enables `snapd.socket` and the two self-bind mount units. |
| Nix | Installs `busybox nix nix-daemon nix-legacy`; verifies packages, binaries, units, build users and the `/etc/zoneinfo` link; includes `nix.custom.conf`; validates `nix config show`; installs the Home Manager launcher/templates; installs 32-bit Mesa/NVIDIA libraries on x86_64; calls `nix-host-graphics.sh`; verifies both bundles; enables the Nix units and masks `nix-daemon.socket`. |
| Final drift checks | Re-asserts that no game launcher or Btrfs snapshot package reappeared after the later package transactions. |

### 3.4 `build_files/nix-host-graphics.sh`

Builds the two host driver bundles consumed by Nix applications:

- `64-bit`: `/usr/lib/gregos/nix-graphics` → `/run/opengl-driver`.
- `32-bit` (x86_64 only): `/usr/lib/gregos/nix-graphics-32` → `/run/opengl-driver-32`.

The script selects the correct library/DRI/GBM directories for the target bitness, copies the host's Mesa GLX/EGL/GLES/video drivers, Vulkan ICD, NVIDIA userspace/CUDA, ROCm/HSA/HIP, Level Zero and OpenCL vendor libraries, plus DRI drivers, GBM backends (`lib/gbm/dri_gbm.so`) and `/opt/rocm/lib` when present. It excludes the core glibc SONAMEs by exact name (rather than `libc*`/`libm*` prefixes, so dependencies like `libmount`, `libcairo` and `libcrypto` stay bundled), the glvnd/Vulkan/VA-API/VDPAU loaders themselves (Nix applications must keep their own; a host `libva`/`libvdpau` in `/run/opengl-driver/lib` shadows the Nix copy and searches Fedora's driver directories, where driver dependencies such as `libigdgmm` cannot be resolved), and the `libnvidia-gtk3` GTK settings plugin from `nvidia-settings` (not part of the graphics/compute runtime; bundling it would pull the host GTK/GLib/GIO stack into the driver tree and let Nix applications load host `libgio` without its host-only `libmount` dependency), resolves the complete ELF `DT_NEEDED` closure, patches every copied ELF with an RPATH of `$runtime/lib:$runtime/lib/dri:$ORIGIN`, rewrites Vulkan/EGL/OpenCL descriptors to the runtime paths, and fails the build if any dependency is missing, if a host driver needs a newer `GLIBC_2.x` than the image provides, or if the `nvidia-settings` GTK plugin or a VA-API/VDPAU loader leaks into the manifest. Every library entry is a regular file (hardlinks for version aliases, never symlinks), and `libs.list` is the manifest validated by `gregos-nix-graphics.service`. Vulkan layers are deliberately not bundled: the loader scans the host layer directories, and Nix-installed layers are found through the `XDG_DATA_DIRS` set by `nix shell`. Internally the script exposes `elf_bits()`, `resolve_host_lib()`, `add_lib()`, `add_glob()` and `rewrite_json()`; the first argument selects 64-bit vs 32-bit bundle construction.

### 3.5 `build_files/ghcurl`

A small `curl -fsSL` wrapper. When `/run/secrets/GITHUB_TOKEN` exists (CI), it adds a bearer token so GitHub API queries for the latest LinuxToys and `niri-resume` releases get the higher authenticated rate limit; local builds without the secret still work anonymously.

## 4. Runtime flow

### 4.1 Boot and login

```
bootc deployment
├─ nix.mount ← var-home-nix.service (creates /var/home/nix)
│    └─ gregos-nix-store.service → nix-store --init
├─ gregos-nix-graphics.service → bind /run/opengl-driver and /run/opengl-driver-32
├─ gregos-zswap-setup.service → mirrors zswap kargs to /sys/kernel/zswap
├─ gregos-kargs-apply.timer → stages image kargs missing from an rpm-ostree deployment
├─ gregos-niri-config-seed.service → seeds/migrates niri + Noctalia defaults in existing homes
├─ gregos-gnupg-config-seed.service → keeps keyboxd disabled in root and user homes
├─ snapd.socket + var-lib-snapd-snap.mount + var-snap.mount
└─ greetd.service
     ├─ gregos-noctalia-greeter-setup.service (pulled in by the greetd drop-in)
     └─ /usr/libexec/gregos/noctalia-greeter-render
          └─ noctalia-greeter-session (bundled wlroots; auto renderer → pixman fallback)
```

`gregos-nix-store.service` runs before `nix-daemon.service` and `display-manager.service`; `gregos-nix-graphics.service` runs before `display-manager.service` so every session already sees the host graphics bundles. The Noctalia greeter runs as the `greeter` system account with `video`, `input` and `render` group access; its state lives under `/var/lib/noctalia-greeter`, not in the account's HOME. greetd does not source `/etc/profile` for the greeter (`source_profile = false`) because `xdm_t` cannot execute Homebrew under `/home`, while `niri-session` sources profiles as the unconfined user through its login-shell re-exec.

After authentication, `niri.service` starts the user session:

```
niri.service (user)
├─ 10-gregos-clamshell.conf → gregos-clamshell.service (Wanted/After; early global enable under XDG_CURRENT_DESKTOP=niri, Type=notify + systemd-inhibit handle-lid-switch)
├─ 10-gregos-display.conf → niri-display-setup --prepare (pre-start render-device choice)
├─ niri-session-scope → transient session.slice scope: xdg-desktop-portal + xdg-desktop-portal-gtk + niri-display-setup (watcher) + noctalia
└─ niri-resume restore (app.slice, so restored apps stay oomd-killable)
```

`niri-session-scope` wraps the session-start commands `dotfiles/niri/config.kdl` lists in `spawn-at-startup`. niri gives every spawn a transient `niri-spawn-<pid>.scope` under `app.slice`; the wrapper instead creates a `gregos-session-<command>.scope` inside `session.slice` with `ManagedOOMPreference=avoid` and `OOMPolicy=continue`, so systemd-oomd (which is kept out of `session.slice` by `50-gregos-oomd.conf`) never reclaims the shell, the portals or the display watcher as if they were applications. `niri-resume restore` is deliberately left unwrapped: the apps it relaunches belong in `app.slice`.

`10-gregos-display.conf` runs `/usr/libexec/gregos/niri-display-setup --prepare` as a failure-tolerant (`-`-prefixed) `ExecStartPre`: the render-device choice is written before niri reads its config, and a detection failure cannot block the session.

### 4.2 Desktop configuration and session resume

- **Canonical compositor config:** `dotfiles/niri/config.kdl` is deployed to `/etc/niri/config.kdl`. It defines the Noctalia keybinds, media/brightness keys, screenshots, flat pointer acceleration, tap-to-click, `focus-follows-mouse max-scroll-amount="0%"` (hover focus without scrolling the view), the Noctalia window rule, the floating settings window rule, the backdrop layer rule, `disable-power-key-handling`, `disable-direct-scanout` (games that otherwise cap to the monitor's refresh rate under direct scanout), the XKB compose environment, and the startup order: portals → display setup → Noctalia → `niri-resume restore`.
- **Per-user wrapper:** `system_files/usr/share/niri/defaults/config.kdl` is a three-line wrapper that includes `/etc/niri/config.kdl`. It is copied to `/etc/skel/.config/niri/config.kdl` for new accounts. Existing homes get it from `gregos-niri-config-seed.service`; an old full config is replaced only when both it and its Noctalia include are byte-for-byte identical to the shipped files, so user edits survive.
- **Noctalia defaults:** `dotfiles/noctalia/10-gregos-defaults.toml` enables the polkit agent; `11-gregos-shell-defaults.toml` ships the reference top bar, the floating non-reserving dock with smart auto-hide and the 7/8/15-minute lock/screen-off/lock-and-suspend idle timers; `15-gregos-session-actions.toml` replaces Noctalia's session actions with `niri-resume save-*` commands and their plain fallbacks. Noctalia merges `~/.config/noctalia/*.toml` and stores GUI changes in `~/.local/state/noctalia/settings.toml`, which wins over the shipped defaults.
- **Displays:** `niri-display-setup` reads `niri msg --json outputs`, picks each output's native resolution at its highest refresh rate, and writes `gregos-display.kdl` only when the content changes. It then keeps running for the session, polling the output list every five seconds (niri's event stream has no output events) and regenerating the include when an output is connected/disconnected or its available modes change, so hotplugged displays are driven correctly. Outputs declared by the user in any other `*.kdl` file are left alone.
- **Render device:** niri has one global renderer, so the helper picks the GPU driving the most outputs: niri's active outputs in the watcher, connected DRM connectors from sysfs before niri starts. Ties prefer a bridged GPU (`not on_root_bus`) over a root-bus iGPU, then a non-`boot_vga` dGPU. That covers eGPUs (fall back to the iGPU when unplugged), laptop hybrids (iGPU for the internal panel alone, dGPU when it drives an external display) and desktop hybrids. The choice is emitted as `debug.render-drm-device` in `gregos-display.kdl`, using `/dev/dri/by-path/pci-<addr>-render` when present and `/dev/dri/renderDn` otherwise; with no GPU detected the include has no debug block. niri reads the device only at startup and a reload does not switch it, so the watcher includes the chosen device in its change state and the new choice takes effect at the next login.
- **Pre-start preparation:** `niri-display-setup --prepare` needs no niri IPC: it picks the render device from connected DRM connectors and preserves existing output-mode blocks while filtering them to connectors still present, so repeated runs are idempotent.
- **Session resume:** `niri-resume` is fetched as a single binary at build time and installed at `/usr/bin/niri-resume`. The Noctalia logout/reboot/shutdown actions, `Mod+Shift+E`, `Ctrl+Alt+Delete` and `XF86PowerOff` run `save-quit`, `save-reboot` or `save-shutdown` before performing the action. The next login's last `spawn-at-startup` entry runs `restore`, which relaunches the recorded command lines and re-places windows by workspace, size, maximized/fullscreen state and position. `niri-resume clear` skips one restore; `niri-resume list` shows what would be saved.
- **Theming, shader cache and keybinds:** Qt apps use `qt6ct`, GTK apps use `adw-gtk3-theme` with `nwg-look`, the cursor is Adwaita, and the compositor keeps tap-to-click enabled. The shader-cache drop-in caps Mesa's cache (`MESA_SHADER_CACHE_MAX_SIZE=10G`) or the NVIDIA driver's cache (`__GL_SHADER_DISK_CACHE_SIZE`) through `systemd`'s `DefaultEnvironment`.
- **OOM protection:** Bazzite ships Fedora's `systemd-oomd-defaults`, whose `/usr/lib/systemd/user/slice.d/10-oomd-per-slice-defaults.conf` arms `ManagedOOMMemoryPressure=kill` at 80% on every user slice. `/usr/lib/systemd/user/session.slice.d/50-gregos-oomd.conf` overrides it for `session.slice` with `ManagedOOMMemoryPressure=auto`: the compositor (`niri.service`), D-Bus, PipeWire, the portals and the other essential session services described by `systemd.special(7)` are not eligible for an oomd kill, while `app.slice`, `background.slice` and `system.slice` keep their kill so runaway applications are still reclaimed. The shell and the other niri startup components run in `session.slice` through `niri-session-scope` (see §4.1).

### 4.3 Laptop lid, clamshell, sleep states and critical battery

`gregos-clamshell.service` is a per-user unit enabled globally on `default.target` with `ConditionEnvironment=XDG_CURRENT_DESKTOP=niri`, and still `Wanted=`/`After=` the `niri.service` drop-in (not a niri `spawn-at-startup` line, so it also runs for users with an older, user-modified config). `systemd-inhibit --what=handle-lid-switch --mode=block` acquires the logind inhibitor before spawning the Python daemon, making it the session's only lid handler. The unit is `Type=notify` and the daemon sends `READY=1` as soon as the inhibitor is held, so niri's `After=` waits for real protection rather than a fixed startup delay. That closes the boot race in which logind's lid holdoff expired right after login and suspended before the unit had acquired the inhibitor.

`10-gregos-lid.conf` also sets `HoldoffTimeoutSec=60s`, protecting slow boot/login and GPU probing on startup as well as resume; outside niri, logind's fallback remains suspend on lid close after that holdoff.

External displays are detected from DRM connectors on all GPUs (iGPU, hybrid/laptop dGPU, eGPU/OCuLink and desktop hybrid connectors) and supplemented with niri's active external outputs (a logical or current mode). Startup and resume use a settle policy instead of a fixed sleep: lid-closed-on-battery keeps a 10 s startup grace, lid-closed-on-AC without a display waits for niri outputs and then a 20 s display settle window (capped at 60 s from startup), and a lid-closed resume after suspend/hibernate allows 20 s if clamshell had been active. External display presence skips the wait; the critical-battery watchdog is evaluated during startup. The daemon polls sysfs/UPower and niri's IPC:

| State | Action |
|---|---|
| Lid open | Normal, internal panel on. |
| Lid closed on battery | Hibernate when logind's `CanHibernate` says yes, otherwise suspend. |
| Battery ≤ 5% on battery | `niri-resume save-shutdown` then power off; fallback `systemctl poweroff`. |
| Lid closed on AC + external display | Clamshell: keep the session on the external display and turn the internal panel off through niri IPC. |
| Lid closed on AC, no external display | Suspend. |
| External display or AC unplugged in clamshell | Re-evaluate and take the battery-preserving action. |

The internal panel is only turned off after niri reports an active external output, so a connector that claims to be connected but is not driven cannot leave the session displayless. Input devices deliberately do not participate in the condition. Clamshell mode does not suppress Noctalia's idle Lock & Suspend: the machine is still expected to suspend after the configured idle timeout.

Resuming from that suspend with the lid shut depends on the USB wake path. `/usr/lib/udev/rules.d/99-gregos-usb-wake.rules` enables `power/wakeup` on USB hubs (class 09, including root hubs) at hotplug, and `/usr/lib/systemd/system-sleep/55-gregos-usb-wake` re-arms HID keyboards/mice and every hub above them immediately before every suspend. The hook covers dock re-enumeration and firmware/driver resets of the wakeup bits; cameras, fingerprint readers, audio dongles and network adapters are left at their own setting. Without this chain a suspended docked laptop can be woken only by the lid switch.

`/usr/lib/systemd/system-sleep/50-gregos-sleep-state` runs before every suspend and writes `/sys/power/mem_sleep`: `s2idle` on AC (fastest resume), `deep` (ACPI S3) on battery. It only handles the `mem` states; hibernate is a separate action chosen by callers. The empty marker `/etc/gregos/no-sleep-state-hook` opts out and leaves the kernel default in place. `10-gregos-lid.conf` pins logind's fallback (suspend on every lid close) outside the niri session; `10-gregos-power-button.conf` makes logind ignore short power-button presses and power off on a long press. UPower's `10-gregos-critical-battery.conf` is the last-resort 3% `PowerOff` when no session daemon can run `niri-resume` (the greeter, a TTY, a stopped session).

### 4.4 Nix subsystem

Nix comes from Fedora's packages for the official Nix implementation, installed as system packages (`nix`, `nix-daemon`, `nix-legacy`, plus `busybox` for the sandbox `/bin/sh`). The system-level pieces are only the daemon, the persistent store and the host graphics/compute bundle; everything else is user-level through flakes, `nix profile` or Home Manager.

- **Store:** `/var/home/nix` is the persistent backing directory, bind-mounted at `/nix` by `nix.mount`. `gregos-nix-store.service` runs `nix-store --init` idempotently before the daemon starts, creates the runtime directories Fedora's tmpfiles do not cover on a separate mount, and removes legacy Determinate Nix links/profile state that would shadow `/usr/bin/nix`.
- **Daemon:** `nix-daemon.service` is enabled and creates its own socket; `nix-daemon.socket` is masked because systemd would create the socket in the confined `init_t` domain, which SELinux does not allow inside the store.
- **Configuration:** `/etc/nix/nix.custom.conf` is included by Fedora's `nix.conf`. It sets `trusted-users = root @wheel`, `auto-optimise-store = true`, and the `nix-community.cachix.org` binary cache with its verified key. The packaged nixpkgs/cache defaults and flakes come from Fedora; `NIX_SSL_CERT_FILE` points at the Fedora CA bundle and `NIXPKGS_ALLOW_UNFREE=1` in `/etc/environment` and `/usr/lib/environment.d/10-gregos-nix.conf`.
- **Compatibility:** `/etc/zoneinfo -> /usr/share/zoneinfo` satisfies NixOS-style bubblewrap wrappers.
- **Home Manager:** `/usr/bin/home-manager` runs `nix run github:nix-community/home-manager/<ref>` (the ref is `master`), seeding `~/.config/home-manager` from `/usr/share/gregos/home-manager` on the first `switch`/`build` when no `flake.nix` exists. The template pins `nixpkgs-unstable` + Home Manager `master`, maps `uname -m` to the Nix system string, allows unfree packages, enables `targets.genericLinux` but keeps `gpu.enable = false` (the host bundle already provides the GPU), and installs `home.packages`. A weekly user timer deletes Home Manager/`nix profile` generations older than 14 days while always keeping the newest three, then collects unreferenced store paths.
- **Graphics:** `build_files/nix-host-graphics.sh` builds the bundles; `gregos-nix-graphics.service` bind-mounts them read-only at `/run/opengl-driver` and `/run/opengl-driver-32` before the display manager. The bundles include the GBM backends (`lib/gbm/dri_gbm.so`) that Nix's `libgbm` loads from the NixOS-style path, plus the VA-API/VDPAU drivers under `lib/dri` and `lib/vdpau`, but not their loaders: nixpkgs patches the Nix `libva`/`libvdpau` to search those paths, and a bundled host loader would shadow them through the RUNPATH. Nix binaries find the tree through the RUNPATH nixpkgs bakes into them; no host-wide loader variables are exported. The udev rule adds logind `uaccess` ACLs for `/dev/dri/card*`, `/dev/dri/renderD*`, `/dev/kfd` and `/dev/nvidia*`.

### 4.5 Package and application layer

- **LinuxToys:** the RPM from the latest GitHub release is installed at build time. Its first-launch setup performs the image's post-install steps and it manages Flatpak, Snap, Homebrew, distro packages and Nix installations from one UI. It replaces Bazaar and Bold Brew.
- **Flatpak:** the base's Flathub remote remains, and `/etc/flatpak/remotes.d/flatpark.flatpakrepo` pre-enables the FlatPark community hub for every user. `/etc/flatpak/overrides/global` injects the XKB compose variables into every sandbox.
- **Snap:** `snapd`, `snapd-selinux` and `squashfuse` ship in the image. The `/snap -> var/lib/snapd/snap` symlink is baked in because the immutable root cannot create it at runtime; `tmpfiles.d/gregos-snapd.conf` recreates snapd's `/var` tree on every boot; the two self-bind mount units provide the shared propagation snap refreshes need; `snapd.socket` is enabled and the daemon starts on first use. SELinux is enforcing, but Fedora has no AppArmor, so snaps run without AppArmor confinement.
- **Homebrew:** remains available from the Bazzite base; only the Bold Brew wrapper is removed.
- **Gaming stack:** the image ships no Steam/Lutris/Heroic, ProtonPlus or Protontricks, but keeps gamescope, GPU drivers, 32-bit libraries, the Nix graphics bundles and the Proton/Wine file-descriptor limit. EAC2 and x86 gaming kernel arguments ship under `/usr/lib/bootc/kargs.d/`; launchers and tools are installed through LinuxToys or Nix at post-install time.
- **KDE Connect and its KDE dependencies:** KDE Connect is the only intentionally shipped KDE application. Its RPM hard-requires `kde-cli-tools`, which requires `libkworkspace6` → `plasma-workspace-common`; the KF6 QQC2/KIO stack requires `kf6-kiconthemes` → `kf6-breeze-icons` → `breeze-icon-theme`. Those are expected transitive dependencies, not Plasma leftovers: removing them would break KDE Connect's RPM graph and its `kde-open`/KIO paths. `build.sh` removes the unowned Plasma/Kinoite data those packages never owned and the KDE Secret Service activation that `kf6-kwallet` re-adds, while keeping KDE Connect's applet/data and the wallet daemon/libraries. Bazzite's Kinoite base pins Qt 6 and Plasma packages via `/etc/dnf/versionlock.toml`; `build.sh` drops only those inherited locks (using `dnf5 versionlock delete` on the `qt6-*`/`plasma-*` names) so KDE Connect resolves current Fedora packages while keeping the kernel, Mesa, Terra, zstd and libzstd locks.
- **Rollbacks:** there is no Btrfs snapshot stack. System rollbacks use rpm-ostree deployments, user packages use Nix generations/`nix profile rollback`, Flatpak uses commit history, and Snap uses revisions.

### 4.6 Credential and desktop security integration

- **GNOME Keyring:** the packaged systemd user units stay disabled. `pam_gnome_keyring` starts `gnome-keyring-daemon --daemonize --login` during the greetd PAM session, unlocks the login keyring and leaves `GNOME_KEYRING_CONTROL` in the session environment. When an app first touches `org.freedesktop.secrets`, D-Bus activation runs `gnome-keyring-daemon --start --foreground --components=secrets`, which discovers the PAM-started daemon through the control socket and claims the name in the same process that holds the unlocked keyring. `gcr3` provides `gcr-prompter` for prompts that genuinely need one; `seahorse` is the management UI.
- **KDE Secret Service:** `kf6-kwallet` is a hard KIO dependency of KDE Connect and ships `ksecretd`, the `org.kde.secretservicecompat` D-Bus service and the KWallet Secret portal descriptor. `build.sh` removes those activation surfaces so only GNOME Keyring can implement secrets; the wallet daemon and libraries stay for KDE Connect's own wallet use.
- **Fingerprint:** `fprintd` runs as a D-Bus-activated system service and owns enrollment (`fprintd-enroll`); `fprintd-pam` ships `pam_fprintd.so`. Authselect's `with-fingerprint` feature puts that module in `system-auth`, so `sudo` and polkit (`polkit-1` also includes `system-auth`) can authenticate with the reader. The initial login deliberately stays password-only: Fedora's greetd PAM service includes `system-auth`, PAM serializes modules, and a fingerprint login would leave `pam_gnome_keyring` without the password needed to unlock the login keyring. `/etc/pam.d/greetd` and `/etc/pam.d/login` are therefore generated with `password-auth` (the fingerprint-free counterpart) instead of `system-auth`; `login` is also the PAM service Noctalia's lock screen uses for its password fallback, while Noctalia drives fprintd directly for lock-screen fingerprint. The Noctalia default `[lockscreen] fingerprint = true` ships in `12-gregos-fingerprint.toml` and is seeded into existing homes.
- **GnuPG:** `dotfiles/gnupg/common.conf` ships `#use-keyboxd`, so gpg keeps the classic `pubring.kbx`. `/etc/skel/.gnupg/common.conf` covers new users, and `gregos-gnupg-config-seed.service` installs the file or comments out an active `use-keyboxd` line in root's and every real user's existing home on each boot. This keeps distroboxes sharing `$HOME` able to verify signatures.
- **SELinux:** Bazzite runs SELinux in enforcing mode. The snap packages (`snapd-selinux`) and the Nix socket handling above are the image-specific adaptations; do not assume a permissive host. The greeter runs under `xdm_t`, which is why `/etc/greetd/config.toml` disables `source_profile`; the user session sources `/etc/profile` after PAM moves it to the unconfined user context.

### 4.7 Kernel arguments and zswap

The image ships three bootc `kargs.d` drop-ins (plus `40-gregos-nova-gsp.toml` on `gregos-nova`):

| File | Arguments |
|---|---|
| `10-gregos-eac2.toml` | `lockdown=integrity`, `sysctl.kernel.kexec_load_disabled=1`, `intel_iommu=on`, `amd_iommu=on`, `iommu.passthrough=0` — EasyAntiCheat 2 for Linux baseline. |
| `20-gregos-zswap.toml` | `zswap.enabled=1`, `zswap.shrinker_enabled=1`, `zswap.compressor=zstd`, `zswap.max_pool_percent=25`, `zswap.zpool=zsmalloc`. |
| `30-gregos-gaming.toml` | x86_64 only: `split_lock_detect=off`, `clearcpuid=umip` — reduces Proton/Wine stutter and anti-tamper penalties. |
| `40-gregos-nova-gsp.toml` | `nouveau.config=NvGspRm=1`, generated by `build.sh` only for `gregos-nova`. |

zswap replaces Bazzite's zram-generator. The kernel arguments configure it when bootc creates the deployment; `gregos-zswap-setup.service` mirrors any parameter not already present on the kernel command line into `/sys/kernel/zswap` early at boot. No swap device ships, so users provide their own swap file or partition; zswap compresses in front of it.

bootc reconciles `kargs.d` only on deployments it creates. `rpm-ostree upgrade` keeps the booted deployment's command line unchanged, and because the booted image then already contains the new `kargs.d` file, a later bootc upgrade sees identical files and computes an empty diff — the argument would never arrive. `gregos-kargs-apply.timer` covers that path: two minutes after boot it reads the same TOML files, honours `match-architectures`, compares them with `/proc/cmdline`, and stages every missing argument in one `rpm-ostree kargs --append-if-missing` transaction. It preserves machine-local arguments, reports conflicting values for the same key instead of overwriting them, skips a deployment that is already staged, and never reboots by itself; a wall message asks logged-in users to reboot when it stages something.

### 4.8 Automatic trash cleanup
A per-user daily systemd timer `gregos-trash-cleanup.timer` runs as the logged-in user with a randomized delay and `Persistent=true`, invoking `/usr/libexec/gregos/trash-cleanup`. The helper permanently removes entries from the freedesktop.org XDG Trash (`$XDG_DATA_HOME/Trash`, default `~/.local/share/Trash`) when their `.trashinfo` `DeletionDate` is more than 30 days old. Malformed or missing `DeletionDate` values and newer entries are left untouched. Symlinks are removed without following them. Global enablement is done via `/etc/systemd/user` so all accounts pick up the timer. Running it immediately is supported with `systemctl --user start gregos-trash-cleanup.service`.

## 5. Module map

### 5.1 Build, packaging and CI

| File | Role |
|---|---|
| `Containerfile` | Builds the bootc image: `ctx` stage, `BASE_IMAGE`/`IMAGE_VARIANT` args, `build.sh` invocation with cache mounts and the GitHub token secret, final `bootc container lint`. |
| `build_files/build.sh` | The complete image mutation script: package transactions, removals, fetched releases, `system_files` application, runtime wiring, variant configuration and build-time drift assertions. |
| `build_files/nix-host-graphics.sh` | Host GPU/compute bundle builder for Nix; see §3.4. |
| `build_files/ghcurl` | Token-aware GitHub API/download helper. |
| `Justfile` | Build/rechunk/tag/VM/lint/format recipes; also used by CI. |
| `image-template.env` | `IMAGE_NAME`, `REPO_ORGANIZATION`, `IMAGE_DESC`, `IMAGE_KEYWORDS`, `IMAGE_LOGO_URL`, `DEFAULT_TAG`, `BIB_IMAGE`. |
| `.github/workflows/build.yml` | Four-variant build, rechunk, tag, GHCR push and cosign signing. |
| `.github/workflows/build-disk.yml` | bootc-image-builder qcow2/ISO media and optional S3 upload. |
| `disk_config/disk.toml`, `disk_config/iso-*.toml` | bootc-image-builder filesystem and Anaconda kickstart configuration. |
| `artifacthub-repo.yml`, `cosign.pub` | ArtifactHub metadata and the image-signing public key. |

### 5.2 System units and boot-time helpers

| File | Role |
|---|---|
| `system_files/usr/lib/systemd/system/nix.mount` | Bind-mounts `/var/home/nix` at `/nix`; requires `var-home-nix.service`. |
| `system_files/usr/lib/systemd/system/var-home-nix.service` | Creates the persistent store backing directory before `nix.mount`. |
| `system_files/usr/lib/systemd/system/gregos-nix-store.service` | Runs `/usr/libexec/gregos/nix-store` before the daemon; initialises the store and cleans legacy Determinate state. |
| `system_files/usr/lib/systemd/system/gregos-nix-graphics.service` | Runs `/usr/libexec/gregos/nix-graphics` before the display manager; bind-mounts both host graphics bundles read-only. |
| `system_files/usr/lib/systemd/system/gregos-zswap-setup.service` | Mirrors zswap arguments to `/sys/kernel/zswap` when the kernel command line does not set them. |
| `system_files/usr/lib/systemd/system/gregos-niri-config-seed.service` | Seeds/migrates niri and Noctalia defaults into existing homes before login. |
| `system_files/usr/lib/systemd/system/gregos-gnupg-config-seed.service` | Keeps keyboxd disabled in root's and users' GnuPG homes. |
| `system_files/usr/lib/systemd/system/gregos-noctalia-greeter-setup.service` | Grants the greeter device groups and initialises Noctalia Greeter state; pulled in by the greetd drop-in. |
| `system_files/usr/lib/systemd/system/greetd.service.d/gregos-noctalia-greeter.conf` | Makes greetd wait for `gregos-noctalia-greeter-setup.service` before starting the greeter. |
| `system_files/usr/lib/systemd/system/var-lib-snapd-snap.mount`, `var-snap.mount` | Self-bind mounts with shared propagation for snapd refreshes and parallel classic snaps. |
| `system_files/usr/lib/systemd/user/gregos-clamshell.service` | Globally enabled `default.target` unit (`XDG_CURRENT_DESKTOP=niri` condition), `Type=notify` with `READY=1` only after the `systemd-inhibit handle-lid-switch` inhibitor is held; lid/clamshell/critical-battery daemon. |
| `system_files/usr/lib/systemd/user/niri.service.d/10-gregos-clamshell.conf` | Keeps the early clamshell unit `Wanted=`/`After=` for every niri session, including stale user configs. |
| `system_files/usr/lib/systemd/user/niri.service.d/10-gregos-display.conf` | Failure-tolerant `ExecStartPre=-/usr/libexec/gregos/niri-display-setup --prepare`, choosing the render device before niri reads its config. |
| `system_files/usr/lib/systemd/system-sleep/50-gregos-sleep-state` | Chooses `s2idle`/`deep` from AC/battery state before every suspend. |
| `system_files/usr/lib/systemd/system-sleep/55-gregos-usb-wake` | Re-arms USB keyboard/mouse and hub wakeup before every suspend. |
| `system_files/usr/libexec/gregos/nix-store` | Store initialisation, runtime dirs and legacy Determinate cleanup. |
| `system_files/usr/libexec/gregos/nix-graphics` | Validates the bundle manifests, removes legacy graphics environment exports, and bind-mounts `/run/opengl-driver{,-32}`. |
| `system_files/usr/libexec/gregos/clamshell` | Python state machine for lid, clamshell, sleep and critical-battery policy: all-GPU DRM plus niri-output display detection and startup/resume settle deferral. |
| `system_files/usr/libexec/gregos/niri-display-setup` | Selects the global DRM render device, generates the native-resolution niri display include, prepares it pre-start and watches for display/GPU changes. |
| `system_files/usr/libexec/gregos/niri-session-scope` | Starts a niri `spawn-at-startup` component in a transient `session.slice` scope with `ManagedOOMPreference=avoid` and `OOMPolicy=continue` (keeps the shell/portals out of oomd's `app.slice` kill list). |
| `system_files/usr/libexec/gregos/niri-config-seed` | Installs missing defaults and migrates untouched old niri configs. |
| `system_files/usr/libexec/gregos/gnupg-config-seed` | Enforces keyboxd-disabled `common.conf` in existing homes. |
| `system_files/usr/libexec/gregos/home-manager-setup` | Seeds the per-user Home Manager flake/home.nix with user, HOME, ref and Nix system. |
| `system_files/usr/libexec/gregos/noctalia-greeter-render` | greetd wrapper: auto renderer first, pixman fallback; debugging environment overrides. |
| `system_files/usr/libexec/gregos/noctalia-greeter-setup` | Repairs greeter group membership and initialises `/var/lib/noctalia-greeter`. |
| `system_files/usr/libexec/gregos/zswap-setup` | Writes unset zswap parameters to sysfs. |
| `system_files/usr/lib/systemd/system/gregos-kargs-apply.timer` | Runs the kernel-argument reconciler two minutes after boot. |
| `system_files/usr/libexec/gregos/kargs-apply` | Stages `kargs.d` arguments missing from an rpm-ostree deployment via `rpm-ostree kargs`. |
| `system_files/usr/lib/systemd/user/gregos-trash-cleanup.timer` | Per-user daily timer with randomized delay and `Persistent=true` for trash cleanup. |
| `system_files/usr/lib/systemd/user/gregos-trash-cleanup.service` | Per-user service that runs `/usr/libexec/gregos/trash-cleanup` as the logged-in user. |
| `system_files/usr/libexec/gregos/trash-cleanup` | Helper that permanently removes old XDG Trash entries (`.trashinfo` DeletionDate > 30 days). |

### 5.3 System configuration files

| File | Role |
|---|---|
| `system_files/usr/lib/bootc/kargs.d/10-gregos-eac2.toml` | EAC2 kernel baseline (lockdown, kexec, IOMMU). |
| `system_files/usr/lib/bootc/kargs.d/20-gregos-zswap.toml` | zswap kernel arguments. |
| `system_files/usr/lib/bootc/kargs.d/30-gregos-gaming.toml` | x86_64 gaming CPU/kernel tweaks. |
| `system_files/usr/lib/environment.d/10-gregos-im.conf` | `GTK_IM_MODULE=simple` / `QT_IM_MODULE=compose` for systemd/D-Bus-activated apps. |
| `system_files/usr/lib/environment.d/10-gregos-nix.conf` | Fedora CA bundle and `NIXPKGS_ALLOW_UNFREE` for systemd user services. |
| `system_files/usr/lib/sysctl.d/99-mtuprobe.conf` | RFC 4821 TCP path-MTU probing. |
| `system_files/usr/lib/systemd/user/session.slice.d/50-gregos-oomd.conf` | `ManagedOOMMemoryPressure=auto` for `session.slice`: keeps the compositor, shell, D-Bus, PipeWire and portals out of systemd-oomd while `app.slice`/`background.slice` stay killable. |
| `system_files/usr/lib/sysusers.d/gregos-niri.conf` | Creates the `greeter` account and adds `video`, `input`, `render`. |
| `system_files/usr/lib/tmpfiles.d/gregos-snapd.conf` | Recreates snapd's `/var` tree every boot. |
| `system_files/usr/lib/tmpfiles.d/gregos-nix.conf` | Guarantees `/var/home/nix` and `/var/empty`. |
| `system_files/usr/lib/tmpfiles.d/gregos-noctalia-greeter.conf` | Guarantees the greeter's state and HOME directories. |
| `system_files/usr/lib/udev/rules.d/99-gregos-nix-compute.rules` | `uaccess` ACLs for DRM, KFD and NVIDIA devices. |
| `system_files/usr/lib/udev/rules.d/99-gregos-usb-wake.rules` | Arms USB hubs (class 09) as wake sources so docked input can resume a suspended laptop. |
| `system_files/etc/nix/nix.custom.conf` | Trusted users, auto-optimise-store and the nix-community cache. |
| `system_files/etc/systemd/logind.conf.d/10-gregos-lid.conf` | Suspend fallback outside niri plus `HoldoffTimeoutSec=60s` to cover boot/login and GPU probing. |
| `system_files/etc/systemd/logind.conf.d/10-gregos-power-button.conf` | Ignore short power presses, power off on long press. |
| `system_files/etc/UPower/UPower.conf.d/10-gregos-critical-battery.conf` | 6% warning / 3% clean poweroff fallback. |
| `system_files/etc/flatpak/overrides/global` | XKB compose variables inside every Flatpak. |
| `system_files/etc/flatpak/remotes.d/flatpark.flatpakrepo` | Pre-enables the FlatPark Flatpak remote. |
| `system_files/usr/share/niri/defaults/config.kdl` | Per-user wrapper that includes `/etc/niri/config.kdl`. |
| `system_files/usr/share/gregos/home-manager/{flake.nix,home.nix,ref}` | Home Manager templates and tracked branch. |
| `system_files/usr/share/gregos/snap/README` | Explains the baked `/snap` symlink and why it cannot live in `tmpfiles.d`. |

### 5.4 Desktop defaults

| File | Role |
|---|---|
| `dotfiles/niri/config.kdl` | Canonical compositor config: keybinds, input, layout, environment, window/layer rules and the startup sequence. |
| `dotfiles/niri/noctalia.kdl` | Theme include placeholder; stays empty so Niri uses stock colors until the user picks a Noctalia theme. |
| `dotfiles/noctalia/10-gregos-defaults.toml` | Enables Noctalia's polkit agent. |
| `dotfiles/noctalia/11-gregos-shell-defaults.toml` | Reference top bar, floating smart-auto-hiding dock without reserved space, and idle timers. |
| `dotfiles/noctalia/12-gregos-fingerprint.toml` | Enables fingerprint unlock on the Noctalia lock screen. |
| `dotfiles/noctalia/15-gregos-session-actions.toml` | Logout/reboot/shutdown wired through `niri-resume` with fallbacks. |
| `dotfiles/gnupg/common.conf` | Keyboxd disabled. |

### 5.5 Runtime helper responsibilities and functions

- `clamshell` exposes `lid_closed()`, `parse_lid_state()`, `has_lid_switch()`, `on_battery()`, `battery_capacity()`, `external_monitor_connected()`, `niri_outputs()`, `disable_internal_outputs()`, `enable_internal_outputs()`, `desired_mode()`, `sleep_now()`, `emergency_shutdown()`, `handle_critical_battery()` and the `run()` loop. It notifies systemd `READY=1` only after acquiring the inhibit lock, combines DRM connectors across GPUs with niri's active external outputs, and defers sleep with the startup/resume settle policy. It is deliberately testable with redirected sysfs globs; `build.sh` compiles it and runs hermetic sleep-state, lid/battery, readiness, external-detection and deferral harnesses, plus the USB wake hook's fake-sysfs test.
- `nix-graphics` exposes `cleanup_legacy_environment()` and `mount_bundle()`, validates every entry in `libs.list`, unmounts a previous run and makes the bind mounts read-only.
- `nix-store` removes only `/usr/local/bin` links that point into `/nix`, drops the legacy Determinate default profile when it is the seeded one, creates the runtime directories and calls `nix-store --init`.
- `niri-config-seed` treats `/home/*` with UID ≥ 1000 as real users, preserves user-edited files, and only replaces the old full config when both it and its Noctalia include match the shipped versions.
- `niri-display-setup` exposes `drm_gpus()`, `active_output_names()`, `select_gpu()`, `choose_render_device()`, `current_render_device()`, `output_modes()`, `parse_existing_modes()`, `niri_outputs()`, `native_best_mode()`, `user_declared_outputs()`, `render()`, `display_state()`, `write_include()`, `prepare()`, `watch()` and `main()`. The sysfs helpers enumerate GPUs and match outputs to connectors; `render()`/`write_include()` fold the chosen render device into the include and the watcher's change state; `prepare()` repeats the choice pre-start from connected connectors, preserving existing output-mode blocks without niri IPC. It skips outputs the user declared in any other `*.kdl` file, rewrites its generated include only when the content changes, and keeps polling for output hotplug after the initial render.
- `niri-session-scope` takes a command and its arguments, derives the transient scope name from the command's basename (`gregos-session-<command>.scope`) and `exec`s `systemd-run --user --scope` with `Slice=session.slice`, `ManagedOOMPreference=avoid` and `OOMPolicy=continue`.
- `noctalia-greeter-render` honours `GREGOS_GREETER_RENDERER`, `GREGOS_GREETER_RENDERER_FB`, `GREGOS_GREETER_MAX_ATTEMPTS`, `GREGOS_GREETER_GRACE_SECS` and `NOCTALIA_GREETER_SESSION_BIN`.
- `home-manager-setup` maps `uname -m` to a Nix system string and accepts `GREGOS_NIX_SYSTEM` as an override; it never rewrites an existing `flake.nix`/`home.nix`.
- `zswap-setup` exposes `set_param()` and writes only parameters that `/proc/cmdline` does not already set.
- `kargs-apply` parses `kargs.d` with `tomllib`, honours `match-architectures`, and de-duplicates the declared arguments. It stages only arguments absent from `/proc/cmdline`, reports values that conflict with an existing key instead of fighting them, skips an already-staged deployment, and treats `rpm-ostree` exit 77 (no change) as success.
- `trash-cleanup` resolves the XDG Trash directory (`$XDG_DATA_HOME/Trash`), parses `.trashinfo` `DeletionDate` entries, removes entries older than 30 days (recursively for directories, symlink-safe unlinking for symlinks), cleans up orphaned old `.trashinfo` files, and exits with a non-zero status on failures.

## 6. Change placement map

| Change | Where it goes |
|---|---|
| Add/remove a package or remove a base-image feature | `build_files/build.sh`, with a `rpm -q` guard and a post-change assertion. |
| Add a system daemon, unit, drop-in, tmpfiles/sysusers entry, udev rule or karg | `system_files/` mirroring `/`; enable it in `build.sh` and verify it. |
| Change niri keybinds/layout/startup or Noctalia defaults | `dotfiles/niri` or `dotfiles/noctalia`, then keep the build-time copy/validation and the seed service in sync. |
| Change fingerprint/PAM authentication | `build_files/build.sh` (packages, authselect feature, generated password-only greetd/login services) plus `dotfiles/noctalia/12-gregos-fingerprint.toml` and its seeder/assertions. |
| Change Home Manager templates or Nix configuration | `system_files/usr/share/gregos/home-manager/` or `system_files/etc/nix/nix.custom.conf`. |
| Add or change a published GPU variant | `Containerfile`, `Justfile`, `.github/workflows/build.yml`, `build_files/build.sh`, and the README variant table. |
| Change the Nix graphics bundle contents | `build_files/nix-host-graphics.sh`, then update the verification blocks in `build.sh` if the required files change. |
| Change VM/ISO media | `disk_config/` and `.github/workflows/build-disk.yml`. |
| Change image metadata or release tags | `image-template.env`, `Justfile` tag recipes and `.github/workflows/build.yml`. |
| Change agent guidance | `.ai/AGENTS.md`; update this document for any structural change. |
| Change user-facing behavior or limits | `README.md`, plus the code path that implements it. |

## 7. Repository invariants

1. **One build entrypoint.** `Containerfile` only orchestrates; `build.sh` owns every image modification. This keeps the removal/installation order, the SELinux-sensitive units and the drift assertions in one place.
2. **The base image may drift.** Every package removal uses `rpm -q` guards, and every critical integration has an assertion that fails the build if a base update changes it. A new integration should follow the same pattern.
3. **`/usr` is immutable at runtime.** Persistent data belongs in `/var`; `tmpfiles.d` recreates directories; systemd units only bridge the two.
4. **Host drivers for Nix.** The Nix store and its applications use the host GPU stack at `/run/opengl-driver{,-32}`; the host environment is never pointed at the bundles.
5. **No proprietary NVIDIA in `gregos-nova`.** The build rejects proprietary packages and `libnvidia-*` libraries in either bundle, and keeps `nouveau.config=NvGspRm=1`.
6. **The session is niri + Noctalia.** KDE Plasma/GNOME, their login managers and their desktop-specific apps are removed; only selected cross-desktop apps (Nautilus, keyring, Disks, Showtime, KDE Connect, etc.) remain. KDE Connect's hard RPM dependency chain (`kde-cli-tools`/`libkworkspace6`/`plasma-workspace-common` and `kf6-kiconthemes`/`kf6-breeze-icons`/`breeze-icon-theme`) is the only KDE software allowed, and the build removes the Bazzite Plasma leftovers plus the KDE Secret Service activation around it.
7. **User configuration wins.** Seed only missing files, migrate only byte-identical old defaults, and never overwrite a user's niri/Noctalia/Home Manager/GnuPG files.
8. **Security-sensitive integrations are explicit.** The PAM-owned keyring, the password-only login PAM services, the render-wrapper greeter, the SELinux-safe Nix socket handling and the snap mount layout are intentional; do not simplify them back to the upstream defaults without verifying the original failure mode.
9. **Fingerprint stays out of the initial login.** Authselect's `with-fingerprint` is enabled for `system-auth` (sudo/polkit), but greetd and `login` use generated `password-auth` stacks. This preserves keyring unlock and keeps password entry from waiting on `pam_fprintd`; Noctalia's lock screen drives fprintd directly.
10. **Image kernel arguments reach rpm-ostree-updated systems.** bootc only reconciles `kargs.d` on deployments it creates; `gregos-kargs-apply.timer` stages missing arguments for systems updated with `rpm-ostree upgrade`. Do not remove the timer or helper without replacing that day-2 path.
11. **systemd-oomd never kills the session.** `session.slice` stays unmonitored (`ManagedOOMMemoryPressure=auto`), and the niri startup components that belong to the session run in `session.slice` scopes (`niri-session-scope`); `app.slice`/`background.slice` keep Fedora's kill so runaway apps are still reclaimed. Never put a session component back into a bare `spawn-at-startup` line without adding it to `niri-session-scope`.
