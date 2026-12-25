#!/bin/bash

set -ouex pipefail

# Userspace GPU stack this image targets. gregOS and gregOS-nova share the
# standard Bazzite base, so the variant cannot always be inferred from
# BASE_IMAGE; an explicit value also lets CI catch a mistyped matrix entry
# before the rest of the build runs.
image_variant="${IMAGE_VARIANT:-standard}"
case "${image_variant}" in
    standard|nvidia|nvidia-open|nova) ;;
    *)
        echo "unknown IMAGE_VARIANT '${image_variant}' (expected standard, nvidia, nvidia-open or nova)" >&2
        exit 1
        ;;
esac

### Drop inherited KDE/Qt versionlocks
##
## Bazzite's base build runs `dnf versionlock add "qt6-*"` and
## `"plasma-*"` on its Kinoite images, pinning every Qt6 and Plasma package
## to the EVR it saw while Bazzite was built. gregOS removes Plasma and
## re-installs KDE Connect's dependency chain against live Fedora metadata,
## so those pinned EVRs either disappear or block the Qt update current
## packages need ("filtered out by exclude filtering"). Only the inherited
## Qt6/Plasma locks are dropped here; unrelated locks (kernel*, mesa-*,
## terra-*, zstd, libzstd) are left in place.
##
## The file is removed by name, not wholesale, and DNF5's versionlock
## delete is the supported way to drop individual entries.

if [[ -f /etc/dnf/versionlock.toml ]]; then
    mapfile -t kde_versionlocks < <(
        sed -nE 's/^name = "((qt6|plasma)-[^"]*)"$/\1/p' /etc/dnf/versionlock.toml | sort -u
    )
    if (( ${#kde_versionlocks[@]} > 0 )); then
        echo "Dropping ${#kde_versionlocks[@]} inherited KDE/Qt versionlocks..."
        dnf5 versionlock delete "${kde_versionlocks[@]}" >/dev/null
        if grep -qE '^name = "(qt6|plasma)-' /etc/dnf/versionlock.toml; then
            echo "failed to remove inherited KDE/Qt versionlocks" >&2
            exit 1
        fi
    fi
fi

### Install packages

# Packages can be installed from any enabled yum repo on the image.
# RPMfusion repos are available by default in ublue main images
# List of rpmfusion packages can be found here:
# https://mirrors.rpmfusion.org/mirrorlist?path=free/fedora/updates/43/x86_64/repoview/index.html&protocol=https&redirect=1

### niri + Noctalia desktop
##
## The desktop experience of this image is the niri Wayland compositor with
## the Noctalia shell on top, and the Noctalia greeter as the login screen,
## instead of a traditional desktop environment.
##
## Package sources:
##   - niri: upstream maintainer YaLTeR's `yalter/niri-git` COPR (Fedora's
##     niri 26.04 uses Smithay rev ff5fa7df which lacks Smithay commit
##     e76b1eec ("renderer/gles: clamp accumulated shm damage to current
##     buffer size"); after a scale change an accumulated SHM damage
##     rectangle can exceed the new buffer, causing glTexSubImage2D
##     GL_INVALID_VALUE and a black fullscreen backdrop/output. The COPR
##     tracks current niri/Smithay.
##   - greetd, portals, cursor/icon themes, adw-gtk3 theme: Fedora repos
##   - noctalia (the shell): Fedora repos (Fedora 44+)
##   - noctalia-greeter, nwg-look: Terra community repo. Bazzite already ships
##     terra-release with the Terra repos disabled, so install through the
##     repo and leave it disabled again afterwards (the same way Bazzite
##     itself consumes Terra packages).

## This transaction refreshes DNF's metadata (--refresh) on purpose: the base
## image carries the repo metadata from ITS OWN build, days older. Without a
## refresh installs resolve against that stale snapshot: a plain
## `dnf install noctalia` once resolved to the F45 GA's noctalia 5.3.0, which
## supports config_version 15, while config settings written by 5.4.x use
## config_version 16 — every user with an existing Noctalia state file then
## saw "config_version: version 16 is newer than supported version 15" at
## login. Resolving against live repo metadata keeps the image on the current
## updates version, in line with what Fedora supports for the user config.

dnf5 install -y --refresh \
    greetd \
    noctalia \
    qt6ct \
    adw-gtk3-theme \
    adwaita-cursor-theme \
    adwaita-icon-theme \
    xdg-desktop-portal-gnome \
    xdg-desktop-portal-gtk \
    google-noto-sans-cjk-fonts \
    system-config-printer \
    system-config-printer-udev \
    gnome-logs

## niri comes from the upstream maintainer's COPR rather than Fedora: Fedora
## 26.04 packages niri with Smithay ff5fa7df, which predates the fix for
## accumulated SHM damage exceeding a resized buffer (Smithay e76b1eec,
## "renderer/gles: clamp accumulated shm damage to current buffer size").
## After an output scale change, glTexSubImage2D fails with GL_INVALID_VALUE
## and the fullscreen backdrop renders black. The COPR tracks current
## niri/Smithay; keep using it until Fedora ships a build with the fix.
##
## Repo metadata is loaded transiently (--repofrompath leaves no repo file on
## disk); RPM signature checking stays enabled. Priority 1 makes the COPR build
## win over Fedora's versioned 26.04 package. Make failures fatal instead of
## letting Bazzite's skip_if_unavailable=1 hide a missing COPR.

niri_transaction=install
if rpm -q niri >/dev/null 2>&1; then
    niri_transaction=downgrade
fi

dnf5 "${niri_transaction}" -y \
    --repofrompath="gregos-niri-git,https://download.copr.fedorainfracloud.org/results/yalter/niri-git/fedora-\$releasever-\$basearch/" \
    --setopt='gregos-niri-git.gpgkey=https://download.copr.fedorainfracloud.org/results/yalter/niri-git/pubkey.gpg' \
    --setopt='gregos-niri-git.repo_gpgcheck=0' \
    --setopt='gregos-niri-git.skip_if_unavailable=false' \
    --setopt='gregos-niri-git.priority=1' \
    niri

# Fedora 26.04's niri predates the Smithay damage clamp fix and brings back
# the black external output on clamshell scale changes; refuse to ship it.
if [[ "$(rpm -q --qf '%{VERSION}' niri)" == "26.04" ]]; then
    echo "niri 26.04 lacks the Smithay SHM damage clamp fix" >&2
    exit 1
fi

### Install noctalia-greeter and nwg-look from the Terra repository
##
## Neither is in Fedora's own repos yet. Bazzite carries Terra but disables
## it. These packages are both in Terra's main repo, so enable only that repo
## for this transaction (--enable-repo does not change repo files on disk).
##
## Bazzite's DNF config sets skip_if_unavailable=1, and DNF5 5.4.6 can then
## silently skip Terra when it cannot load the repomd signing key. Disable only
## Terra's repomd check for this transaction; RPM signature checking remains
## enabled. Make Terra failures fatal instead of reporting misleading "no
## match" errors.

dnf5 install -y --refresh \
    --setopt=terra.repo_gpgcheck=0 \
    --setopt=terra.skip_if_unavailable=false \
    --enable-repo=terra \
    noctalia-greeter nwg-look

### Install LinuxToys from its latest GitHub release
##
## The RPM asset name embeds the version, so resolve the current asset from
## the GitHub API. The GITHUB_TOKEN build secret (wired up in build.yml and
## the Justfile) authenticates the request in CI to avoid unauthenticated
## API rate limits; local builds fall back to anonymous access. Daily image
## builds therefore automatically pick up every new LinuxToys release.

linuxtoys_url="$(/ctx/ghcurl https://api.github.com/repos/psygreg/linuxtoys/releases/latest \
    | jq -r '.assets[] | select(.name | test("linuxtoys-.*\\.x86_64\\.rpm$")).browser_download_url')"
echo "Fetching LinuxToys: ${linuxtoys_url}"
/ctx/ghcurl "${linuxtoys_url}" -o /tmp/linuxtoys.rpm
dnf5 install -y /tmp/linuxtoys.rpm
rm -f /tmp/linuxtoys.rpm

### Remove game launchers and compatibility tools
##
## gregOS is a general-purpose image: it does not ship game launchers or game
## compatibility tools. Users install them at post-install time through
## LinuxToys or Nix; the host graphics stack (gamescope, GPU drivers, 32-bit
## libraries and the Nix graphics bundles) stays, so those packages work
## normally when installed.
##
## Bazzite ships Steam and Lutris as RPMs. Steam also comes with Bazzite-owned
## launcher wrappers and a per-user autostart entry that are not owned by the
## steam package, so removing the package alone would leave a Steam entry in
## the app launcher and start Steam at login. Remove the whole set explicitly.
## Steam's dependency chain is kept: steam-devices (controller udev rules) is
## hardware support, and gamescope/drivers are shared with Nix and Flatpak
## gaming software.
##
## Protontricks is not an RPM either: Bazzite ships two wrapper scripts that
## run its Flatpak. ProtonPlus is not installed in the container image at all;
## it is only offered by a ujust recipe and by Bazzite Portal (yafti). Remove
## those hooks so neither can offer or launch the apps. The Flatpak
## applications themselves, when present, live under /var and are user state:
## an installed system rebased from Bazzite keeps them until the user
## uninstalls them, and fresh deployments never get them from this image.
##
## Removing Heroic used to require making /opt an image-owned directory (its
## RPM unpacked into /opt/Heroic). With Heroic gone, /opt keeps Bazzite's
## default /var/opt symlink.

game_pkgs=""
for game_pkg in heroic lutris steam; do
    if rpm -q "${game_pkg}" >/dev/null 2>&1; then
        game_pkgs+=" ${game_pkg}"
    fi
done
if [[ -n "${game_pkgs// /}" ]]; then
    echo "Removing game launchers:${game_pkgs}"
    # shellcheck disable=SC2086  # intentional word-splitting of the list
    dnf5 -y --setopt=install_weak_deps=False remove ${game_pkgs}
else
    echo "No game launcher RPMs are installed; skipping"
fi

# Bazzite's Steam entry points, none of them owned by the steam RPM.
for steam_file in \
    /usr/bin/steam \
    /usr/bin/steamrestart \
    /usr/bin/bazzite-steam \
    /usr/bin/bazzite-steam-bpm \
    /usr/bin/bazzite-steam-firstrun \
    /usr/share/applications/steam.desktop \
    /usr/share/applications/bazzite-steam-bpm.desktop \
    /etc/skel/.config/autostart/steam.desktop; do
    rm -fv "${steam_file}"
done

# The steam RPM owns the empty /usr/lib/systemd/{system,user}.conf.d drop-in
# directories in the base image, and it also ships Bazzite's Proton/Wine esync
# file-descriptor limit there. Recreate the generic directories (the shader
# cache drop-in below writes into system.conf.d) and keep the limit as
# image-owned drop-ins, because games installed through Nix/Flatpak still hit
# it when Proton/Wine starts.
for systemd_conf_dir in /usr/lib/systemd/system.conf.d /usr/lib/systemd/user.conf.d; do
    install -d "${systemd_conf_dir}"
    cat > "${systemd_conf_dir}/10-gregos-nofile.conf" <<'EOF'
[Manager]
# Raise the file descriptor limit for Proton/Wine esync (Proton 5+ expects a
# hard limit of 1048576). Bazzite previously shipped this with the steam RPM.
DefaultLimitNOFILE=1024:1048576
EOF
done

# Protontricks' Flatpak wrappers.
rm -fv /usr/bin/protontricks /usr/bin/protontricks-launch

# Bazzite's Flatpak manager only carried a Protontricks override; drop the
# block so no Protontricks configuration is left in the image.
if [[ -e /usr/libexec/bazzite-flatpak-manager ]] \
    && grep -q 'com\.github\.Matoking\.protontricks' /usr/libexec/bazzite-flatpak-manager; then
    sed -i '/^# Fix permissions for Protontricks$/,/^  com\.github\.Matoking\.protontricks$/d' \
        /usr/libexec/bazzite-flatpak-manager
fi

# ProtonPlus: remove the ujust recipe and its import, then its Bazzite Portal
# entry (the list item runs until the next sibling action).
rm -fv /usr/share/ublue-os/just/94-bazzite-protonplus.just
if [[ -e /usr/share/ublue-os/justfile ]]; then
    sed -i '\#^import "/usr/share/ublue-os/just/94-bazzite-protonplus\.just"$#d' \
        /usr/share/ublue-os/justfile
fi
if [[ -e /usr/share/yafti/yafti.yml ]] \
    && grep -q '^      - id: "proton-plus"$' /usr/share/yafti/yafti.yml; then
    awk '
        /^      - id: "/ {
            if ($0 ~ /^      - id: "proton-plus"$/) { skip = 1; next }
            skip = 0
        }
        /^  - title:/ { skip = 0 }
        !skip
    ' /usr/share/yafti/yafti.yml > /usr/share/yafti/yafti.yml.new
    mv /usr/share/yafti/yafti.yml.new /usr/share/yafti/yafti.yml
fi

# Fail the build if a removed launcher, wrapper or offer comes back through a
# base-image update. Every path here is image-owned; user Flatpaks under /var
# are deliberately not checked.
for removed_bin in latencydevil protontricks protontricks-launch \
                   bazzite-steam bazzite-steam-bpm bazzite-steam-firstrun \
                   steam steamrestart; do
    if [[ -e "/usr/bin/${removed_bin}" ]]; then
        echo "'${removed_bin}' is still present in /usr/bin" >&2
        exit 1
    fi
done

for removed_file in \
    /usr/share/applications/bazzite-steam-bpm.desktop \
    /usr/share/applications/steam.desktop \
    /etc/skel/.config/autostart/steam.desktop \
    /usr/share/ublue-os/just/94-bazzite-protonplus.just; do
    if [[ -e "${removed_file}" ]]; then
        echo "'${removed_file}' is still present after the gaming cleanup" >&2
        exit 1
    fi
done

for game_pkg in heroic lutris steam; do
    if rpm -q "${game_pkg}" >/dev/null 2>&1; then
        echo "game launcher package '${game_pkg}' is still installed" >&2
        exit 1
    fi
done

if grep -q '94-bazzite-protonplus\.just' /usr/share/ublue-os/justfile 2>/dev/null; then
    echo "the ujust file still imports the ProtonPlus recipe" >&2
    exit 1
fi
if grep -q 'com\.github\.Matoking\.protontricks' /usr/libexec/bazzite-flatpak-manager 2>/dev/null; then
    echo "the Flatpak manager still configures Protontricks" >&2
    exit 1
fi
if grep -q 'id: "proton-plus"' /usr/share/yafti/yafti.yml 2>/dev/null; then
    echo "Bazzite Portal still offers ProtonPlus" >&2
    exit 1
fi

### Built-in: niri-resume session save/restore helper on PATH
##
## gregOS ships the niri-resume session save/restore helper
## (https://github.com/psygreg/niri-resume) as an image built-in, next to
## helpers like the niri display-setup script. niri has no
## end-of-session hook, so the session-ending actions themselves run the tool:
## Noctalia's Log out / Shut down / Reboot actions are overridden (see
## dotfiles/noctalia/15-gregos-session-actions.toml) to run
## "niri-resume save-quit" / "save-shutdown" / "save-reboot", the compositor's
## Mod+Shift+E / Ctrl+Alt+Delete quit binds and the physical power button
## (XF86PowerOff, with logind's short-press handling ignored through a
## logind.conf.d drop-in) run the same commands, and each of them writes a
## snapshot of the open apps (workspace, size, maximized/fullscreen state,
## position) before performing the action itself, so there is no race
## between saving and exiting. At the start of the next session niri's
## spawn-at-startup (the last entry in dotfiles/niri/config.kdl) runs
## "niri-resume restore", which relaunches the recorded apps with their
## original command lines and re-places their windows.
##
## It ships as a single self-contained binary named "niri-resume" with no
## package to install: download it from the latest release the same way
## LinuxToys above is fetched - resolve the current asset through the GitHub
## API. The GITHUB_TOKEN build secret (wired up in build.yml and the Justfile)
## authenticates the request in CI to avoid unauthenticated API rate limits;
## local builds fall back to anonymous access. Daily image builds therefore
## automatically pick up every new niri-resume release.

niri_resume_url="$(/ctx/ghcurl https://api.github.com/repos/psygreg/niri-resume/releases/latest \
    | jq -r '.assets[] | select(.name == "niri-resume") | .browser_download_url')"
echo "Fetching niri-resume: ${niri_resume_url}"
/ctx/ghcurl "${niri_resume_url}" -o /tmp/niri-resume
install -m 0755 /tmp/niri-resume /usr/bin/niri-resume
rm -f /tmp/niri-resume

# Fail the build if the binary did not land on PATH as an executable - nothing
# else ships it, and both the Noctalia session commands and the
# spawn-at-startup restore resolve "niri-resume" through PATH only.
if [[ ! -x /usr/bin/niri-resume ]]; then
    echo "niri-resume is missing from /usr/bin after installation" >&2
    exit 1
fi

### Replace zram-generator with zswap
##
## Swap-on-zram is removed in favor of zswap: the kernel compresses swapped
## pages in RAM, backed by whatever swap device the user provides (swap file
## or partition, created outside of the image). The kernel is compiled with
## CONFIG_ZSWAP=y but disabled by default and with lzo as the default
## compressor, so the arguments in /usr/lib/bootc/kargs.d/20-gregos-zswap.toml
## apply the wanted configuration when bootc creates this image's deployment.
## For deployments that do not pick up bootc kernel arguments,
## gregos-zswap-setup.service mirrors the same values to /sys/kernel/zswap
## early on every boot (skipping any parameter already set on the kernel
## command line, so explicit overrides win). No swap device is shipped.

dnf5 remove -y zram-generator zram-generator-defaults
# The defaults ship an unowned fallback at /etc/systemd/zram-generator.conf
# that survives package removal; drop it explicitly.
rm -f /etc/systemd/zram-generator.conf

### Remove KDE Plasma and GNOME desktops and their tied applications
##
## The base image is Bazzite (Kinoite-based) and ships KDE Plasma. niri +
## Noctalia replaces it as the only desktop. Everything not tied to the
## desktop environments is kept: gamescope, drivers, ujust, Bazzite Portal,
## Waydroid, Cockpit, the audio stack, and so on. Game launchers and
## compatibility tools were already removed by the gaming cleanup above.
## Bazaar is removed too: software and system management is centered on
## LinuxToys instead. Packages that depend on the removed ones are dropped
## automatically as well (krunner-bazaar is caught by the krunner pattern
## below).

REMOVE_PATTERNS='^(bazaar|xwaylandvideobridge|plasma-|kwin|kde|kf5-|kf6-|kio|kded|kinit|konsole|dolphin|kate|kwrite|ark|gwenview|okular|spectacle|kcalc|kfind|kdialog|kmenuedit|kinfocenter|ksystemlog|ksystemstats|kcharselect|kcolorchooser|skanpage|svgpart|kamera|print-manager|drkonqi|milou|kactivity|kwayland|kpipewire|kdecoration|breeze|oxygen|sddm|polkit-kde|xdg-desktop-portal-kde|layer-shell-qt|qqc2|libplasma|libkworkspace|libkdcraw|libkexiv2|libksane|kimageformat|khelpcenter|kfilemetadata|baloo|ksshaskpass|kwallet|krunner|kscreen|khotkeys|kuserfeedback|gnome-shell|gnome-session|gnome-settings-daemon|gnome-control-center|gnome-tour|gnome-initial-setup|gnome-software|gnome-classic-session|gnome-text-editor|gnome-calculator|gnome-font-viewer|gnome-logs|gnome-weather|gnome-maps|gnome-characters|gnome-clocks|gnome-contacts|gnome-connections|gnome-photos|gnome-screenshot|gnome-system-monitor)'

# Nautilus thumbnailing depends on this: see "Keep image thumbnailers" below.
KEEP_THUMBNAILERS='^(glycin-loaders|glycin-thumbnailer|ffmpegthumbnailer)$'

desktop_pkgs="$(rpm -qa --qf '%{NAME}\n' | grep -E "${REMOVE_PATTERNS}" | grep -Ev "${KEEP_THUMBNAILERS}" | sort -u || true)"
if [[ -n "${desktop_pkgs}" ]]; then
    echo "Removing desktop environment packages:"
    printf '%s\n' "${desktop_pkgs}"
    printf '%s\n' "${desktop_pkgs}" | xargs -r dnf5 -y remove
fi

# Bazaar's curated-flatpak configuration is baked into the base image (not
# owned by any RPM); remove it along with the app.
rm -rfv /usr/share/ublue-os/bazaar

### Remove Bold Brew (bbrew)
##
## Bazzite ships Bold Brew, a TUI front-end for managing Homebrew (and Flatpak)
## packages, as a convenience around `brew`. It is dead weight on this image:
## LinuxToys already covers package/software management and much more. Bold Brew
## is NOT an RPM - it arrives as image-owned files (a launcher .desktop entry, an
## icon, and a helper script that auto-installs the formula on first launch) plus
## a Homebrew formula. So:
##
##   1. remove the desktop integration files Bazzite ships for it,
##   2. strip any `ujust` recipe/references that surface it.
##
## Homebrew itself (and any formulae the user installed) is left untouched - only
## the Bold Brew wrapper/launcher is removed. `brew install bbrew` still works if
## it is ever wanted back.

for bbrew_file in \
    /usr/share/applications/bbrew.desktop \
    /usr/bin/bbrew-helper \
    /usr/share/ublue-os/bbrew.png \
    /usr/share/pixmaps/bbrew.png; do
    [[ -e "${bbrew_file}" ]] && rm -fv "${bbrew_file}"
done

# Surface removal: strip `bbrew` lines from Bazzite's ujust recipe files so the
# tool is not offered back through `ujust bbrew`. These are image-owned plain
# text files, so edit them in place where they mention bbrew.
shopt -s nullglob
for just_file in /usr/share/ublue-os/just/*.just; do
    if grep -q 'bbrew' "${just_file}"; then
        echo "Removing bbrew references from ${just_file}"
        sed -i '/bbrew/d' "${just_file}"
    fi
done
shopt -u nullglob

### Input method: XKB only (no input-method daemon)
##
## gregOS composes dead keys and Compose sequences through the keyboard
## layout itself (XKB), not through an input-method daemon. niri owns the
## layout and the toolkits use their built-in XKB compose contexts. Two
## environment variables are needed on Wayland:
##
##   GTK_IM_MODULE=simple   GTK 4.20 (GNOME 49+) stopped falling back to its
##                          built-in dead-key/Compose handling on Wayland and
##                          now delegates to an input-method framework. The
##                          "simple" input context restores the built-in path;
##                          it is compiled into every GTK build, so it also
##                          works inside Flatpak runtimes.
##   QT_IM_MODULE=compose   Qt's built-in compose input context, the same
##                          toolkit-level fallback for Qt apps.
##
## An input-method daemon is deliberately NOT shipped. gregOS used to install
## and start iBus for this, but it was not effective in the niri session, and
## running it only added a daemon, toolkit modules and dconf state that could
## disagree with the compositor's keyboard layout. The variables above select
## local compose handling only - nothing starts or talks to a daemon.
##
## The variables have to reach every way an app can start:
##
##   - Apps spawned by the niri session inherit them from niri's `environment`
##     block (dotfiles/niri/config.kdl).
##   - Flatpaks never see the host session environment; system_files carries
##     /etc/flatpak/overrides/global (the system-wide override Flatpak merges
##     for every installed app) so every sandbox gets them without any user
##     action.
##   - systemd/D-Bus activated apps (desktop files with DBusActivatable=true,
##     e.g. the GNOME apps Text Editor, Loupe, Showtime, Disk Utility,
##     Seahorse, Nautilus itself opened through "Open with..." in the file
##     manager) are spawned as --gapplication-service children of the systemd
##     user manager, not as children of the caller. That manager's
##     environment was imported by niri-session before niri even started, so
##     it never contains variables that only exist inside the niri session.
##     system_files therefore carries /usr/lib/environment.d/10-gregos-im.conf:
##     the user manager applies it at startup, so D-Bus-activated apps (and
##     everything else started as a user unit) get the same toolkit contexts.
##     Session-spawned apps see the variables twice with identical values,
##     which is harmless, and a user's own ~/.config/environment.d keeps
##     winning over /usr/lib settings.
##
## The XKB layout itself stays a per-user choice: niri's shipped config leaves
## it unset, so e.g. a us-intl layout expects the matching layout to be set in
## niri's input section. With XKB only, the compositor layout is the single
## source of truth.

### Remove the iBus input-method stack
##
## Bazzite's base image ships iBus and its language engines. gregOS does not
## use them (see above), so remove the whole cluster - otherwise the base can
## keep re-introducing a daemon, GTK modules and dconf defaults that we no
## longer configure, and a user could still activate iBus by accident.
##
## Only names that are actually installed are passed to dnf, and weak deps are
## disabled so a package's Recommends cannot pull iBus back in. plasma-desktop
## is the only other consumer of ibus-libs in the base image, and the desktop
## cleanup above removes it before this runs. The engine backends
## (anthy-unicode, libchewing, libhangul, libpinyin/libpinyin-data,
## m17n-db/m17n-lib) are pulled in only by the iBus engines; once those are
## gone nothing requires them, and an image with no IME should not keep their
## dictionaries around.

ibus_pkgs=""
for ibus_pkg in ibus ibus-libs ibus-panel ibus-setup python3-ibus \
                ibus-gtk3 ibus-gtk4 ibus-anthy ibus-anthy-python ibus-chewing \
                ibus-hangul ibus-libpinyin ibus-m17n ibus-typing-booster \
                anthy-unicode libchewing libhangul libpinyin libpinyin-data \
                m17n-db m17n-lib; do
    if rpm -q "${ibus_pkg}" >/dev/null 2>&1; then
        ibus_pkgs+=" ${ibus_pkg}"
    fi
done

if [[ -n "${ibus_pkgs// /}" ]]; then
    echo "Removing the iBus input-method stack:${ibus_pkgs}"
    # shellcheck disable=SC2086  # intentional word-splitting of the list
    dnf5 -y --setopt=install_weak_deps=False remove ${ibus_pkgs}
else
    echo "No iBus packages are installed; skipping"
fi

### Install selected cross-desktop applications
##
## These applications are useful in the niri + Noctalia session without
## installing either full desktop environment. Install them after the desktop
## package cleanup above: its broad KDE prefix also matches kde-connect.
##
## Fedora's greetd PAM file contains optional gnome-keyring auth and session
## hooks; the leading '-' only silences errors if a module is missing.
## gnome-keyring-pam supplies the module that makes those hooks work.
## Fedora moved greetd's PAM file to /usr/lib/pam.d/greetd in Fedora 45
## (previously /etc/pam.d/greetd); /etc/pam.d still takes precedence when a
## copy exists there, so both layouts receive the same hooks.

dnf5 install -y \
    nautilus \
    gnome-keyring \
    gnome-keyring-pam \
    seahorse \
    gnome-disk-utility \
    gnome-calculator \
    gnome-text-editor \
    ffmpegthumbnailer \
    glycin-thumbnailer \
    glycin-loaders \
    loupe \
    blackbox-terminal \
    showtime \
    kde-connect \
    wlsunset \
    cava

### KDE: keep only KDE Connect's hard dependency chain
##
## KDE Connect is the only KDE application this image ships on purpose. Its
## Fedora RPM hard-requires kde-cli-tools (the kde-open/KIO helpers), and that
## package hard-requires libkworkspace6, which in turn hard-requires
## plasma-workspace-common. Separately, the KF6 QQC2 style/KIO stack requires
## kf6-kiconthemes, which links libKF6BreezeIcons.so.6, and kf6-breeze-icons
## hard-requires breeze-icon-theme. Those packages are legitimate transitive
## dependencies, not Plasma leftovers:
##
##   kde-connect -> kde-cli-tools -> libkworkspace6 -> plasma-workspace-common
##   kde-connect -> ... -> kf6-kiconthemes -> kf6-breeze-icons -> breeze-icon-theme
##
## Do NOT add them to REMOVE_PATTERNS: the desktop cleanup above removes them
## with Plasma, KDE Connect pulls them back in the app transaction, and removing
## them again would break the RPM dependency graph and KDE Connect's
## QDesktopServices/KIO paths. What is left to clean is everything Bazzite's
## Plasma desktop left on disk WITHOUT owning it, plus the KDE credential stack
## that kf6-kwallet (a KIO dependency) brings back.

# Unowned leftovers. Each path is checked against the RPM database before it is
# removed: if a future base update starts owning one of them, fail the build and
# re-audit this section instead of silently deleting package data.
kde_unowned_leftovers=(
    # Bazzite/Kinoite plasmalogin workaround. gregOS boots through greetd, so
    # the unit, its enable symlink, the unowned preset that enables it, the
    # helper and the stamp file have nothing to act on.
    /usr/libexec/fedora-kinoite-plasmalogin-workaround
    /usr/lib/systemd/system/fedora-kinoite-plasmalogin-workaround.service
    /usr/lib/systemd/system-preset/82-kinoite.preset
    /usr/lib/rpm-ostree/tmpfiles.d/plasma-login-manager.conf
    /etc/.fedora-kinoite-plasmalogin-workaround
    /etc/systemd/system/multi-user.target.wants/fedora-kinoite-plasmalogin-workaround.service
    /usr/etc/systemd/system/multi-user.target.wants/fedora-kinoite-plasmalogin-workaround.service

    # Plasma desktop data that no installed RPM owns. Only a running
    # plasmashell reads these: look-and-feel themes, shell layouts, avatars,
    # weather data, the welcome app, the KInfoCenter module dirs, KDE session
    # env/shutdown dirs and Bazzite's pinned launchers.
    # /usr/share/plasma/plasmoids stays because kde-connect owns its applet
    # there. The /usr/etc copies are removed too: bootc's etc merge must not
    # copy a removed config back into a fresh /etc.
    /usr/share/plasma/avatars
    /usr/share/plasma/kickeractions
    /usr/share/plasma/kinfocenter
    /usr/share/plasma/look-and-feel
    /usr/share/plasma/plasma-welcome
    /usr/share/plasma/shells
    /usr/share/plasma/weather
    /usr/share/plasma/weather_legacy
    /usr/share/kwin
    /usr/share/kde4
    /usr/share/kde-settings
    /usr/share/color-schemes
    /usr/share/kservices5
    /usr/lib/systemd/user/plasma-core.target.wants
    /etc/kde
    /usr/etc/kde
    /etc/xdg/KDE
    /etc/xdg/PlasmaDiscoverUpdates
    /usr/etc/xdg/KDE
    /usr/etc/xdg/PlasmaDiscoverUpdates
    /usr/bin/kde-ptyxis
    /usr/share/xdg-terminal-exec/kde-xdg-terminals.list
)

for kde_leftover in "${kde_unowned_leftovers[@]}"; do
    if rpm -qf "${kde_leftover}" >/dev/null 2>&1; then
        echo "'${kde_leftover}' is now owned by an RPM; re-audit the KDE cleanup" >&2
        exit 1
    fi
    rm -rfv "${kde_leftover}"
done

# kf6-kwallet is a hard dependency of KIO (KDE Connect's file handling), and it
# ships the KDE Secret Service compatibility layer and its xdg-desktop-portal
# backend. gregOS deliberately stores secrets in GNOME Keyring (see the
# credential-storage section below); the wallet libraries and daemon stay for
# KDE Connect's own wallet use, but nothing may activate ksecretd as a Secret
# Service. The KWallet 5 name is a legacy alias with no KF5 consumer here.
kde_secret_leftovers=(
    /usr/share/dbus-1/services/org.kde.secretservicecompat.service
    /usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.kwallet.service
    /usr/share/dbus-1/services/org.kde.kwalletd5.service
    /usr/share/xdg-desktop-portal/portals/kwallet.portal
    /usr/share/applications/org.kde.ksecretd.desktop
    # Plasma's "Open System Settings" scheme handler. No Plasma System
    # Settings exists on this image, so the handler is a dead entry point.
    /usr/share/applications/org.kde.plasma.settings.open.desktop
)
for kde_leftover in "${kde_secret_leftovers[@]}"; do
    rm -fv "${kde_leftover}"
done

# KDE Connect's dependency chain is intentional; keep it pinned so a Fedora
# split or rename forces a re-audit instead of silently changing the image.
kde_connect_deps=(
    kde-connect
    kdeconnectd
    kde-cli-tools
    libkworkspace6
    plasma-workspace-common
    kf6-kiconthemes
    kf6-breeze-icons
    breeze-icon-theme
)

# The broad desktop cleanup runs before kde-connect is installed. If a future
# application dependency drags the actual Plasma workspace or login manager
# back in, these checks catch it.
kde_plasma_absent_pkgs=(
    plasma-desktop
    plasma-workspace
    plasma-workspace-wayland
    plasma-integration
    plasma-login-manager
    plasmalogin
    sddm
    sddm-wayland
    kwin
    kwin-wayland
    kscreen
    kscreenlocker
    plasma-nm
    plasma-pa
    plasma-systemmonitor
    plasma-discover
    plasma-welcome
    plasma-breeze
    breeze-gtk
    kde-gtk-config
    kactivitymanagerd
    khotkeys
    krunner
    kmenuedit
    kinfocenter
    ksystemstats
    ksystemlog
    kwalletmanager
    polkit-kde
    xdg-desktop-portal-kde
)

assert_kde_cleanup() {
    for kde_pkg in "${kde_plasma_absent_pkgs[@]}"; do
        if rpm -q "${kde_pkg}" >/dev/null 2>&1; then
            echo "Plasma desktop package '${kde_pkg}' is installed; the KDE cleanup is incomplete" >&2
            exit 1
        fi
    done

    # Catch new Plasma/KWin/SDDM subpackages the explicit list above does not
    # know yet. plasma-workspace-common is the one allowed plasma-* package
    # (KDE Connect's kde-cli-tools chain requires it).
    kde_unexpected_prefixes="$(
        rpm -qa --qf '%{NAME}\n' \
            | grep -E '^(plasma|kwin|sddm)' \
            | grep -Ev '^plasma-workspace-common$' \
            | sort -u || true
    )"
    if [[ -n "${kde_unexpected_prefixes}" ]]; then
        echo "unexpected Plasma/KWin/SDDM packages are installed:" >&2
        printf '%s\n' "${kde_unexpected_prefixes}" >&2
        exit 1
    fi

    for kde_connect_dep in "${kde_connect_deps[@]}"; do
        if ! rpm -q "${kde_connect_dep}" >/dev/null 2>&1; then
            echo "KDE Connect dependency '${kde_connect_dep}' is missing; re-audit the KDE section" >&2
            exit 1
        fi
    done
    if [[ ! -x /usr/bin/kde-open ]]; then
        echo "kde-open is missing; kde-cli-tools no longer provides KDE Connect's file opener" >&2
        exit 1
    fi

    for kde_leftover in "${kde_unowned_leftovers[@]}" "${kde_secret_leftovers[@]}"; do
        if [[ -e "${kde_leftover}" || -L "${kde_leftover}" ]]; then
            echo "'${kde_leftover}' survived the KDE cleanup" >&2
            exit 1
        fi
    done

    if grep -rq 'fedora-kinoite-plasmalogin-workaround' \
        /usr/lib/systemd/system-preset 2>/dev/null; then
        echo "a systemd preset still enables the removed plasmalogin workaround" >&2
        exit 1
    fi
}
assert_kde_cleanup

### Keep image thumbnailers
##
## Nautilus thumbnails images and videos through the thumbnailer entries in
## /usr/share/thumbnailers. Images are covered by the glycin-* entries owned
## by glycin-loaders (JPEG/PNG/GIF/WebP/TIFF/BMP/SVG/... via glycin-image-rs,
## plus AVIF/HEIF, JXL), videos by ffmpegthumbnailer. Both ship with the base
## image already - ffmpegthumbnailer is listed with the apps below to pin it,
## and KEEP_THUMBNAILERS keeps any of them out of the desktop cleanup. So
## images need nothing extra on top of that.
##
## Fail the build if a base image ever stops shipping an image thumbnailer, so
## the regression is caught at build time instead of showing up as icons-only
## in the file manager.

if [[ ! -e /usr/share/thumbnailers/glycin-image-rs.thumbnailer ]] \
    || [[ ! -e /usr/bin/glycin-thumbnailer ]]; then
    echo "no image thumbnailer is installed (glycin-loaders missing)" >&2
    exit 1
fi

### Debloat: drop unused and duplicated packages
##
## Everything below is dead weight on a gaming/desktop image: either nothing
## uses it at runtime, or it duplicates a stack gregOS does not use. Verified
## leaves (no other installed package Requires them) and full clusters, so the
## removal is safe and self-contained. The base image (Bazzite) keeps drifting,
## so this section only removes what is actually present: a name that is not
## installed is skipped rather than failing the build.
##
## install_weak_deps=False on the removal keeps dnf from re-pulling anything the
## base image weakly Recommends into the gaps (e.g. mariadb Recommends
## mariadb-server, so removing mariadb-server could pull mariadb back in).
## Removing the whole cluster (rather than one member) means no leftover member
## is left to pull its siblings back in.
##
## --- MariaDB server (~~132 MB) ---
## A full MariaDB SERVER on a desktop. Nothing Requires it: it is an orphan of
## the KDE PIM/akonadi stack that the desktop cleanup above strips. The generic
## client library (mariadb-connector-c[-config]) is kept - it is a normal shared
## library other code can link against.
##
## --- unused leaf applications (~~50 MB) ---
## makemkv (DVD/Blu-ray ripper), stress-ng (load tester),
## virtualbox-guest-additions (only useful inside a VirtualBox guest).
##
## --- vim: keep a bare vi, drop the full editor (~~43 MB) ---
## We keep the minimal `vi` (vim-minimal) as a rescue editor but drop the full
## `vim` editor and its GUI/runtime. IMPORTANT dependency detail: vim-minimal
## hard-Requires vim-data (its runtime syntax/indent files), and vim-data is in
## turn Requirs'd by vim-common. So keeping a working `vi` means keeping BOTH
## vim-minimal AND vim-data; removing vim-data would drag vim-minimal out with
## it and leave no `vi`. We therefore remove only:
##   vim-enhanced (the `vim` editor), vim-common (shared vimscript), vim-filesystem
## and KEEP:
##   vim-minimal (provides /usr/bin/vi and `vi`), vim-data (its runtime)
## nano is also installed as a second editor, so the image always has one.

# Remove only names that are actually installed. dnf5 is a no-op for names that
# are not present, but the rpm -q filter below keeps the build log honest about
# what this image really dropped (and tolerates base-image drift).
DEBLOAT_MARIADB='mariadb-server mariadb mariadb-backup mariadb-errmsg
    mariadb-common mariadb-gssapi-server mariadb-cracklib-password-check
    mysql-selinux qt6-qtbase-mysql'

DEBLOAT_APPS='makemkv stress-ng virtualbox-guest-additions'

# vim: drop the full editor, keep the bare `vi`. vim-minimal and vim-data are
# intentionally NOT listed (see the note above) - they provide /usr/bin/vi.
DEBLOAT_VIM='vim-enhanced vim-common vim-filesystem'

debloat_pkgs=""
for debloat_group in "${DEBLOAT_MARIADB}" "${DEBLOAT_APPS}" "${DEBLOAT_VIM}"; do
    # shellcheck disable=SC2086  # intentional word-splitting of the package lists
    for pkg in ${debloat_group}; do
        if rpm -q "${pkg}" >/dev/null 2>&1; then
            debloat_pkgs+=" ${pkg}"
        fi
    done
done

if [[ -n "${debloat_pkgs// /}" ]]; then
    echo "Debloat: removing unused/duplicated packages:${debloat_pkgs}"
    # shellcheck disable=SC2086  # intentional word-splitting
    dnf5 -y --setopt=install_weak_deps=False remove ${debloat_pkgs}
else
    echo "Debloat: nothing from the removal set is installed; skipping"
fi

# The two removal passes above are the only ones that may touch credential
# storage; make sure neither of them dragged seahorse out with the GNOME apps
# (it is the only management UI for the keyring this image ships).
if ! rpm -q seahorse >/dev/null 2>&1; then
    echo "seahorse (the GNOME Keyring manager) was removed with the desktop packages" >&2
    exit 1
fi

### Remove Btrfs Assistant and the Snapper snapshot stack
##
## Bazzite ships Btrfs Assistant, a Qt GUI for Snapper, and pulls in snapper,
## snapper-libs and btrfsmaintenance through its weak dependencies. gregOS does
## not manage Btrfs snapshots: rollbacks are covered by rpm-ostree deployments,
## Nix generations, Flatpak's commit history and Snap revisions, all of which
## outlive image updates independently of the filesystem. btrfs-progs stays
## installed for manual subvolume work; only the snapshot management stack is
## removed.
##
## Btrfs Assistant is not a plain leaf in integration terms: Bazzite's Portal
## "Configure btrfs snapshots" entry and its ujust recipe drive
## /usr/libexec/bazzite-snapper-config, which ends by launching the removed GUI.
## Dropping only the RPM would leave a Portal entry and a ujust command that
## fail when used, so the whole surface goes:
##   1. the packages (btrfs-assistant, snapper, snapper-libs, btrfsmaintenance),
##   2. the Portal entry that offers snapshot configuration,
##   3. the ujust recipe that drives it,
##   4. the helper script that launches Btrfs Assistant.
##
## Every step tolerates base-image drift: uninstalled packages are skipped and
## the file edits only apply when their marker is present. The assertions at
## the end fail the build if any of it comes back through a base update.

btrfs_snapshot_pkgs=""
for btrfs_snapshot_pkg in btrfs-assistant snapper snapper-libs btrfsmaintenance; do
    if rpm -q "${btrfs_snapshot_pkg}" >/dev/null 2>&1; then
        btrfs_snapshot_pkgs+=" ${btrfs_snapshot_pkg}"
    fi
done

if [[ -n "${btrfs_snapshot_pkgs// /}" ]]; then
    echo "Removing Btrfs snapshot stack:${btrfs_snapshot_pkgs}"
    # shellcheck disable=SC2086  # intentional word-splitting of the list
    dnf5 -y --setopt=install_weak_deps=False remove ${btrfs_snapshot_pkgs}
else
    echo "No Btrfs snapshot packages are installed; skipping"
fi

# Bazzite's helper is image-owned (not part of an RPM) and is what launches the
# removed GUI after enabling snapshots.
rm -fv /usr/libexec/bazzite-snapper-config

# Bazzite Portal: drop the whole "Configure btrfs snapshots" item and its
# options. The item sits at the same list level as the other Portal entries
# (six spaces); matching stops at the next sibling item or section title.
if [[ -e /usr/share/yafti/yafti.yml ]] \
    && grep -q '^      - id: "snapper"$' /usr/share/yafti/yafti.yml; then
    awk '
        /^      - id: "/ {
            if ($0 ~ /^      - id: "snapper"$/) { skip = 1; next }
            skip = 0
        }
        /^  - title:/ { skip = 0 }
        !skip
    ' /usr/share/yafti/yafti.yml > /usr/share/yafti/yafti.yml.new
    mv /usr/share/yafti/yafti.yml.new /usr/share/yafti/yafti.yml
fi

# ujust: drop the configure-snapshots recipe, from its comment through the
# recipe body. The first top-level comment after the start marker is the next
# recipe, which is kept.
if [[ -e /usr/share/ublue-os/just/80-bazzite.just ]] \
    && grep -q '^configure-snapshots ' /usr/share/ublue-os/just/80-bazzite.just; then
    awk '
        /^# Configure snapshotting for \/var\/home$/ { skip = 1; next }
        skip && /^# / { skip = 0 }
        !skip
    ' /usr/share/ublue-os/just/80-bazzite.just > /usr/share/ublue-os/just/80-bazzite.just.new
    mv /usr/share/ublue-os/just/80-bazzite.just.new /usr/share/ublue-os/just/80-bazzite.just
fi

# Fail the build if the stack or its Bazzite integration comes back.
for btrfs_snapshot_pkg in btrfs-assistant snapper snapper-libs btrfsmaintenance; do
    if rpm -q "${btrfs_snapshot_pkg}" >/dev/null 2>&1; then
        echo "Btrfs snapshot package '${btrfs_snapshot_pkg}' is still installed" >&2
        exit 1
    fi
done

for btrfs_snapshot_file in \
    /usr/bin/btrfs-assistant \
    /usr/bin/btrfs-assistant-bin \
    /usr/bin/btrfs-assistant-launcher \
    /usr/share/applications/btrfs-assistant.desktop \
    /usr/libexec/bazzite-snapper-config; do
    if [[ -e "${btrfs_snapshot_file}" ]]; then
        echo "'${btrfs_snapshot_file}' is still present after the snapshot cleanup" >&2
        exit 1
    fi
done

# The CLI tools are intentionally kept for manual subvolume work.
if ! command -v btrfs >/dev/null 2>&1; then
    echo "btrfs-progs is missing after the snapshot cleanup" >&2
    exit 1
fi

if grep -q 'id: "snapper"' /usr/share/yafti/yafti.yml 2>/dev/null; then
    echo "Bazzite Portal still offers the removed Snapper snapshot configuration" >&2
    exit 1
fi
if grep -q 'btrfs-assistant' /usr/share/yafti/yafti.yml 2>/dev/null; then
    echo "Bazzite Portal still references Btrfs Assistant" >&2
    exit 1
fi
if grep -rq 'configure-snapshots' /usr/share/ublue-os/just/ 2>/dev/null; then
    echo "a ujust recipe still offers the removed Snapper snapshot setup" >&2
    exit 1
fi
if grep -rq 'btrfs-assistant' /usr/share/ublue-os/just/ 2>/dev/null; then
    echo "a ujust recipe still references Btrfs Assistant" >&2
    exit 1
fi

### Verify the XKB-only input setup
##
## The iBus stack is removed in the input-method section above. Three things
## have to hold afterwards:
##
##   1. no iBus package (daemon, toolkit module, engine or engine backend)
##      survives the removal - Bazzite's base ships the full set, and a partial
##      removal would leave modules that try to reach a daemon that is not
##      running,
##   2. the environment.d drop-in still carries the two toolkit variables, so
##      D-Bus-activated apps keep their local XKB composing (checked after
##      system_files is applied below),
##   3. the bare `vi` survives the vim debloat, and fcitx5 stays gone - gregOS
##      ships no input-method daemon at all, so no iBus or fcitx5 autostart can
##      race the compositor's keyboard layout.

for ibus_pkg in ibus ibus-libs ibus-panel ibus-setup python3-ibus \
                ibus-gtk3 ibus-gtk4 ibus-anthy ibus-anthy-python ibus-chewing \
                ibus-hangul ibus-libpinyin ibus-m17n ibus-typing-booster \
                anthy-unicode libchewing libhangul libpinyin libpinyin-data \
                m17n-db m17n-lib; do
    if rpm -q "${ibus_pkg}" >/dev/null 2>&1; then
        echo "iBus package '${ibus_pkg}' is still installed after the input-method cleanup" >&2
        exit 1
    fi
done

for ibus_file in /usr/bin/ibus-daemon /usr/sbin/ibus-daemon; do
    if [[ -e "${ibus_file}" ]]; then
        echo "'${ibus_file}' is still present after the input-method cleanup" >&2
        exit 1
    fi
done

if ! command -v vi >/dev/null 2>&1; then
    echo "the bare 'vi' editor is missing after the vim debloat" >&2
    exit 1
fi

for legacy_im_pkg in fcitx5 fcitx5-gtk fcitx5-qt fcitx5-configtool; do
    if rpm -q "${legacy_im_pkg}" >/dev/null 2>&1; then
        echo "legacy input-method package '${legacy_im_pkg}' is installed; gregOS ships no input-method daemon" >&2
        exit 1
    fi
done

### Credential storage: GNOME Keyring unlock through the PAM flow
##
## Applications such as Zed store their tokens through the freedesktop Secret
## Service (libsecret). Two things have to hold for them to stay silent:
##
##   1. org.freedesktop.secrets must be owned by gnome-keyring, and
##   2. that daemon must be the one that received the login password - the one
##      pam_gnome_keyring started and unlocked during the greetd PAM session.
##
## Measured on a real gregOS install, (2) is what breaks, and it broke in two
## steps (gnome-keyring 50.x, Fedora 44 base):
##
##   a. pam's gnome-keyring-daemon is an unsupervised child of the PAM session
##      (exec'd as "gnome-keyring-daemon --daemonize", no --control-directory,
##      no systemd unit - the packaged unit is disabled). When it dies - and it
##      does - the login keyring's unlock state dies with it. Nothing restarts
##      it and nothing re-supplies the password.
##   b. The next client activates org.freedesktop.secrets, which starts a FRESH
##      daemon with no password (the D-Bus activation line is just
##      "gnome-keyring-daemon --start --components=secrets"). That daemon has
##      no way to know the login password, so the login keyring stays locked and
##      every app that needs a secret shows an unlock prompt - exactly the
##      "auth is not passed to the keyring" symptom.
##
## The image previously addressed this by enabling gnome-keyring's systemd
## user units (socket + service with --control-directory), hoping the user
## manager would bind the control socket and carry the unlock. That turned out
## to be unreliable: the user manager starts as part of the same PAM
## conversation as the login itself, so on a real greeter login it is usually
## not up yet when the PAM hook runs - the PAM module then forks its own
## daemon into a directory the socket unit later fails to bind (unit goes
## FAILED and drags the service down with its Requires=), and at other timings
## the socket-connected daemon never ends up owning the keyring. The result
## was the password prompt at every first login - the very symptom this was
## supposed to fix - now with more moving parts.
##
## The design this image ships instead is the packaged, upstream-blessed PAM
## flow, which the daemon's own source describes ("the strange world of PAM"):
##
##   - the auth hook (pam_gnome_keyring.so, no arguments) stashes the login
##     password in the PAM handle; the session hook (with auto_start) delivers
##     it: it connects to the daemon's control socket if one exists, otherwise
##     it forks `gnome-keyring-daemon --daemonize --login` (reads the password
##     from stdin, unlocks/creates the login keyring) and registers
##     GNOME_KEYRING_CONTROL in the PAM environment.
##   - the packaged systemd user units stay DISABLED. gnome-keyring 51.x
##     (Fedora 45) also carries the upstream fixes for the Secret Service
##     crash that had motivated the supervision in the first place, and a
##     supervised restart would never re-supply the login password anyway.
##   - the session keeps that PAM-started daemon: the first in-session client
##     asking for the Secret Service triggers the D-Bus activation file
##     (Exec=/usr/bin/gnome-keyring-daemon --start --foreground
##     --components=secrets), whose --start mode *discovers the running
##     daemon* through $GNOME_KEYRING_CONTROL / %t/keyring/control, forwards
##     the session environment (including the session bus address) to it, and
##     the daemon then claims org.freedesktop.secrets itself. Unlocked keyring
##     and its owner are the same process, no systemd involvement.
##   - keep gcr3's gcr-prompter available: the dialog shown when a prompt
##     really is needed. Fedora ships it as "gcr3" (gcr4 is a different
##     package and does not provide it).
##   - drop the KDE credential stack's leftovers so nothing can ever claim
##     org.freedesktop.secrets behind the keyring's back (the pattern cleanup
##     above removes them).
##
## The assertions below therefore verify the whole chain ships intact instead
## of wiring anything up: the runtime driver is exactly what upstream ships.

# The daemon, the PAM module, the prompter and the D-Bus activation files are
# one release; check all four so any packaging change fails the build here
# instead of surfacing as a locked keyring at login.
for keyring_pkg in gnome-keyring gnome-keyring-pam gcr3; do
    if ! rpm -q "${keyring_pkg}" >/dev/null 2>&1; then
        echo "keyring package '${keyring_pkg}' is missing" >&2
        exit 1
    fi
done

if [[ ! -x /usr/bin/gnome-keyring-daemon ]]; then
    echo "gnome-keyring-daemon binary is missing (gnome-keyring incomplete)" >&2
    exit 1
fi

if [[ ! -e /usr/lib64/security/pam_gnome_keyring.so ]]; then
    echo "pam_gnome_keyring.so is missing (gnome-keyring-pam incomplete)" >&2
    exit 1
fi

for keyring_file in \
    /usr/share/dbus-1/services/org.freedesktop.secrets.service \
    /usr/libexec/gcr-prompter \
    /usr/share/dbus-1/services/org.gnome.keyring.PrivatePrompter.service \
    /usr/share/dbus-1/services/org.gnome.keyring.SystemPrompter.service; do
    if [[ ! -e "${keyring_file}" ]]; then
        echo "keyring support file is missing: ${keyring_file}" >&2
        exit 1
    fi
done

# Fail the build if a future greetd package drops the existing PAM hooks;
# installing the module alone would then no longer unlock/start the keyring.
# Fedora 45 moved greetd's PAM file to /usr/lib/pam.d/greetd (F44 shipped it
# at /etc/pam.d/greetd); pam resolves /etc/pam.d first and falls back to the
# /usr/lib copy, so follow the same precedence and check whichever exists.
greetd_pam_file=/etc/pam.d/greetd
if [[ ! -e "/etc/pam.d/greetd" ]]; then
    greetd_pam_file=/usr/lib/pam.d/greetd
fi
if ! grep -Eq '^-?auth[[:space:]]+optional[[:space:]]+pam_gnome_keyring\.so([[:space:]]|$)' "${greetd_pam_file}" \
    || ! grep -Eq '^-?session[[:space:]]+optional[[:space:]]+pam_gnome_keyring\.so[[:space:]]+auto_start([[:space:]]|$)' "${greetd_pam_file}"; then
    echo "Fedora greetd PAM configuration (${greetd_pam_file}) is missing the GNOME Keyring hooks" >&2
    exit 1
fi

### Apply image-owned files after RPM transactions
##
## Package installs can create or replace files under /usr and /etc. Apply
## system_files afterwards so gregOS defaults and unit overrides win.

cp -avf "/ctx/system_files"/. /

# The environment.d drop-in is the one channel that reaches systemd/D-Bus
# activated apps (see the "systemd/D-Bus activated apps" paragraph in the
# input-method section above). It is applied from system_files with the copy
# above, so this is the first point where it can be verified at all. Fail the
# build if it is missing or incomplete: a future cleanup that removes the file
# silently re-opens the "dead keys broken in every DBusActivatable=true app
# opened from a file manager" bug, while the session looks fine. Check the
# file AND its two assignments, since churn inside the file is just as silent
# as the file itself going away.
if [[ ! -e /usr/lib/environment.d/10-gregos-im.conf ]]; then
    echo "input-method environment.d drop-in (system_files/usr/lib/environment.d/10-gregos-im.conf) is missing from the build root" >&2
    exit 1
fi

for im_env_assignment in GTK_IM_MODULE=simple QT_IM_MODULE=compose; do
    if ! grep -qF "${im_env_assignment}" /usr/lib/environment.d/10-gregos-im.conf; then
        echo "'${im_env_assignment}' is missing from /usr/lib/environment.d/10-gregos-im.conf" >&2
        exit 1
    fi
done

# Flatpaks do not inherit the session or user-manager environment, so the
# system-wide override is their only channel for the same toolkit contexts.
# Verify it in the build root too: dropping it silently re-opens dead keys in
# every Flatpak while native apps keep working.
if [[ ! -e /etc/flatpak/overrides/global ]]; then
    echo "Flatpak global override (system_files/etc/flatpak/overrides/global) is missing from the build root" >&2
    exit 1
fi

for im_env_assignment in GTK_IM_MODULE=simple QT_IM_MODULE=compose; do
    if ! grep -qF "${im_env_assignment}" /etc/flatpak/overrides/global; then
        echo "'${im_env_assignment}' is missing from /etc/flatpak/overrides/global" >&2
        exit 1
    fi
done

### Verify the shipped kernel arguments (bootc kargs.d)
##
## system_files carries three drop-ins under /usr/lib/bootc/kargs.d/ that bootc
## applies when it creates or updates this image's deployment:
##
##   10-gregos-eac2.toml    EasyAntiCheat 2 for Linux baseline: kernel lockdown,
##                          kexec disabled, IOMMU enabled and passthrough
##                          disabled. These are also what EAC looks for, so a
##                          deployment without them cannot run EAC2 games.
##   20-gregos-zswap.toml   zswap tuning (see the zswap section above).
##   30-gregos-gaming.toml  x86 gaming tweaks (split_lock_detect, UMIP).
##
## bootc reads these files when it creates a deployment (bootc install for
## disk/ISO images, bootc switch --mutate-in-place from the ISO kickstart, and
## bootc upgrade, which diffs them against the previous image while preserving
## machine-local kernel arguments). `rpm-ostree upgrade`, Bazzite's other update
## path, does not read them at all: it carries the previous deployment's kernel
## command line forward. The reconciler below closes that gap. The `bootc
## container lint` step at the end of the Containerfile already fails the build
## on malformed TOML; what no step checks until now is that the files are still
## there and still carry the arguments they are supposed to. Fail the build so a
## future cleanup or rename cannot silently drop anti-cheat requirements or the
## zswap/gaming tweaks. Each match is made against the quoted array entry, so
## extra commentary in the files cannot gracefully satisfy a check.

for kargs_file in 10-gregos-eac2.toml 20-gregos-zswap.toml 30-gregos-gaming.toml; do
    if [[ ! -e "/usr/lib/bootc/kargs.d/${kargs_file}" ]]; then
        echo "bootc kargs.d drop-in '${kargs_file}' is missing" >&2
        exit 1
    fi
done

for eac2_karg in lockdown=integrity sysctl.kernel.kexec_load_disabled=1 \
                 intel_iommu=on amd_iommu=on iommu.passthrough=0; do
    if ! grep -qF "\"${eac2_karg}\"" /usr/lib/bootc/kargs.d/10-gregos-eac2.toml; then
        echo "EAC2 kernel argument '${eac2_karg}' is missing from /usr/lib/bootc/kargs.d/10-gregos-eac2.toml" >&2
        exit 1
    fi
done

for zswap_karg in zswap.enabled=1 zswap.shrinker_enabled=1 zswap.compressor=zstd \
                  zswap.max_pool_percent=25 zswap.zpool=zsmalloc; do
    if ! grep -qF "\"${zswap_karg}\"" /usr/lib/bootc/kargs.d/20-gregos-zswap.toml; then
        echo "zswap kernel argument '${zswap_karg}' is missing from /usr/lib/bootc/kargs.d/20-gregos-zswap.toml" >&2
        exit 1
    fi
done

# x86-specific parameters are skipped by the TOML itself on other architectures;
# the drop-in and its entries are still required to ship.
for gaming_karg in split_lock_detect=off clearcpuid=umip; do
    if ! grep -qF "\"${gaming_karg}\"" /usr/lib/bootc/kargs.d/30-gregos-gaming.toml; then
        echo "gaming kernel argument '${gaming_karg}' is missing from /usr/lib/bootc/kargs.d/30-gregos-gaming.toml" >&2
        exit 1
    fi
done

### Reconcile kernel arguments on rpm-ostree-updated deployments
##
## bootc's kargs.d diff has one blind spot: it compares the booted image's
## kargs.d with the new image's kargs.d, not with the actual /proc/cmdline. A
## deployment updated by `rpm-ostree upgrade` keeps its old command line; the
## new image's kargs.d then sits in /usr without the arguments having reached
## the bootloader. Because a later bootc deployment sees the same kargs.d on
## both sides, it computes an empty diff and never adds them. That is how
## iommu.passthrough=0 was lost from the EAC2 baseline on an already-installed
## system even though the file shipped in its image.
##
## gregos-kargs-apply.timer runs shortly after boot and stages any declared
## argument missing from /proc/cmdline through `rpm-ostree kargs`, preserving
## machine-local arguments. A timer, rather than an early service, keeps staging
## off the boot path. The helper leaves an already-staged deployment alone and
## never reboots by itself. It is Python (tomllib), like the other runtime
## helpers, and honours match-architectures exactly like bootc.

for kargs_apply_file in \
    /usr/libexec/gregos/kargs-apply \
    /usr/lib/systemd/system/gregos-kargs-apply.service \
    /usr/lib/systemd/system/gregos-kargs-apply.timer; do
    if [[ ! -e "${kargs_apply_file}" ]]; then
        echo "kernel argument reconciliation file is missing: ${kargs_apply_file}" >&2
        exit 1
    fi
done

if [[ ! -x /usr/libexec/gregos/kargs-apply ]]; then
    echo "the kernel argument reconciliation helper is not executable" >&2
    exit 1
fi

if ! PYTHONPYCACHEPREFIX=/tmp/gregos-pycache PYTHONDONTWRITEBYTECODE=1 \
    python3 -m py_compile /usr/libexec/gregos/kargs-apply; then
    echo "the kernel argument reconciliation helper has a Python syntax error" >&2
    exit 1
fi

for kargs_service_setting in \
    'ExecStart=/usr/libexec/gregos/kargs-apply' \
    'ConditionPathExists=/run/ostree-booted' \
    'ConditionPathExists=/usr/bin/rpm-ostree'; do
    if ! grep -qxF "${kargs_service_setting}" /usr/lib/systemd/system/gregos-kargs-apply.service; then
        echo "'${kargs_service_setting}' is missing from gregos-kargs-apply.service" >&2
        exit 1
    fi
done

if ! grep -qxF 'Unit=gregos-kargs-apply.service' /usr/lib/systemd/system/gregos-kargs-apply.timer; then
    echo "gregos-kargs-apply.timer does not start gregos-kargs-apply.service" >&2
    exit 1
fi

# Exercise the helper with a temporary kargs.d, cmdline and fake rpm-ostree, so
# a parser or matching regression fails the build instead of silently leaving an
# EAC2 argument off the kernel command line. The fake records the kargs call and
# reports an idle deployment.
kargs_apply_test="$(mktemp -d)"
mkdir -p "${kargs_apply_test}/kargs.d"
cat > "${kargs_apply_test}/kargs.d/10-test.toml" <<'EOF'
kargs = ["lockdown=integrity", "iommu.passthrough=0", "quiet rhgb"]
EOF
cat > "${kargs_apply_test}/kargs.d/20-other-arch.toml" <<'EOF'
kargs = ["skipped=1"]
match-architectures = ["aarch64"]
EOF
cat > "${kargs_apply_test}/rpm-ostree" <<'EOF'
#!/bin/bash
if [[ "$1" == status ]]; then
    printf '%s\n' '{"deployments":[{"staged":false}]}'
    exit 0
fi
printf '%s\n' "$*" >> "${GREGOS_TEST_LOG}"
EOF
chmod +x "${kargs_apply_test}/rpm-ostree"
printf 'lockdown=integrity quiet rhgb\n' > "${kargs_apply_test}/cmdline"

GREGOS_TEST_LOG="${kargs_apply_test}/calls" \
GREGOS_KARGS_NO_NOTIFY=1 \
GREGOS_KARGS_DIR="${kargs_apply_test}/kargs.d" \
GREGOS_CMDLINE="${kargs_apply_test}/cmdline" \
GREGOS_RPM_OSTREE="${kargs_apply_test}/rpm-ostree" \
GREGOS_ARCH=x86_64 \
    python3 /usr/libexec/gregos/kargs-apply > "${kargs_apply_test}/output" 2>&1

if [[ ! -e "${kargs_apply_test}/calls" ]] || ! grep -qxF \
    'kargs --unchanged-exit-77 --append-if-missing=iommu.passthrough=0' \
    "${kargs_apply_test}/calls"; then
    echo "the kernel argument helper did not stage the missing IOMMU argument" >&2
    cat "${kargs_apply_test}/output" >&2
    exit 1
fi
if grep -qF 'skipped=1' "${kargs_apply_test}/output" "${kargs_apply_test}/calls"; then
    echo "the kernel argument helper ignored match-architectures" >&2
    exit 1
fi

printf 'lockdown=integrity iommu.passthrough=0 quiet rhgb\n' > "${kargs_apply_test}/cmdline"
rm -f "${kargs_apply_test}/calls"
GREGOS_TEST_LOG="${kargs_apply_test}/calls" \
GREGOS_KARGS_NO_NOTIFY=1 \
GREGOS_KARGS_DIR="${kargs_apply_test}/kargs.d" \
GREGOS_CMDLINE="${kargs_apply_test}/cmdline" \
GREGOS_RPM_OSTREE="${kargs_apply_test}/rpm-ostree" \
GREGOS_ARCH=x86_64 \
    python3 /usr/libexec/gregos/kargs-apply > "${kargs_apply_test}/output" 2>&1

if [[ -e "${kargs_apply_test}/calls" ]]; then
    echo "the kernel argument helper staged arguments that were already present" >&2
    exit 1
fi
rm -rf "${kargs_apply_test}"

### GPU-variant configuration
##
## The image is built from one of three Bazzite bases, selected with the
## BASE_IMAGE build argument (wired through the Containerfile and Justfile,
## and set per-matrix-entry in build.yml):
##
##   ghcr.io/ublue-os/bazzite:stable            standard AMD/Intel image
##   ghcr.io/ublue-os/bazzite-nvidia:stable     proprietary NVIDIA driver
##   ghcr.io/ublue-os/bazzite-nvidia-open:stable open NVIDIA kernel modules
##
## gregOS-nova is built from the standard base too, so the matrix also passes
## IMAGE_VARIANT (standard, nvidia, nvidia-open or nova). Most of this script
## is identical for every variant; the differences are the shader-cache
## variable (Mesa vs the NVIDIA driver read different variables), the "limit
## free buffer pool" application profile for niri on the NVIDIA bases, and the
## open-stack validation plus GSP kernel argument on gregOS-nova. Detection of
## the NVIDIA bases stays by base-image name so each variant is reproducible
## and cannot be guessed wrong from the runtime package set.

# __GL_SHADER_DISK_CACHE_SIZE is documented in bytes, so 10 GB is spelled out
# exactly; the Mesa default below accepts the "10G" suffix shorthand.
shader_cache_line="DefaultEnvironment=MESA_SHADER_CACHE_MAX_SIZE=10G"
shader_cache_comment="# gregOS: cap Mesa's on-disk compiled-shader cache at ~10 GB"

# gregOS-nova is defined by the absence of the proprietary stack. Catching a
# wrong base here keeps a misconfigured matrix entry from publishing an image
# whose name promises an open stack it does not contain.
if [[ "${image_variant}" == "nova" && "${BASE_IMAGE:-}" == *nvidia* ]]; then
    echo "gregOS-nova must be built from the standard Bazzite base, not ${BASE_IMAGE}" >&2
    exit 1
fi

if [[ "${BASE_IMAGE:-}" == *nvidia* ]]; then
    echo "NVIDIA base image detected (${BASE_IMAGE}): applying NVIDIA configuration"

    shader_cache_line="DefaultEnvironment=__GL_SHADER_DISK_CACHE_SIZE=10737418240"
    shader_cache_comment="# gregOS: cap the NVIDIA driver's on-disk shader cache at ~10 GB"

    # NVIDIA's wayland fix for compositors: bound the free-buffer pool so
    # niri behaves with the driver's GL stack (upstream-recommended profile,
    # keyed on the compositor's process name). The directory is created by
    # the nvidia driver packages, but mkdir keeps this self-contained.
    mkdir -p /etc/nvidia/nvidia-application-profiles-rc.d
    cat > /etc/nvidia/nvidia-application-profiles-rc.d/50-limit-free-buffer-pool-in-wayland-compositors.json <<'EOF'
{
    "rules": [
        {
            "pattern": {
                "feature": "procname",
                "matches": "niri"
            },
            "profile": "Limit Free Buffer Pool On Wayland Compositors"
        }
    ],
    "profiles": [
        {
            "name": "Limit Free Buffer Pool On Wayland Compositors",
            "settings": [
                {
                    "key": "GLVidHeapReuseRatio",
                    "value": 0
                }
            ]
        }
    ]
}
EOF

    # Nix applications find the host driver trees at /run/opengl-driver and
    # /run/opengl-driver-32 through their own RUNPATH. Do not set
    # __GLX_VENDOR_LIBRARY_NAME or any loader variable system-wide: libglvnd
    # queries the X server's GLX vendor, and forcing a vendor here would apply
    # to host applications too. The bundle checks below ensure the NVIDIA
    # vendor libraries and descriptors are present where Nix looks.
fi

### Open-source NVIDIA stack (gregOS-nova)
##
## gregOS-nova is built from the same standard Bazzite base as gregOS and
## deliberately ships no NVIDIA proprietary driver or userspace library. The
## NVIDIA GPU stack is:
##
##   nouveau + GSP firmware   the open kernel driver for Turing (GTX 16xx /
##                            RTX 20xx) and newer. GSP is required for
##                            reclocking and for the interface NVK uses.
##   Mesa NVK                 the conformant open-source Vulkan 1.4 driver for
##                            NVIDIA GPUs.
##   Mesa Zink                OpenGL 4.6 layered over NVK. Mesa uses NVK+Zink
##                            by default for Turing and newer since 25.1.
##
## NOVA (nova-core + nova-drm), the upstream Rust driver intended to replace
## nouveau on GSP hardware, is not usable yet: nova-core is upstream, but
## nova-drm is still a work-in-progress skeleton (its Kconfig says it may not
## be functional) and Fedora's kernel does not build the modules. This variant
## therefore runs the open stack that works today - the same kernel and
## userspace interface NOVA is being built to serve. When nova-drm becomes
## functional and Fedora enables it, this variant picks it up through the
## kernel without a userspace change; the name records that target.
##
## Only Turing and newer have the GSP that both the current nouveau path and
## NOVA require. The build validates the whole open stack so a base-image
## change cannot silently leave the image without accelerated graphics.
if [[ "${image_variant}" == "nova" ]]; then
    echo "Open-source NVIDIA variant: validating nouveau + GSP + Mesa NVK"
    echo "NOVA itself is not usable yet; this image ships nouveau GSP + NVK, the stack nova-drm will replace"

    # GSP firmware is what brings up Turing+ GPUs under nouveau and what NOVA
    # will boot. Install it explicitly (the standard base already carries it)
    # so a slimmer future base cannot leave the GPU unaccelerated. The Mesa
    # packages are pinned for the same reason: NVK is the Vulkan driver and
    # nouveau_dri/zink_dri are the DRI drivers.
    dnf5 install -y nvidia-gpu-firmware mesa-vulkan-drivers mesa-dri-drivers

    for nova_package in nvidia-gpu-firmware mesa-vulkan-drivers mesa-dri-drivers; do
        if ! rpm -q "${nova_package}" >/dev/null 2>&1; then
            echo "required open NVIDIA package '${nova_package}' is missing after installation" >&2
            exit 1
        fi
    done

    # No proprietary NVIDIA package may be present. nvidia-gpu-firmware is a
    # firmware package, not a driver, and is required above.
    proprietary_nvidia="$(
        rpm -qa --qf '%{NAME}\n' \
            | grep -E '^(nvidia$|nvidia-|akmod-nvidia|kmod-nvidia|xorg-x11-drv-nvidia)' \
            | grep -v '^nvidia-gpu-firmware$' \
            | sort -u || true
    )"
    if [[ -n "${proprietary_nvidia}" ]]; then
        echo "gregOS-nova must not contain proprietary NVIDIA packages:" >&2
        printf '%s\n' "${proprietary_nvidia}" >&2
        exit 1
    fi

    # The userspace half of the open stack. nouveau_dri and zink_dri are
    # symlinks to Mesa's shared libdril_dri in current Fedora, so check that
    # the resolved target exists as well.
    for nova_file in \
        /usr/lib64/libvulkan_nouveau.so \
        /usr/share/vulkan/icd.d/nouveau_icd.x86_64.json \
        /usr/lib64/dri/nouveau_dri.so \
        /usr/lib64/dri/zink_dri.so; do
        if [[ ! -e "${nova_file}" ]]; then
            echo "open NVIDIA userspace file is missing: ${nova_file}" >&2
            exit 1
        fi
    done

    if ! compgen -G '/usr/lib/firmware/nvidia/*/gsp/gsp-*.bin*' >/dev/null; then
        echo "no GSP firmware found under /usr/lib/firmware/nvidia" >&2
        exit 1
    fi

    # Force the GSP path explicitly. Linux 6.18+ already defaults to GSP on
    # Turing/Ampere (and Ada+ already did), but GSP is the supported path for
    # NVK on Turing and newer and it is what nova-drm requires, so pin the
    # behavior instead of relying on a kernel default that may change. Pre-GSP
    # GPUs are outside this variant's supported range (Turing+), matching the
    # other open-NVIDIA images.
    install -d /usr/lib/bootc/kargs.d
    cat > /usr/lib/bootc/kargs.d/40-gregos-nova-gsp.toml <<'EOF'
# gregOS-nova: boot nouveau on GSP firmware. GSP is the supported path for
# NVK on Turing and newer, and it is what the future nova-drm driver uses.
kargs = [
  "nouveau.config=NvGspRm=1",
]
EOF

    if ! grep -qF '"nouveau.config=NvGspRm=1"' /usr/lib/bootc/kargs.d/40-gregos-nova-gsp.toml; then
        echo "the gregOS-nova GSP kernel argument is missing from its kargs.d drop-in" >&2
        exit 1
    fi

    # A deployment rebased from a proprietary variant could still carry the
    # legacy vendor override in /etc; remove it so every process selects the
    # GLX vendor from the running server.
    sed -i '/^__GLX_VENDOR_LIBRARY_NAME=nvidia$/d' /etc/environment 2>/dev/null || true
    rm -f /usr/lib/environment.d/20-gregos-nix-nvidia.conf
fi

# Rewrite the shipped drop-in with the variant-correct variable. It is
# propagated through systemd's DefaultEnvironment, so every service inherits
# it - including greetd -> the Noctalia greeter -> the niri session -> every
# app launched inside it.
cat > /usr/lib/systemd/system.conf.d/99-gregos-shader-cache.conf <<EOF
${shader_cache_comment}
#
# Propagated through systemd's DefaultEnvironment, so every service inherits
# it - including greetd -> the Noctalia greeter -> the niri session -> every
# app launched inside it.
${shader_cache_line}
EOF


### Deploy the shipped niri + Noctalia configuration
##
##  - /etc/niri/ holds the canonical, image-managed compositor configuration
##  - /usr/share/niri/defaults/config.kdl is the small per-user wrapper
##  - /etc/skel and the boot seeder put the wrapper in user homes; the seeder
##    migrates only unmodified configs from older gregOS images
##  - Noctalia's TOML defaults are seeded only when the user has no copy

mkdir -p /etc/niri /usr/share/gregos/niri /usr/share/gregos/noctalia
cp -avf /ctx/dotfiles/niri/. /usr/share/gregos/niri/
cp -avf /ctx/dotfiles/niri/. /etc/niri/
cp -avf /ctx/dotfiles/noctalia/. /usr/share/gregos/noctalia/

mkdir -p /etc/skel/.config/niri /etc/skel/.config/noctalia
cp -avf /usr/share/niri/defaults/config.kdl /etc/skel/.config/niri/config.kdl
cp -avf /ctx/dotfiles/niri/noctalia.kdl /etc/skel/.config/niri/noctalia.kdl
cp -avf /ctx/dotfiles/noctalia/. /etc/skel/.config/noctalia/

# Validate both the system config and the per-user wrapper, including includes.
niri validate -c /etc/niri/config.kdl
niri validate -c /usr/share/niri/defaults/config.kdl

# Fail the build if the session resume wiring ever goes missing. The restore
# entry has to be the last spawn-at-startup of the shipped config, the
# session-actions file has to carry all three overrides (with their fallbacks,
# so the action still happens if the save fails), the compositor's own
# session-ending binds and the power button have to be wired, and logind has
# to stay out of the way: a dropped piece silently reverts that path to its
# plain behavior, and sessions then end without a niri-resume snapshot while
# the restore still runs at startup.
if ! grep -qF 'spawn-at-startup "niri-resume" "restore"' /etc/niri/config.kdl; then
    echo "niri-resume restore is missing from the shipped niri config" >&2
    exit 1
fi

if ! grep -qF 'spawn-at-startup "/usr/libexec/gregos/niri-session-scope" "noctalia"' /etc/niri/config.kdl; then
    echo "noctalia is missing from the shipped niri config" >&2
    exit 1
fi

# The session shell and the other session components must start through
# niri-session-scope so they run in session.slice (no oomd kill). Leaving one
# bare in spawn-at-startup would put it back in app.slice under oomd's memory
# pressure kill.
for session_scope_entry in \
    '"/usr/libexec/xdg-desktop-portal"' \
    '"/usr/libexec/xdg-desktop-portal-gtk"' \
    '"/usr/libexec/gregos/niri-display-setup"' \
    '"noctalia"'; do
    if ! grep -qF "spawn-at-startup \"/usr/libexec/gregos/niri-session-scope\" ${session_scope_entry}" /etc/niri/config.kdl; then
        echo "session component ${session_scope_entry} is not started through niri-session-scope in the shipped niri config" >&2
        exit 1
    fi
done

if [[ "$(grep -n 'spawn-at-startup "niri-resume" "restore"' /etc/niri/config.kdl | head -1 | cut -d: -f1)" \
      -le "$(grep -n 'spawn-at-startup "/usr/libexec/gregos/niri-session-scope" "noctalia"' /etc/niri/config.kdl | head -1 | cut -d: -f1)" ]]; then
    echo "niri-resume restore must be spawned after noctalia in the shipped niri config" >&2
    exit 1
fi

# Session OOM protection. systemd-oomd's Fedora defaults arm
# ManagedOOMMemoryPressure=kill on every user slice; session.slice must stay
# out of that set, and niri-session-scope must keep placing the session
# components inside session.slice. Losing either puts the compositor, the shell
# or a portal back in oomd's kill list.
oomd_slice_dropin=/usr/lib/systemd/user/session.slice.d/50-gregos-oomd.conf
if [[ ! -e "${oomd_slice_dropin}" ]]; then
    echo "session.slice oomd drop-in is missing: ${oomd_slice_dropin}" >&2
    exit 1
fi
if ! grep -qxF 'ManagedOOMMemoryPressure=auto' "${oomd_slice_dropin}"; then
    echo "'ManagedOOMMemoryPressure=auto' is missing from ${oomd_slice_dropin}" >&2
    exit 1
fi

session_scope_helper=/usr/libexec/gregos/niri-session-scope
if [[ ! -x "${session_scope_helper}" ]]; then
    echo "niri-session-scope helper is missing or not executable: ${session_scope_helper}" >&2
    exit 1
fi
if ! bash -n "${session_scope_helper}"; then
    echo "niri-session-scope helper has a shell syntax error" >&2
    exit 1
fi
for session_scope_setting in \
    'systemd-run --user --scope' \
    '--property=Slice=session.slice' \
    '--property=ManagedOOMPreference=avoid' \
    '--property=OOMPolicy=continue'; do
    if ! grep -qF -- "${session_scope_setting}" "${session_scope_helper}"; then
        echo "'${session_scope_setting}' is missing from niri-session-scope" >&2
        exit 1
    fi
done

# The base image ships the Fedora oomd drop-ins this override relies on. If a
# base update ever stops arming the user slices, this assertion fails so the
# session protection is reviewed together with the oomd defaults.
for oomd_base_file in \
    /usr/lib/systemd/user/slice.d/10-oomd-per-slice-defaults.conf \
    /usr/lib/systemd/user/session.slice.d/50-gregos-oomd.conf; do
    if [[ ! -e "${oomd_base_file}" ]]; then
        echo "oomd configuration file is missing: ${oomd_base_file}" >&2
        exit 1
    fi
done
if ! grep -qxF 'ManagedOOMMemoryPressure=kill' \
    /usr/lib/systemd/user/slice.d/10-oomd-per-slice-defaults.conf; then
    echo "the Fedora oomd per-slice defaults no longer arm the user slices" >&2
    exit 1
fi

# niri's hardcoded power key handling (suspend through a logind inhibitor)
# runs before configured binds, so without this flag the XF86PowerOff bind
# below would never fire and the power button would suspend instead.
if ! grep -qF 'disable-power-key-handling' /etc/niri/config.kdl; then
    echo "disable-power-key-handling is missing from the shipped niri config" >&2
    exit 1
fi

# Direct scanout makes some fullscreen games clamp their frame rate to the
# monitor's refresh rate. The shipped config disables it; keep it that way so
# the gaming workaround does not disappear with a config edit.
if ! grep -qF 'disable-direct-scanout' /etc/niri/config.kdl; then
    echo "disable-direct-scanout is missing from the shipped niri config" >&2
    exit 1
fi

# Hover focus is part of the shipped input defaults. Keep the no-scroll limit
# with it: without max-scroll-amount, hovering a partially visible window
# scrolls the workspace, which is not what the image configures.
if ! grep -qF 'focus-follows-mouse max-scroll-amount="0%"' /etc/niri/config.kdl; then
    echo "focus-follows-mouse with max-scroll-amount=\"0%\" is missing from the shipped niri config" >&2
    exit 1
fi

# Dead keys have to keep working without an input-method daemon: niri's
# environment must point GTK and Qt at their built-in XKB compose contexts,
# and the old iBus autostart (or an XMODIFIERS pointing at a daemon that no
# longer exists) must not come back through a config update.
if ! grep -qF 'GTK_IM_MODULE "simple"' /etc/niri/config.kdl \
    || ! grep -qF 'QT_IM_MODULE "compose"' /etc/niri/config.kdl; then
    echo "the XKB input-context variables are missing from the shipped niri config" >&2
    exit 1
fi

if grep -qF -e 'spawn-at-startup "ibus-daemon"' \
    -e 'GTK_IM_MODULE "ibus"' \
    -e 'QT_IM_MODULE "ibus"' \
    -e 'XMODIFIERS "@im=ibus"' /etc/niri/config.kdl; then
    echo "the shipped niri config still references the removed iBus stack" >&2
    exit 1
fi

for session_bind in 'Mod+Shift+E { spawn-sh "niri-resume save-quit' \
                    'Ctrl+Alt+Delete { spawn-sh "niri-resume save-quit' \
                    'XF86PowerOff allow-when-locked=true { spawn-sh "niri-resume save-shutdown'; do
    if ! grep -qF "${session_bind}" /etc/niri/config.kdl; then
        echo "session-ending bind is missing from the shipped niri config: ${session_bind}" >&2
        exit 1
    fi
done

if [[ ! -e /etc/systemd/logind.conf.d/10-gregos-power-button.conf ]]; then
    echo "logind power button drop-in is missing from the build root" >&2
    exit 1
fi
if ! grep -qF 'HandlePowerKey=ignore' /etc/systemd/logind.conf.d/10-gregos-power-button.conf \
    || ! grep -qF 'HandlePowerKeyLongPress=poweroff' /etc/systemd/logind.conf.d/10-gregos-power-button.conf; then
    echo "logind power button drop-in does not ignore short presses / power off on long press" >&2
    exit 1
fi

for noctalia_actions_file in /usr/share/gregos/noctalia/15-gregos-session-actions.toml \
                             /etc/skel/.config/noctalia/15-gregos-session-actions.toml; do
    if [[ ! -e "${noctalia_actions_file}" ]]; then
        echo "Noctalia session actions file is missing: ${noctalia_actions_file}" >&2
        exit 1
    fi
    for session_command in 'niri-resume save-quit || niri msg action quit' \
                           'niri-resume save-reboot || systemctl reboot' \
                           'niri-resume save-shutdown || systemctl poweroff'; do
        if ! grep -qF "${session_command}" "${noctalia_actions_file}"; then
            echo "'${session_command}' is missing from ${noctalia_actions_file}" >&2
            exit 1
        fi
    done
done

# The bar, dock and idle defaults are a separate install-if-missing file so
# existing homes receive them on rebase (10-gregos-defaults.toml is never
# replaced). Keep the reference top-bar layout and widget settings, the idle
# timers and the floating, non-reserving dock with smart auto-hide in both
# copies. The phone-connect widget is user-installed and must stay out of the
# image.
for noctalia_shell_file in /usr/share/gregos/noctalia/11-gregos-shell-defaults.toml \
                           /etc/skel/.config/noctalia/11-gregos-shell-defaults.toml; do
    if [[ ! -e "${noctalia_shell_file}" ]]; then
        echo "Noctalia shell defaults file is missing: ${noctalia_shell_file}" >&2
        exit 1
    fi
    for shell_default in 'position = "top"' \
                         'center = [ "clock", "media" ]' \
                         'display_mode = "graphic"' \
                         'show_label = false' \
                         'hide_label_when_muted = true' \
                         'reserve_space = false' \
                         'smart_auto_hide = true' \
                         'timeout = 420' 'timeout = 480' 'timeout = 900'; do
        # Nested TOML tables indent their keys (the idle timeouts are under
        # [idle.behavior.*]), so strip leading whitespace before the exact
        # line match instead of requiring every key to start in column zero.
        if ! sed 's/^[[:space:]]*//' "${noctalia_shell_file}" \
            | grep -qxF "${shell_default}"; then
            echo "'${shell_default}' is missing from ${noctalia_shell_file}" >&2
            exit 1
        fi
    done
    if grep -qF 'type = "icefish/phone-connect:bar"' "${noctalia_shell_file}"; then
        echo "the user-installed phone-connect widget leaked into ${noctalia_shell_file}" >&2
        exit 1
    fi
done

# Lock-screen fingerprint support is another install-if-missing default so
# existing homes receive it on rebase. Noctalia's GUI state still wins.
for noctalia_fingerprint_file in /usr/share/gregos/noctalia/12-gregos-fingerprint.toml \
                                 /etc/skel/.config/noctalia/12-gregos-fingerprint.toml; do
    if [[ ! -e "${noctalia_fingerprint_file}" ]]; then
        echo "Noctalia fingerprint defaults file is missing: ${noctalia_fingerprint_file}" >&2
        exit 1
    fi
    if ! sed 's/^[[:space:]]*//' "${noctalia_fingerprint_file}" \
        | grep -qxF 'fingerprint = true'; then
        echo "lock-screen fingerprint is not enabled in ${noctalia_fingerprint_file}" >&2
        exit 1
    fi
done

# The image must not pin Niri theme colors: Noctalia's default theme applies
# until the user picks one, and its niri template writes the colors into the
# user's own include.
if grep -qE 'active-color|inactive-color|urgent-color|insert-hint' /etc/niri/noctalia.kdl; then
    echo "the shipped Niri Noctalia include still pins theme colors" >&2
    exit 1
fi

# Tap-to-click is part of the shipped touchpad defaults.
if ! grep -qE '^[[:space:]]*tap[[:space:]]*$' /etc/niri/config.kdl; then
    echo "tap-to-click is missing from the shipped niri config" >&2
    exit 1
fi

### Multi-GPU display setup
##
## Choose the GPU driving the most active outputs without depending on the
## build host's hardware: exercise the helper against throwaway sysfs/DRI trees
## (including eGPU and hybrid cases), check the generated include is stable and
## writable, and let niri parse the generated config.
if [[ ! -x /usr/libexec/gregos/niri-display-setup ]]; then
    echo "niri-display-setup helper is missing or not executable" >&2
    exit 1
fi
if ! PYTHONDONTWRITEBYTECODE=1 python3 -B -c \
    'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' \
    /usr/libexec/gregos/niri-display-setup; then
    echo "niri-display-setup helper has a Python syntax error" >&2
    exit 1
fi

display_helper_dropin=/usr/lib/systemd/user/niri.service.d/10-gregos-display.conf
if [[ ! -e "${display_helper_dropin}" ]]; then
    echo "niri display preparation drop-in is missing: ${display_helper_dropin}" >&2
    exit 1
fi
display_prepare_exec='ExecStartPre=-/usr/libexec/gregos/niri-display-setup --prepare'
if ! grep -qF '[Service]' "${display_helper_dropin}" \
    || ! grep -qF "${display_prepare_exec}" "${display_helper_dropin}"; then
    echo "niri display preparation drop-in must contain [Service] and '${display_prepare_exec}'" >&2
    exit 1
fi

if ! PYTHONDONTWRITEBYTECODE=1 python3 -B - /usr/libexec/gregos/niri-display-setup <<'PY'
import dataclasses
import importlib.machinery
import importlib.util
import subprocess
import sys
import tempfile
from pathlib import Path


def check(condition, message):
    if not condition:
        raise SystemExit(message)


loader = importlib.machinery.SourceFileLoader("gregos_niri_display_setup", sys.argv[1])
spec = importlib.util.spec_from_loader(loader.name, loader)
setup = importlib.util.module_from_spec(spec)
loader.exec_module(setup)

for symbol in (
    "DRM_CLASS", "DRI_DIR", "Connector", "Gpu", "drm_gpus",
    "active_output_names", "select_gpu", "choose_render_device",
    "current_render_device", "output_modes", "parse_existing_modes",
    "render", "write_include", "prepare",
):
    check(hasattr(setup, symbol), f"niri-display-setup is missing {symbol}")
for name in ("Connector", "Gpu"):
    check(dataclasses.is_dataclass(getattr(setup, name)), f"{name} is not a dataclass")
generated_name = getattr(setup, "GENERATED", "gregos-display.kdl")


def connection(name, status="connected", enabled="enabled", modes=("2880x1800",)):
    return (name, status, enabled, modes)


def gpu_spec(alias, address, card, render, vendor, boot_vga, driver,
             connectors, bridged=False):
    return dict(
        alias=alias, address=address, card=card, render=render,
        vendor=vendor, boot_vga=boot_vga, driver=driver,
        connectors=connectors, bridged=bridged,
    )


def add_gpu(root, spec, by_path):
    drm_dir = root / "drm"
    dri_dir = root / "dri"
    drm_dir.mkdir(parents=True, exist_ok=True)
    dri_dir.mkdir(parents=True, exist_ok=True)
    sysdev = root / "sysdev" / "pci0000:00"
    parent = sysdev / "0000:00:06.0" if spec["bridged"] else sysdev
    pci_dir = parent / spec["address"]
    pci_dir.mkdir(parents=True)
    (pci_dir / "vendor").write_text(spec["vendor"] + "\n")
    (pci_dir / "boot_vga").write_text(f"{spec['boot_vga']}\n")

    driver_dir = root / "sysdev" / "bus" / "pci" / "drivers" / spec["driver"]
    driver_dir.mkdir(parents=True, exist_ok=True)
    (pci_dir / "driver").symlink_to(driver_dir, target_is_directory=True)

    for node in (f"card{spec['card']}", f"renderD{spec['render']}"):
        device_dir = drm_dir / node
        device_dir.mkdir()
        (device_dir / "device").symlink_to(pci_dir, target_is_directory=True)
    for name, status, enabled, modes in spec["connectors"]:
        connector_dir = drm_dir / f"card{spec['card']}-{name}"
        connector_dir.mkdir()
        (connector_dir / "status").write_text(status + "\n")
        (connector_dir / "enabled").write_text(enabled + "\n")
        (connector_dir / "modes").write_text("".join(mode + "\n" for mode in modes))

    render_node = dri_dir / f"renderD{spec['render']}"
    render_node.write_text("")
    if by_path:
        bypath_dir = dri_dir / "by-path"
        bypath_dir.mkdir(exist_ok=True)
        render_node = bypath_dir / f"pci-{spec['address']}-render"
        render_node.symlink_to(f"../renderD{spec['render']}")
    return str(render_node)


def fixture(base, name, specs, by_path=True):
    root = base / name
    root.mkdir()
    paths = {}
    for spec in specs:
        paths[spec["alias"]] = add_gpu(root, spec, by_path)
    return root / "drm", root / "dri", paths


igpu_panel = gpu_spec(
    alias="igpu", address="0000:00:02.0", card=1, render=128,
    vendor="0x8086", boot_vga=1, driver="i915",
    connectors=(connection("eDP-1"),),
)
igpu_idle = gpu_spec(
    alias="igpu", address="0000:00:02.0", card=1, render=128,
    vendor="0x8086", boot_vga=1, driver="i915",
    connectors=(connection("eDP-1", "disconnected", "disabled"),),
)
egpu_on = gpu_spec(
    alias="egpu", address="0000:04:00.0", card=0, render=129,
    vendor="0x10de", boot_vga=0, driver="nvidia",
    connectors=(connection("HDMI-A-2", modes=("3840x2160",)),), bridged=True,
)
dgpu_off = gpu_spec(
    alias="dgpu", address="0000:04:00.0", card=0, render=129,
    vendor="0x1002", boot_vga=0, driver="amdgpu",
    connectors=(connection("HDMI-A-2", "disconnected", "disabled"),), bridged=True,
)
dgpu_on = gpu_spec(
    alias="dgpu", address="0000:04:00.0", card=0, render=129,
    vendor="0x1002", boot_vga=0, driver="amdgpu",
    connectors=(connection("HDMI-A-2", modes=("3840x2160",)),), bridged=True,
)
desktop_dgpu_off = gpu_spec(
    alias="dgpu", address="0000:04:00.0", card=0, render=129,
    vendor="0x1002", boot_vga=0, driver="amdgpu",
    connectors=(connection("HDMI-A-2", "disconnected", "disabled"),),
)
desktop_dgpu_on = gpu_spec(
    alias="dgpu", address="0000:04:00.0", card=0, render=129,
    vendor="0x1002", boot_vga=0, driver="amdgpu",
    connectors=(connection("HDMI-A-2", modes=("3840x2160",)),),
)


def check_pick(label, drm_dir, dri_dir, expected, active_outputs=None):
    gpus = setup.drm_gpus(drm_class=Path(drm_dir), dri_dir=Path(dri_dir))
    check(len(gpus) > 0, f"{label}: no GPUs were discovered from the fixture")
    actual = setup.choose_render_device(gpus, active_outputs=active_outputs)
    check(actual == expected,
          f"{label}: chose {actual!r}, expected {expected!r}")


with tempfile.TemporaryDirectory(prefix="gregos-display-verify-") as tmp:
    base = Path(tmp)

    # An eGPU with a connected monitor wins over the boot-VGA internal GPU;
    # an explicit active output restricts the choice to the GPU driving it.
    drm_dir, dri_dir, paths = fixture(base, "egpu-laptop", [igpu_panel, egpu_on])
    check_pick("eGPU laptop without an output hint", drm_dir, dri_dir, paths["egpu"])
    check_pick("eGPU laptop with HDMI active", drm_dir, dri_dir, paths["egpu"],
               active_outputs={"HDMI-A-2"})
    check_pick("eGPU laptop with eDP active", drm_dir, dri_dir, paths["igpu"],
               active_outputs={"eDP-1"})

    # Without the eGPU the path falls back to the internal GPU; with no by-path
    # symlink it falls back to the plain render node.
    drm_dir, dri_dir, paths = fixture(base, "igpu-only", [igpu_panel])
    check_pick("laptop without an eGPU", drm_dir, dri_dir, paths["igpu"])
    drm_dir, dri_dir, paths = fixture(base, "no-by-path", [igpu_panel],
                                      by_path=False)
    check(not (dri_dir / "by-path").exists(),
          "the no-by-path fixture unexpectedly has a by-path directory")
    check(paths["igpu"] == str(dri_dir / "renderD128"),
          f"plain render-node fallback is wrong: {paths['igpu']}")
    check_pick("laptop without by-path links", drm_dir, dri_dir, paths["igpu"])

    # A hybrid laptop stays on the iGPU until an external monitor is actually
    # connected, then uses the dGPU only when that output is active.
    drm_dir, dri_dir, paths = fixture(base, "hybrid-idle", [igpu_panel, dgpu_off])
    check_pick("hybrid laptop with no external display", drm_dir, dri_dir,
               paths["igpu"])
    drm_dir, dri_dir, paths = fixture(base, "hybrid-active", [igpu_panel, dgpu_on])
    check_pick("hybrid laptop with both displays", drm_dir, dri_dir, paths["dgpu"])
    check_pick("hybrid laptop with the panel active", drm_dir, dri_dir,
               paths["igpu"], active_outputs={"eDP-1"})
    check_pick("hybrid laptop with HDMI active", drm_dir, dri_dir,
               paths["dgpu"], active_outputs={"HDMI-A-2"})

    # The same rules apply on a desktop: the GPU with a lit monitor wins, and
    # an equal display count prefers the non-boot-VGA dGPU over the iGPU.
    drm_dir, dri_dir, paths = fixture(base, "desktop-panel", [igpu_panel, desktop_dgpu_off])
    check_pick("desktop hybrid with panel only", drm_dir, dri_dir, paths["igpu"])
    drm_dir, dri_dir, paths = fixture(base, "desktop-hdmi", [igpu_idle, desktop_dgpu_on])
    check_pick("desktop hybrid with HDMI only", drm_dir, dri_dir, paths["dgpu"])
    drm_dir, dri_dir, paths = fixture(base, "desktop-both", [igpu_panel, desktop_dgpu_on])
    check_pick("desktop hybrid with both monitors", drm_dir, dri_dir, paths["dgpu"])

    # niri marks an output inactive when both of these fields are null; either
    # non-null field means the output is in use.
    active_outputs = setup.active_output_names({
        "eDP-1": {"name": "eDP-1", "logical": None, "current_mode": None},
        "HDMI-A-2": {"name": "HDMI-A-2", "logical": 7, "current_mode": None},
        "DP-1": {"name": "DP-1", "logical": None, "current_mode": {"width": 2560}},
    })
    check(active_outputs == {"HDMI-A-2", "DP-1"},
          f"active_output_names misclassified niri outputs: {active_outputs}")

    # Refreshing an old include keeps the still-connected panel's mode,
    # discards the stale eGPU block and is idempotent.
    config_dir = base / "prepared-config"
    config_dir.mkdir()
    old_include = (
        "// Generated by gregos-niri-display-setup at session start;\n"
        "// changes are overwritten.\n"
        "debug {\n"
        '    render-drm-device "/dev/dri/by-path/pci-0000:04:00.0-render"\n'
        "}\n"
        'output "eDP-1" {\n'
        '  mode "2880x1800@120.000"\n'
        "}\n"
        'output "HDMI-A-2" {\n'
        '  mode "3840x2160@60.000"\n'
        "}\n"
    )
    include = config_dir / generated_name
    include.write_text(old_include)
    drm_dir, dri_dir, paths = fixture(base, "prepare-refresh", [igpu_panel])
    prepare_args = dict(drm_class=Path(drm_dir), dri_dir=Path(dri_dir))
    check(setup.prepare(config_dir, **prepare_args) is True,
          "prepare did not report rewriting a stale display include")
    prepared = include.read_text()
    check("debug {" in prepared, "prepare dropped the generated debug block")
    check(f'render-drm-device "{paths["igpu"]}"' in prepared,
          "prepare did not select the refreshed render device")
    check("pci-0000:04:00.0-render" not in prepared,
          "prepare left the stale eGPU render device behind")
    check('mode "2880x1800@120.000"' in prepared,
          "prepare lost the mode of the still-connected panel")
    check('output "HDMI-A-2"' not in prepared,
          "prepare kept a mode for a disconnected connector")
    check(setup.prepare(config_dir, **prepare_args) is False,
          "a second prepare rewrote an unchanged display include")
    check(include.read_text() == prepared,
          "a second prepare changed the generated display include")

    # A first-run include with no prior file still records the render device;
    # output mode blocks start once the compositor reports them.
    fresh_config = base / "fresh-config"
    fresh_config.mkdir()
    drm_dir, dri_dir, paths = fixture(base, "prepare-fresh", [igpu_panel])
    setup.prepare(fresh_config, drm_class=Path(drm_dir), dri_dir=Path(dri_dir))
    fresh = (fresh_config / generated_name).read_text()
    check(f'render-drm-device "{paths["igpu"]}"' in fresh,
          "first-run prepare wrote no render device")
    check('output "eDP-1"' not in fresh,
          "first-run prepare invented an output mode without compositor state")

    # Both the freshly rendered include and the prepared include must parse in
    # a complete niri config, alongside the shipped debug section.
    rendered = setup.render(
        {
            "eDP-1": {"width": 2880, "height": 1800, "refresh_rate": 120000},
            "HDMI-A-2": {"width": 3840, "height": 2160, "refresh_rate": 60000},
        },
        set(),
        render_path="/dev/dri/by-path/pci-0000:04:00.0-render",
    )
    check('render-drm-device "/dev/dri/by-path/pci-0000:04:00.0-render"' in rendered,
          "render omitted the selected render device")
    rendered_include = base / "rendered.kdl"
    rendered_include.write_text(rendered)
    for label, path in (("rendered", rendered_include), ("prepared", include)):
        wrapper = base / f"{label}-niri.kdl"
        wrapper.write_text(
            f'include "{path}"\n\n'
            "debug {\n"
            "    disable-direct-scanout\n"
            "}\n"
        )
        validated = subprocess.run(["niri", "validate", "-c", str(wrapper)],
                                   capture_output=True, text=True)
        check(validated.returncode == 0,
              f"niri validate rejected the {label} display include\n"
              f"stdout:\n{validated.stdout}\nstderr:\n{validated.stderr}")
PY
then
    echo "multi-GPU display verification failed" >&2
    exit 1
fi

echo "Multi-GPU render device detection verified"

### Laptop lid, clamshell mode, sleep states and critical battery
##
## The image ships eight pieces for laptop power behavior:
##
##   /usr/libexec/gregos/clamshell
##       The session's lid and battery handler. It reads the lid state, the AC
##       state, the battery capacity and the DRM connectors, turns internal
##       panels off/on through niri's IPC, and runs hibernate or suspend. On
##       battery it hibernates when logind reports availability (CanHibernate),
##       suspends otherwise, and at <= 5% on battery it saves the session
##       through "niri-resume save-shutdown" and powers off (falling back to
##       systemctl poweroff), which also covers a lid close at that level; on
##       AC it suspends and lets the sleep-state hook pick the fast state.
##
##   /usr/lib/systemd/system-sleep/50-gregos-sleep-state
##       Runs before every suspend (lid policy, Noctalia idle and Lock &
##       Suspend, logind, manual) and writes /sys/power/mem_sleep: s2idle on
##       AC for the fastest resume, deep (ACPI S3) on battery to preserve it.
##       Hibernation is a different sleep action and is not selected here.
##       The state cannot be changed once the machine is asleep.
##
##   /usr/lib/systemd/system-sleep/55-gregos-usb-wake
##       Runs before every suspend and re-arms power/wakeup on the USB
##       keyboard/mouse path: HID devices with a boot/keyboard/mouse interface
##       plus every hub above them, including the root hub. This is the part
##       that lets a suspend with the lid shut resume on a key press or a mouse
##       click instead of needing the lid opened.
##
##   /usr/lib/systemd/user/gregos-clamshell.service
##       The per-user unit. It must be a user service: turning an output off is
##       niri IPC, which needs the session socket. The unit wraps the daemon in
##       "systemd-inhibit --what=handle-lid-switch --mode=block" so logind
##       leaves lid events to the daemon instead of suspending in parallel.
##       Type=notify with NotifyAccess=all makes systemd wait for READY=1 only
##       after the inhibitor is acquired, so an early lid close during niri
##       startup cannot suspend before the daemon owns the switch. Because
##       systemd-inhibit strips NOTIFY_SOCKET from the child environment,
##       ExecStart passes "--notify-socket %t/systemd/notify" explicitly. The niri
##       environment condition (XDG_CURRENT_DESKTOP=niri) keeps it out of other
##       desktops; WantedBy=default.target and the global enable start it at the
##       first niri login.
##
##   /usr/lib/systemd/user/niri.service.d/10-gregos-clamshell.conf
##       Starts the unit with the compositor, for every user. A drop-in is used
##       instead of a spawn-at-startup line so the service also reaches homes
##       whose niri config is a stale, user-modified copy of an older full
##       config (the config seeder leaves those untouched). It complements the
##       build-time global enable, so the guarded unit is already active at the
##       first niri login.
##
##   /etc/systemd/logind.conf.d/10-gregos-lid.conf
##       The fallback outside the niri session (greeter, TTY, non-niri session,
##       service stopped by the user): suspend on every lid close. The
##       per-context keys are pinned because logind otherwise ignores
##       HandleLidSwitchExternalPower and defaults HandleLidSwitchDocked to
##       ignore, which would leave a docked laptop awake on battery.
##       HoldoffTimeoutSec=60s gives an external eGPU or hybrid display time to
##       appear and settle before the fallback lid-close suspend can fire.
##
##   /etc/UPower/UPower.conf.d/10-gregos-critical-battery.conf
##       The last-resort critical-battery guard. The normal 5% path runs in
##       the niri session through niri-resume save-shutdown. UPower is a
##       system daemon and cannot run that user command, so at 3% on battery it
##       requests a clean logind PowerOff for the greeter, a TTY, or a stopped
##       or broken session daemon.
##
##   /usr/lib/udev/rules.d/99-gregos-usb-wake.rules
##       Enables power/wakeup on USB hubs (class 09, including root hubs) as
##       soon as they are added. HID devices already arm their own wakeup, but
##       a disabled hub drops their remote-wakeup request; the hook above
##       re-asserts both sides immediately before every suspend.
##
## Losing the early global enable, the niri environment condition, notify
## readiness or the logind holdoff reopens the startup race where a lid close
## before an eGPU or hybrid display settles suspends the laptop anyway.
## Losing any piece also silently reverts lid handling to logind's plain suspend
## (or worse, logind's ignore when docked), leaves every suspend on the kernel
## default state, removes wakeup through a dock, or removes the emergency
## shutdown, so verify the whole chain here, plus syntax checks of the Python
## daemon and both sleep hooks. The daemon is a long-running process started at
## login: a syntax error would show up as a restart loop on a user's laptop, not
## as a build failure, without this check.

for clamshell_file in \
    /usr/libexec/gregos/clamshell \
    /usr/lib/systemd/system-sleep/50-gregos-sleep-state \
    /usr/lib/systemd/system-sleep/55-gregos-usb-wake \
    /usr/lib/systemd/user/gregos-clamshell.service \
    /usr/lib/systemd/user/niri.service.d/10-gregos-clamshell.conf \
    /etc/systemd/logind.conf.d/10-gregos-lid.conf \
    /etc/UPower/UPower.conf.d/10-gregos-critical-battery.conf; do
    if [[ ! -e "${clamshell_file}" ]]; then
        echo "clamshell support file is missing: ${clamshell_file}" >&2
        exit 1
    fi
done

for clamshell_binary in \
    /usr/libexec/gregos/clamshell \
    /usr/lib/systemd/system-sleep/50-gregos-sleep-state \
    /usr/lib/systemd/system-sleep/55-gregos-usb-wake; do
    if [[ ! -x "${clamshell_binary}" ]]; then
        echo "power support script is not executable: ${clamshell_binary}" >&2
        exit 1
    fi
done

# USB hubs must stay armed as wake sources so a keyboard or mouse behind a
# dock can resume a deliberately suspended laptop without opening the lid.
# The rule is a single line; assert the matcher and the write together.
usb_wake_rule=/usr/lib/udev/rules.d/99-gregos-usb-wake.rules
if [[ ! -e "${usb_wake_rule}" ]]; then
    echo "USB wake udev rule is missing: ${usb_wake_rule}" >&2
    exit 1
fi
for usb_wake_setting in \
    'SUBSYSTEM=="usb"' \
    'ENV{DEVTYPE}=="usb_device"' \
    'ATTR{bDeviceClass}=="09"' \
    'ATTR{power/wakeup}="enabled"'; do
    if ! grep -qF "${usb_wake_setting}" "${usb_wake_rule}"; then
        echo "'${usb_wake_setting}' is missing from the USB wake udev rule" >&2
        exit 1
    fi
done

# The drop-in is only read while the niri unit it extends exists. Missing it
# would leave the daemon unstarted on every new image build.
if [[ ! -e /usr/lib/systemd/user/niri.service ]]; then
    echo "niri.service is missing; the clamshell drop-in has nothing to attach to" >&2
    exit 1
fi
for clamshell_dropin_setting in \
    'Wants=gregos-clamshell.service' \
    'After=gregos-clamshell.service'; do
    if ! grep -qxF "${clamshell_dropin_setting}" \
        /usr/lib/systemd/user/niri.service.d/10-gregos-clamshell.conf; then
        echo "'${clamshell_dropin_setting}' is missing from the clamshell niri drop-in" >&2
        exit 1
    fi
done

for clamshell_unit_setting in \
    'ExecStart=systemd-inhibit --what=handle-lid-switch' \
    '--notify-socket %t/systemd/notify' \
    '--mode=block' \
    'Type=notify' \
    'NotifyAccess=all' \
    'ConditionEnvironment=XDG_CURRENT_DESKTOP=niri' \
    'PartOf=niri.service' \
    'Restart=on-failure' \
    'WantedBy=default.target'; do
    if ! grep -qF -- "${clamshell_unit_setting}" /usr/lib/systemd/user/gregos-clamshell.service; then
        echo "'${clamshell_unit_setting}' is missing from gregos-clamshell.service" >&2
        exit 1
    fi
done

for lid_setting in \
    'HandleLidSwitch=suspend' \
    'HandleLidSwitchExternalPower=suspend' \
    'HandleLidSwitchDocked=suspend' \
    'HoldoffTimeoutSec=60s' \
    'LidSwitchIgnoreInhibited=yes'; do
    if ! grep -qxF "${lid_setting}" /etc/systemd/logind.conf.d/10-gregos-lid.conf; then
        echo "'${lid_setting}' is missing from the lid logind drop-in" >&2
        exit 1
    fi
done

# The daemon must keep asking logind before choosing hibernate; a hardcoded
# preference would try to hibernate on systems without swap or with lockdown.
if ! grep -qF 'CanHibernate' /usr/libexec/gregos/clamshell; then
    echo "the clamshell daemon no longer checks whether hibernation is available" >&2
    exit 1
fi

# The emergency shutdown is delegated to UPower so it also works without a
# user session. Verify the package, the drop-in support and the settings; a
# base change or a lost drop-in would otherwise let a laptop drain to 0% and
# lose data instead of shutting down cleanly.
if ! rpm -q upower >/dev/null 2>&1; then
    echo "upower is missing; the critical-battery shutdown would not run" >&2
    exit 1
fi
if [[ ! -x /usr/libexec/upowerd ]]; then
    echo "upowerd is missing; the critical-battery shutdown would not run" >&2
    exit 1
fi
if ! grep -aq 'UPower.conf.d' /usr/libexec/upowerd; then
    echo "the installed upowerd does not support UPower.conf.d drop-ins" >&2
    exit 1
fi
for upower_setting in \
    'UsePercentageForPolicy=true' \
    'PercentageCritical=6.0' \
    'PercentageAction=3.0' \
    'CriticalPowerAction=PowerOff'; do
    if ! grep -qxF "${upower_setting}" \
        /etc/UPower/UPower.conf.d/10-gregos-critical-battery.conf; then
        echo "'${upower_setting}' is missing from the critical-battery UPower drop-in" >&2
        exit 1
    fi
done
for critical_battery_marker in \
    'CRITICAL_BATTERY_PERCENT' \
    'niri-resume' \
    'save-shutdown' \
    'poweroff'; do
    if ! grep -qF "${critical_battery_marker}" /usr/libexec/gregos/clamshell; then
        echo "'${critical_battery_marker}' is missing from the clamshell daemon's critical-battery guard" >&2
        exit 1
    fi
done

# Compile-check the daemon without leaving bytecode in the image.
if ! PYTHONPYCACHEPREFIX=/tmp/gregos-pycache \
    python3 -m py_compile /usr/libexec/gregos/clamshell; then
    echo "the clamshell daemon has a Python syntax error" >&2
    exit 1
fi

# The sleep-state hook is a root script that runs immediately before every
# suspend; a syntax error would be ignored by systemd-sleep and leave the
# machine on whatever state mem_sleep last had.
if ! bash -n /usr/lib/systemd/system-sleep/50-gregos-sleep-state; then
    echo "the sleep-state hook has a shell syntax error" >&2
    exit 1
fi
for sleep_hook_marker in \
    '/sys/power/mem_sleep' \
    's2idle' \
    'deep' \
    'SYSTEMD_SLEEP_ACTION' \
    'no-sleep-state-hook'; do
    if ! grep -qF "${sleep_hook_marker}" /usr/lib/systemd/system-sleep/50-gregos-sleep-state; then
        echo "'${sleep_hook_marker}' is missing from the sleep-state hook" >&2
        exit 1
    fi
done

# The USB wake hook must arm the complete path (device + hubs) before every
# suspend. A syntax error or a lost marker would silently bring back the
# "suspend with the lid shut and only the lid can wake it" failure.
if ! bash -n /usr/lib/systemd/system-sleep/55-gregos-usb-wake; then
    echo "the USB wake hook has a shell syntax error" >&2
    exit 1
fi
for usb_wake_hook_marker in \
    '/sys/bus/usb/devices' \
    'power/wakeup' \
    'bDeviceClass' \
    'bInterfaceClass' \
    'SYSTEMD_SLEEP_ACTION' \
    'suspend'; do
    if ! grep -qF "${usb_wake_hook_marker}" /usr/lib/systemd/system-sleep/55-gregos-usb-wake; then
        echo "'${usb_wake_hook_marker}' is missing from the USB wake hook" >&2
        exit 1
    fi
done

# Exercise the AC and battery choices against a throwaway sysfs tree. The
# hook's path variables are redirected in a copy, so this never touches the
# build host's real sleep state.
sleep_state_test="$(mktemp -d)"
trap 'rm -rf "${sleep_state_test}"' EXIT
mkdir -p "${sleep_state_test}/power_supply/AC0"
printf 'Mains\n' > "${sleep_state_test}/power_supply/AC0/type"
printf 'System\n' > "${sleep_state_test}/power_supply/AC0/scope"
printf '1\n' > "${sleep_state_test}/power_supply/AC0/online"
sed -e "s|^mem_sleep_file=.*|mem_sleep_file=\"${sleep_state_test}/mem_sleep\"|" \
    -e "s|^power_supply_glob=.*|power_supply_glob=\"${sleep_state_test}/power_supply/*\"|" \
    -e "s|^disable_marker=.*|disable_marker=\"${sleep_state_test}/no-sleep-state-hook\"|" \
    /usr/lib/systemd/system-sleep/50-gregos-sleep-state > "${sleep_state_test}/hook"
chmod +x "${sleep_state_test}/hook"
if ! grep -qF "${sleep_state_test}/mem_sleep" "${sleep_state_test}/hook" \
    || ! grep -qF "${sleep_state_test}/power_supply/*" "${sleep_state_test}/hook" \
    || ! grep -qF "${sleep_state_test}/no-sleep-state-hook" "${sleep_state_test}/hook"; then
    echo "the sleep-state test could not redirect the hook's paths" >&2
    exit 1
fi

printf 's2idle [deep]\n' > "${sleep_state_test}/mem_sleep"
SYSTEMD_SLEEP_ACTION=suspend "${sleep_state_test}/hook" pre suspend
if [[ "$(cat "${sleep_state_test}/mem_sleep")" != "s2idle" ]]; then
    echo "the sleep-state hook did not select s2idle on AC" >&2
    exit 1
fi

printf '0\n' > "${sleep_state_test}/power_supply/AC0/online"
printf 's2idle [deep]\n' > "${sleep_state_test}/mem_sleep"
SYSTEMD_SLEEP_ACTION=suspend "${sleep_state_test}/hook" pre suspend
if [[ "$(cat "${sleep_state_test}/mem_sleep")" != "deep" ]]; then
    echo "the sleep-state hook did not select deep on battery" >&2
    exit 1
fi

# The ACPI lid file contains "state:      closed", not the bare word. Parsing
# the whole line as the state made every lid look open, so the daemon never
# suspended on a lid close while it held logind's handle-lid-switch inhibitor.
# Exercise lid_closed() against a throwaway ACPI tree in both states.
mkdir -p "${sleep_state_test}/lid/LID"
printf 'state:      closed\n' > "${sleep_state_test}/lid/LID/state"
if ! PYTHONDONTWRITEBYTECODE=1 python3 - /usr/libexec/gregos/clamshell "${sleep_state_test}/lid" <<'PY'
import importlib.machinery
import importlib.util
import os
import socket
import sys
from pathlib import Path

loader = importlib.machinery.SourceFileLoader("gregos_clamshell", sys.argv[1])
spec = importlib.util.spec_from_loader(loader.name, loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)
module.LID_STATE_GLOB = str(Path(sys.argv[2]) / "*" / "state")
if module.lid_closed() is not True:
    raise SystemExit("the ACPI 'state: closed' lid file was not read as closed")
Path(sys.argv[2], "LID", "state").write_text("state:      open\n")
if module.lid_closed() is not False:
    raise SystemExit("the ACPI 'state: open' lid file was not read as open")

# ACPI batteries may not expose a scope file. They are still system batteries
# and must drive the emergency threshold; only an explicit "Device" (a mouse
# or headset battery) is excluded.
supplies = Path(sys.argv[2]) / "power_supply"
for name, capacity, scope in (
    ("BAT0", "37", None),
    ("hidpp_battery_0", "5", "Device"),
):
    supply = supplies / name
    supply.mkdir(parents=True, exist_ok=True)
    (supply / "type").write_text("Battery\n")
    (supply / "capacity").write_text(capacity + "\n")
    if scope is not None:
        (supply / "scope").write_text(scope + "\n")
module.POWER_SUPPLY_GLOB = str(supplies / "*")
if module.battery_capacity() != 37:
    raise SystemExit("the battery capacity ignored a system battery without a scope file")

# External-display detection must see connectors on every GPU and trust an
# active niri output when sysfs still says disconnected during a slow eGPU
# probe.
drm = Path(sys.argv[2]) / "drm"
egpu_connector = drm / "card0-HDMI-A-1"
egpu_connector.mkdir(parents=True, exist_ok=True)
(egpu_connector / "status").write_text("disconnected\n")
module.DRM_CONNECTOR_GLOB = str(drm / "card*-*")
module.niri_outputs = lambda: {
    "HDMI-A-1": {"logical": None, "current_mode": "3840x2160"}
}
if module.external_monitor_connected() is not True:
    raise SystemExit("an active niri external output was not detected")
if module.external_outputs_active({"HDMI-A-1": {"logical": None, "current_mode": None}}):
    raise SystemExit("an inactive niri output was treated as active")
module.niri_outputs = lambda: {}
if module.external_monitor_connected() is not False:
    raise SystemExit("an inactive external connector was treated as connected")
(egpu_connector / "status").write_text("connected\n")
if module.external_monitor_connected() is not True:
    raise SystemExit("a connected eGPU DRM connector was not detected")

if module.desired_mode(True, False, False) is not module.Mode.SLEEP:
    raise SystemExit("lid closed on AC without a display must sleep")
if module.desired_mode(True, False, True) is not module.Mode.CLAMSHELL:
    raise SystemExit("lid closed on AC with a display must use clamshell")
if module.desired_mode(True, True, True) is not module.Mode.SLEEP:
    raise SystemExit("lid closed on battery must sleep")

# The unit passes the notification socket explicitly because systemd-inhibit
# strips NOTIFY_SOCKET from the child environment. The daemon still notifies
# systemd only after startup reaches it (the inhibit has acquired the lid lock).
notify_path = Path(sys.argv[2]) / "notify.sock"
if notify_path.exists():
    notify_path.unlink()
server = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
server.bind(str(notify_path))
server.settimeout(2)
os.environ.pop("NOTIFY_SOCKET", None)
if module.parse_notify_socket(
    ["--notify-socket", str(notify_path)]
) != str(notify_path):
    raise SystemExit("--notify-socket did not produce the notify address")
if module.parse_notify_socket([]) is not None:
    raise SystemExit("no --notify-socket argument must yield no notify address")
module.notify_ready(str(notify_path))
if server.recv(64) != b"READY=1\n":
    raise SystemExit("clamshell did not send READY=1 to systemd")
server.close()

# Simulate the startup sleep decision with a virtual clock. This proves a
# slow eGPU/OCuLink display is waited for, a critical battery is handled
# before any settle delay, and a less-than-10s battery startup grace is kept.
class FakeTime:
    def __init__(self):
        self.now = 0.0

    def monotonic(self):
        return self.now

    def time(self):
        return 1_700_000_000.0 + self.now

    def sleep(self, seconds):
        self.now += seconds
        if self.now > 300:
            raise SystemExit("clamshell policy simulation ran away")


def simulate_startup(*, on_battery, niri_socket_at=0.0, external_at=None, capacity=80):
    clock = FakeTime()
    original_time = module.time
    saved = {
        name: getattr(module, name)
        for name in (
            "has_lid_switch",
            "lid_closed",
            "on_battery",
            "battery_capacity",
            "niri_socket",
            "niri_outputs",
            "external_monitor_connected",
            "disable_internal_outputs",
            "enable_internal_outputs",
            "sleep_now",
            "emergency_shutdown",
            "log",
        )
    }
    events = []
    class Done(Exception):
        pass
    module.time = clock
    module.emergency_triggered = False
    module.has_lid_switch = lambda: True
    module.lid_closed = lambda: True
    module.on_battery = lambda: on_battery
    module.battery_capacity = lambda: capacity
    module.niri_socket = lambda: "/run/fake-niri.sock" if clock.now >= niri_socket_at else None
    module.niri_outputs = lambda: {} if clock.now >= niri_socket_at else None
    module.external_monitor_connected = (
        lambda outputs=None: external_at is not None and clock.now >= external_at
    )
    def enter_clamshell():
        events.append(("clamshell", clock.now))
        raise Done
    module.disable_internal_outputs = enter_clamshell
    module.enable_internal_outputs = lambda: None
    def emergency_shutdown(value):
        events.append(("shutdown", clock.now))
        raise Done
    module.emergency_shutdown = emergency_shutdown
    def sleep_now(battery):
        events.append(("sleep", clock.now))
        raise Done
    module.sleep_now = sleep_now
    module.log = lambda message: None
    try:
        module.run()
    except Done:
        pass
    finally:
        module.time = original_time
        for name, value in saved.items():
            setattr(module, name, value)
    return events

events = simulate_startup(on_battery=False)
if events != [("sleep", 20.0)]:
    raise SystemExit(f"AC lid-close without a display did not settle for 20s: {events}")
events = simulate_startup(on_battery=False, niri_socket_at=15.0)
if events != [("sleep", 35.0)]:
    raise SystemExit(f"AC startup did not wait for niri before settling: {events}")
events = simulate_startup(on_battery=False, external_at=15.0)
if events != [("clamshell", 15.0)]:
    raise SystemExit(f"slow eGPU display did not turn into clamshell: {events}")
events = simulate_startup(on_battery=False, external_at=0.0)
if events != [("clamshell", 0.0)]:
    raise SystemExit(f"connected external display was not immediate clamshell: {events}")
events = simulate_startup(on_battery=True)
if events != [("sleep", 10.0)]:
    raise SystemExit(f"battery startup did not keep its 10s grace: {events}")
events = simulate_startup(on_battery=True, capacity=5)
if events != [("shutdown", 0.0)]:
    raise SystemExit(f"critical battery was delayed at startup: {events}")
PY
then
    echo "the clamshell daemon misreads the ACPI lid or battery state" >&2
    exit 1
fi

# Exercise the USB wake hook against a throwaway sysfs tree. Only the hook's
# path variable is redirected in a copy, so the build host's real wakeup
# settings are never touched. The tree has a root hub, an external hub, a
# keyboard, a headset dongle and a camera: the first three must be armed, the
# other two must keep their existing disabled setting.
usb_wake_test="${sleep_state_test}/usb"
mkdir -p \
    "${usb_wake_test}/usb3/power" \
    "${usb_wake_test}/3-3/power" \
    "${usb_wake_test}/3-3.1.3/power" \
    "${usb_wake_test}/3-3.1.3/3-3.1.3:1.0" \
    "${usb_wake_test}/3-3.1.4/power" \
    "${usb_wake_test}/3-3.1.4/3-3.1.4:1.0" \
    "${usb_wake_test}/3-2/power" \
    "${usb_wake_test}/3-2/3-2:1.0"
printf '09\n' > "${usb_wake_test}/usb3/bDeviceClass"
printf 'disabled\n' > "${usb_wake_test}/usb3/power/wakeup"
printf '09\n' > "${usb_wake_test}/3-3/bDeviceClass"
printf 'disabled\n' > "${usb_wake_test}/3-3/power/wakeup"
printf '00\n' > "${usb_wake_test}/3-3.1.3/bDeviceClass"
printf 'disabled\n' > "${usb_wake_test}/3-3.1.3/power/wakeup"
printf '03\n' > "${usb_wake_test}/3-3.1.3/3-3.1.3:1.0/bInterfaceClass"
printf '01\n' > "${usb_wake_test}/3-3.1.3/3-3.1.3:1.0/bInterfaceSubClass"
printf '01\n' > "${usb_wake_test}/3-3.1.3/3-3.1.3:1.0/bInterfaceProtocol"
printf '00\n' > "${usb_wake_test}/3-3.1.4/bDeviceClass"
printf 'disabled\n' > "${usb_wake_test}/3-3.1.4/power/wakeup"
printf '03\n' > "${usb_wake_test}/3-3.1.4/3-3.1.4:1.0/bInterfaceClass"
printf '00\n' > "${usb_wake_test}/3-3.1.4/3-3.1.4:1.0/bInterfaceSubClass"
printf '00\n' > "${usb_wake_test}/3-3.1.4/3-3.1.4:1.0/bInterfaceProtocol"
printf '00\n' > "${usb_wake_test}/3-2/bDeviceClass"
printf 'disabled\n' > "${usb_wake_test}/3-2/power/wakeup"
printf '0e\n' > "${usb_wake_test}/3-2/3-2:1.0/bInterfaceClass"

sed -e "s|^usb_devices_glob=.*|usb_devices_glob=\"${usb_wake_test}/*\"|" \
    /usr/lib/systemd/system-sleep/55-gregos-usb-wake > "${sleep_state_test}/usb-wake-hook"
chmod +x "${sleep_state_test}/usb-wake-hook"
if ! grep -qF "${usb_wake_test}/*" "${sleep_state_test}/usb-wake-hook"; then
    echo "the USB wake test could not redirect the hook's device path" >&2
    exit 1
fi

SYSTEMD_SLEEP_ACTION=suspend "${sleep_state_test}/usb-wake-hook" pre suspend
for usb_wake_armed in usb3 3-3 3-3.1.3; do
    if [[ "$(cat "${usb_wake_test}/${usb_wake_armed}/power/wakeup")" != "enabled" ]]; then
        echo "the USB wake hook did not arm ${usb_wake_armed}" >&2
        exit 1
    fi
done
for usb_wake_untouched in 3-3.1.4 3-2; do
    if [[ "$(cat "${usb_wake_test}/${usb_wake_untouched}/power/wakeup")" != "disabled" ]]; then
        echo "the USB wake hook armed non-input device ${usb_wake_untouched}" >&2
        exit 1
    fi
done

# The hook is a pre-sleep hook: a post-phase run must not change anything.
printf 'disabled\n' > "${usb_wake_test}/usb3/power/wakeup"
SYSTEMD_SLEEP_ACTION=suspend "${sleep_state_test}/usb-wake-hook" post suspend
if [[ "$(cat "${usb_wake_test}/usb3/power/wakeup")" != "disabled" ]]; then
    echo "the USB wake hook changed state in its post phase" >&2
    exit 1
fi

### Automatic trash cleanup
##
## Files left in an XDG Trash for more than 30 days are permanently removed by
## /usr/libexec/gregos/trash-cleanup, run daily as a per-user systemd timer
## (gregos-trash-cleanup.timer) so it respects each account's XDG_DATA_HOME and
## permissions. The timer is enabled globally in /etc/systemd/user for all
## accounts. Only entries whose .trashinfo DeletionDate parses and is older
## than 30 days are deleted; malformed or newer entries are left untouched.

for trash_cleanup_file in \
    /usr/libexec/gregos/trash-cleanup \
    /usr/lib/systemd/user/gregos-trash-cleanup.service \
    /usr/lib/systemd/user/gregos-trash-cleanup.timer; do
    if [[ ! -e "${trash_cleanup_file}" ]]; then
        echo "trash cleanup support file is missing: ${trash_cleanup_file}" >&2
        exit 1
    fi
done

if [[ ! -x /usr/libexec/gregos/trash-cleanup ]]; then
    echo "trash cleanup helper is not executable" >&2
    exit 1
fi

if ! PYTHONPYCACHEPREFIX=/tmp/gregos-pycache \
    python3 -m py_compile /usr/libexec/gregos/trash-cleanup; then
    echo "the trash cleanup helper has a Python syntax error" >&2
    exit 1
fi

for trash_cleanup_unit_setting in \
    'Type=oneshot' \
    'ExecStart=/usr/libexec/gregos/trash-cleanup'; do
    if ! grep -qxF "${trash_cleanup_unit_setting}" \
        /usr/lib/systemd/user/gregos-trash-cleanup.service; then
        echo "'${trash_cleanup_unit_setting}' is missing from gregos-trash-cleanup.service" >&2
        exit 1
    fi
done

for trash_cleanup_timer_setting in \
    'OnCalendar=daily' \
    'Persistent=true' \
    'Unit=gregos-trash-cleanup.service' \
    'WantedBy=timers.target'; do
    if ! grep -qxF "${trash_cleanup_timer_setting}" \
        /usr/lib/systemd/user/gregos-trash-cleanup.timer; then
        echo "'${trash_cleanup_timer_setting}' is missing from gregos-trash-cleanup.timer" >&2
        exit 1
    fi
done

# Exercise the helper against a throwaway XDG Trash tree in the existing
# sleep_state_test temp directory (its EXIT trap already cleans it up).
if ! PYTHONDONTWRITEBYTECODE=1 python3 - /usr/libexec/gregos/trash-cleanup \
    "${sleep_state_test}/trash" <<'PY'
import os
import subprocess
import sys
from datetime import datetime, timedelta
from pathlib import Path

helper = Path(sys.argv[1])
root = Path(sys.argv[2])
trash = root / "data" / "Trash"
files = trash / "files"
info = trash / "info"
files.mkdir(parents=True)
info.mkdir(parents=True)
now = datetime.now()


def add_entry(name, deleted_at=None, *, directory=False, symlink_target=None):
    target = files / name
    if directory:
        target.mkdir()
        (target / "nested.txt").write_text("nested\n")
    elif symlink_target is not None:
        target.symlink_to(symlink_target)
    else:
        target.write_text(name + "\n")
    if deleted_at is not None:
        (info / f"{name}.trashinfo").write_text(
            "[Trash Info]\n"
            f"Path=/home/test/{name}\n"
            f"DeletionDate={deleted_at.strftime('%Y-%m-%dT%H:%M:%S')}\n"
        )
    return target


old = now - timedelta(days=31)
recent = now - timedelta(days=29)
add_entry("old.txt", old)
add_entry("old-dir", old, directory=True)
outside = root / "outside"
outside.mkdir()
add_entry("old-link", old, symlink_target=str(outside))
add_entry("recent.txt", recent)
add_entry("malformed.txt", old)
(info / "malformed.txt.trashinfo").write_text(
    "[Trash Info]\nPath=/home/test/malformed.txt\nDeletionDate=not-a-date\n"
)
add_entry("orphan.txt", old)
(files / "orphan.txt").unlink()
(files / "no-info.txt").write_text("no info\n")

env = os.environ.copy()
env["XDG_DATA_HOME"] = str(root / "data")
subprocess.run([str(helper)], env=env, check=True)

for removed in ("old.txt", "old-dir", "old-link"):
    if (files / removed).exists() or (files / removed).is_symlink():
        raise SystemExit(f"expired trash entry was not removed: {removed}")
    if (info / f"{removed}.trashinfo").exists():
        raise SystemExit(f"expired trash info was not removed: {removed}")
if (info / "orphan.txt.trashinfo").exists():
    raise SystemExit("expired orphan trash info was not removed")
if not outside.is_dir():
    raise SystemExit("trash cleanup followed a symlink outside the trash")
for kept in ("recent.txt", "malformed.txt", "no-info.txt"):
    if not (files / kept).exists():
        raise SystemExit(f"trash cleanup removed an entry that must be kept: {kept}")
for kept_info in ("recent.txt.trashinfo", "malformed.txt.trashinfo"):
    if not (info / kept_info).exists():
        raise SystemExit(f"trash cleanup removed info that must be kept: {kept_info}")

# The fallback ~/.local/share/Trash path when XDG_DATA_HOME is unset.
fallback_home = root / "home"
fallback_files = fallback_home / ".local" / "share" / "Trash" / "files"
fallback_info = fallback_home / ".local" / "share" / "Trash" / "info"
fallback_files.mkdir(parents=True)
fallback_info.mkdir(parents=True)
(fallback_files / "old.txt").write_text("old")
(fallback_info / "old.txt.trashinfo").write_text(
    "[Trash Info]\nPath=/home/test/old.txt\n"
    f"DeletionDate={(now - timedelta(days=31)).strftime('%Y-%m-%dT%H:%M:%S')}\n"
)
env.pop("XDG_DATA_HOME", None)
env["HOME"] = str(fallback_home)
subprocess.run([str(helper)], env=env, check=True)
if (fallback_files / "old.txt").exists() or (fallback_info / "old.txt.trashinfo").exists():
    raise SystemExit("trash cleanup ignored the default ~/.local/share/Trash location")
PY
then
    echo "the trash cleanup behavior test failed" >&2
    exit 1
fi

### GnuPG: keep keyboxd disabled
##
## gpg 2.4.1+ writes an active "use-keyboxd" into ~/.gnupg/common.conf the first
## time it creates a home directory. Keys then live in keyboxd's own database,
## and distroboxes (which share $HOME with the host) could not verify signing
## keys with it. The shipped common.conf carries "#use-keyboxd" instead, so gpg
## keeps using the classic pubring.kbx.
##
## /etc/skel covers new accounts; gregos-gnupg-config-seed.service enforces the
## same setting in every existing home on each boot.

mkdir -p /usr/share/gregos/gnupg
cp -avf /ctx/dotfiles/gnupg/. /usr/share/gregos/gnupg/

install -d -m 0700 /etc/skel/.gnupg
install -m 0644 /ctx/dotfiles/gnupg/common.conf /etc/skel/.gnupg/common.conf

# Fail the build if the shipped default ever enables keyboxd again.
if grep -Eq '^[[:space:]]*use-keyboxd' /usr/share/gregos/gnupg/common.conf; then
    echo "gregOS must ship keyboxd disabled in common.conf" >&2
    exit 1
fi

### Fingerprint authentication (sudo/polkit and the Noctalia lock screen)
##
## fprintd owns enrollment (fprintd-enroll), the reader and the D-Bus service;
## fprintd.service is D-Bus activated (Type=dbus), so it must not be enabled.
## fprintd-pam supplies pam_fprintd.so. Fedora's authselect with-fingerprint
## feature adds pam_fprintd.so to system-auth, the PAM stack behind sudo and
## polkit-1, so those prompts can use the reader without touching their files.
##
## The login services must stay password-only. PAM runs modules serially: while
## pam_fprintd waits for a finger, a typed password is queued and cannot reach
## pam_unix (the Noctalia Greeter troubleshooting guide documents this). A
## fingerprint login would also leave pam_gnome_keyring without a password to
## unlock the login keyring. Fedora's greetd service includes system-auth for
## every class, and Noctalia's lock screen authenticates its password fallback
## through the "login" service while driving fprintd itself over D-Bus.
## Generate both services from the packaged files with password-auth, which is
## system-auth without the fingerprint module, keeping the rest of each stack
## (including greetd's keyring hooks) intact.

dnf5 install -y fprintd fprintd-pam

if ! authselect is-feature-enabled with-fingerprint >/dev/null 2>&1; then
    authselect enable-feature with-fingerprint --quiet
fi

# password-auth is the password-only counterpart of system-auth. Refuse to
# build if a future authselect starts adding the fingerprint module there too,
# because the generated login services would silently lose their guarantee.
if grep -q 'pam_fprintd' /etc/pam.d/password-auth; then
    echo "password-auth unexpectedly contains pam_fprintd; cannot build password-only login services" >&2
    exit 1
fi

install_password_only_pam_service() {
    local service="$1"
    local source=""
    local candidate
    local tmp

    for candidate in "/usr/lib/pam.d/${service}" "/etc/pam.d/${service}"; do
        if [[ -f "${candidate}" ]]; then
            source="${candidate}"
            break
        fi
    done

    if [[ -z "${source}" ]]; then
        echo "PAM service '${service}' is missing from the build root" >&2
        exit 1
    fi

    tmp="$(mktemp)"
    sed 's/system-auth/password-auth/g' "${source}" > "${tmp}"
    printf '\n# Managed by gregOS: password-only; fingerprint stays on system-auth for sudo/polkit.\n' >> "${tmp}"
    install -m 0644 "${tmp}" "/etc/pam.d/${service}"
    rm -f "${tmp}"
}

install_password_only_pam_service greetd
install_password_only_pam_service login

if ! authselect is-feature-enabled with-fingerprint >/dev/null 2>&1; then
    echo "authselect with-fingerprint is not enabled after configuration" >&2
    exit 1
fi

if ! grep -Eq 'pam_fprintd\.so([[:space:]]|$)' /etc/pam.d/system-auth; then
    echo "system-auth does not offer pam_fprintd despite with-fingerprint" >&2
    exit 1
fi

if [[ ! -e /usr/lib64/security/pam_fprintd.so ]]; then
    echo "pam_fprintd.so is missing (fprintd-pam incomplete)" >&2
    exit 1
fi

if [[ ! -x /usr/bin/fprintd-enroll ]]; then
    echo "fprintd-enroll is missing (fprintd incomplete)" >&2
    exit 1
fi

if [[ ! -e /usr/share/dbus-1/system-services/net.reactivated.Fprint.service ]]; then
    echo "fprintd D-Bus activation service is missing" >&2
    exit 1
fi

# greetd and the login service (TTY login and Noctalia's lock-screen password
# fallback) must not contain the fingerprint module or include system-auth.
for password_only_service in greetd login; do
    password_only_pam_file="/etc/pam.d/${password_only_service}"
    if grep -Eq '^[[:space:]]*-?(auth|account|password|session)[[:space:]].*pam_fprintd' \
        "${password_only_pam_file}"; then
        echo "PAM service '${password_only_service}' still invokes pam_fprintd" >&2
        exit 1
    fi
    if grep -Eq '^[[:space:]]*-?(auth|account|password|session)[[:space:]].*[[:space:]]system-auth([[:space:]]|$)' \
        "${password_only_pam_file}"; then
        echo "PAM service '${password_only_service}' still includes system-auth" >&2
        exit 1
    fi
    if ! grep -Eq '^[[:space:]]*-?(auth|account|password|session)[[:space:]].*[[:space:]]password-auth([[:space:]]|$)' \
        "${password_only_pam_file}"; then
        echo "PAM service '${password_only_service}' does not use password-auth" >&2
        exit 1
    fi
done

# sudo and polkit keep including system-auth, which now carries pam_fprintd.
polkit_pam_file=/etc/pam.d/polkit-1
if [[ ! -e "${polkit_pam_file}" ]]; then
    polkit_pam_file=/usr/lib/pam.d/polkit-1
fi
for fingerprint_pam_file in /etc/pam.d/sudo "${polkit_pam_file}"; do
    if ! grep -Eq '^[[:space:]]*auth[[:space:]]+(include|substack)[[:space:]]+system-auth([[:space:]]|$)' \
        "${fingerprint_pam_file}"; then
        echo "${fingerprint_pam_file} does not authenticate through system-auth" >&2
        exit 1
    fi
done

### Login manager: greetd + Noctalia Greeter
##
## Replaces KDE's login manager (plasma-login-manager / SDDM). The greeter
## runs as the "greeter" system account and offers the niri session. Its
## setup service (gregos-noctalia-greeter-setup.service, pulled in by the
## greetd.service drop-in) grants the greeter DRM/input group access and
## initializes Noctalia's persistent state before greetd starts.
##
## The greeter command is gregOS's own wrapper, /usr/libexec/gregos/noctalia-greeter-render,
## NOT noctalia-greeter-session directly. The Noctalia greeter runs its own
## bundled wlroots compositor, and wlroots only falls back to the software
## (pixman) renderer when there is NO render node - on real hardware a renderer
## failure is fatal and blank-screens the login. The wrapper tries the hardware
## renderers first and retries pinned to pixman so the greeter always comes up.
## See the wrapper's header comment for details and override variables.

# greetd defaults source_profile = true, sourcing /etc/profile before its
# default_session command. The greeter runs as `greeter` in SELinux domain
# xdm_t, which cannot execute Homebrew under /home, so upstream Bazzite's
# /etc/profile.d/brew.sh fails with "Permission denied" before the greeter
# draws. The niri session still gets profiles: its Exec=niri-session re-execs
# through the user's login shell before starting niri.
cat > /etc/greetd/config.toml <<'EOF'
# Managed by gregOS - greetd running the Noctalia greeter
[general]
source_profile = false

[terminal]
vt = 1

[default_session]
command = "/usr/libexec/gregos/noctalia-greeter-render"
user = "greeter"
EOF

systemctl disable sddm.service 2>/dev/null || true
systemctl disable plasma-login-manager.service 2>/dev/null || true
systemctl disable gdm.service 2>/dev/null || true
systemctl enable greetd.service
ln -sfn /usr/lib/systemd/system/greetd.service /etc/systemd/system/display-manager.service

systemctl enable gregos-niri-config-seed.service
systemctl enable gregos-gnupg-config-seed.service
systemctl enable gregos-zswap-setup.service
systemctl enable gregos-kargs-apply.timer
if ! systemctl is-enabled gregos-kargs-apply.timer >/dev/null 2>&1; then
    echo "gregos-kargs-apply.timer is not enabled after enablement" >&2
    exit 1
fi
systemctl --global enable gregos-trash-cleanup.timer
if ! systemctl --global is-enabled gregos-trash-cleanup.timer >/dev/null 2>&1; then
    echo "gregos-trash-cleanup.timer is not enabled globally after enablement" >&2
    exit 1
fi

# Enable the lid policy early: niri logins must reach its inhibitor before an
# early lid close can trigger logind's fallback suspend.
systemctl --global enable gregos-clamshell.service
if ! systemctl --global is-enabled gregos-clamshell.service >/dev/null 2>&1; then
    echo "gregos-clamshell.service is not enabled globally after enablement" >&2
    exit 1
fi

#### Example for enabling a System Unit File

systemctl enable podman.socket

### Snap package support
##
## snapd is layered on so the system can install and run snaps in addition to
## Flatpaks. Getting this to work properly on an immutable bootc/ostree system
## takes more than just installing the RPMs, so the pieces are spelled out
## below.
##
## Packages:
##   snapd          - the daemon and the `snap` CLI. Pulls in snap-confine and
##                    (on Fedora) requires snapd-selinux.
##   snapd-selinux  - the SELinux policy module (snappy) for snapd and its
##                    state directories. Bazzite runs SELinux in enforcing mode,
##                    so this is not optional.
##   squashfuse     - fallback squashfs mounting for snap images when the
##                    squashfs kernel module is unavailable (containers, or a
##                    kernel built without it).
##
## snapd itself requires `((squashfuse and fuse) or kmod(squashfs.ko))`, so
## installing it here also verifies that the image can mount .snap squashfs
## images one way or another.

dnf5 install -y snapd snapd-selinux squashfuse

## /snap: the classic-confinement mount point
##
## snapd accepts exactly two layouts for where snaps live:
##   * /snap as a real directory (Ubuntu default), or
##   * /snap as a symlink to /var/lib/snapd/snap (Fedora/Arch convention).
##
## Fedora's snapd uses /var/lib/snapd/snap and does NOT ship the symlink - on a
## normal Fedora you create it by hand after installing snapd. Without it,
## strictly confined snaps still run, but anything needing classic confinement
## (`snap install code --classic` and friends) is rejected with "classic
## confinement requires snaps under /snap or symlink from /snap to
## /var/lib/snapd/snap".
##
## On bootc/ostree the root filesystem is read-only, so the link has to exist
## in the IMAGE, not be created on the installed system. It is created here
## (after the package transactions) as a relative symlink exactly like the one
## the snapd spec builds for Amazon Linux:
##
##   /snap -> var/lib/snapd/snap
##
## A relative target is used deliberately: /var/lib/snapd/snap is the
## persistent, writable state directory, so the link resolves correctly in the
## build container, in the image, and on every deployed system.
##
## system_files cannot carry this link: systemd-tmpfiles refuses to create
## paths that are symlinks pointing outside /var or /run.

if [[ -e /snap || -L /snap ]]; then
    echo "/snap already exists in the image; leaving it untouched" >&2
else
    ln -sr /var/lib/snapd/snap /snap
fi

# Fail the build if the link is wrong - this is the exact regression that makes
# classic snaps uninstallable.
if [[ ! -L /snap ]] || [[ "$(readlink /snap)" != "var/lib/snapd/snap" ]]; then
    echo "/snap is not a symlink to var/lib/snapd/snap (got: $(readlink /snap 2>/dev/null || echo 'not a symlink'))" >&2
    exit 1
fi

## snapd runtime state under /var
##
## The snapd RPM ships these directories, but on bootc/ostree the image's /var
## content is not carried onto deployed hosts (ostree keeps the host's /var and
## only seeds it at first install), and `bootc container lint` warns about image
## /var content without matching tmpfiles.d entries. gregos-snapd.conf declares
## every directory the package expects, so they are created on every boot with
## the right ownership.

## snapd.socket and the mount propagation units
##
## snapd is socket-activated on Fedora: only snapd.socket is enabled and the
## daemon starts on first use. Fedora's snapd does NOT ship
## var-lib-snapd-snap.mount / var-snap.mount (upstream snapd does, the Fedora
## spec drops them along with the /snap symlink), but snapd still wants those
## directories to be mount points with shared propagation so snap refreshes and
## mount namespaces propagate correctly (LP: #1668759) and parallel-installed
## classic snaps work at all.
##
## The units are therefore shipped as image-owned files (system_files) and
## enabled here. They are self-bind mounts with `rbind,private,shared` and are
## skipped by their Conditions when snapd has already preserved a mount
## namespace, so they are safe to enable unconditionally.

systemctl enable snapd.socket
systemctl enable var-lib-snapd-snap.mount var-snap.mount

# Verify the units we ship are the ones systemd will pick up. Fedora's snapd
# has no [Install] section on these units in some releases, so the enablement
# symlinks are created above; make sure that actually happened.
for unit in snapd.socket var-lib-snapd-snap.mount var-snap.mount; do
    if ! systemctl is-enabled "${unit}" >/dev/null 2>&1; then
        echo "systemd unit '${unit}' is not enabled after enablement" >&2
        exit 1
    fi
done

### Nix
##
## Nix comes from Fedora's official packages (nix-core, nix-system,
## nix-filesystem, nix-libs, plus nix-daemon and nix-legacy). The binaries and
## the daemon live in /usr and are updated with the image; no Nix store paths
## are baked into the image at build time.
##
## The store itself still has to be writable and persistent, which the
## immutable deployment root cannot provide, so:
##
##   - nix.mount bind-mounts /var/home/nix over /nix;
##   - gregos-nix-store.service runs nix-store --init on that mount before the
##     daemon starts, creating /nix/store and /nix/var/nix on first boot;
##   - nix-daemon.service is enabled and creates its own socket (Fedora's
##     socket unit runs in a confined domain that cannot bind inside /nix).
##
## Users install and remove packages without root through `nix profile` or the
## shipped Home Manager launcher, which builds per-user profiles through the
## daemon.
##
## Graphics and compute are independent of Nix: the image build copies the
## host GPU driver stack into /usr/lib/gregos/nix-graphics (64-bit) and
## /usr/lib/gregos/nix-graphics-32 (32-bit), and
## gregos-nix-graphics.service bind-mounts them at /run/opengl-driver and
## /run/opengl-driver-32 on every boot. Nix apps therefore use the exact
## kernel-matched host drivers (Mesa, NVIDIA, CUDA, ROCm, Level Zero/OpenCL)
## without a per-app wrapper, in both architectures.
##
## Only the daemon, its persistent store and the host graphics/compute bundles
## are system-level. Users install everything else through flakes, nix profile
## or Home Manager, exactly as on any other Nix installation.
##
## The image owns the runtime wiring:
##   - gregos-nix-store.service (creates the store before the daemon starts)
##   - nix.mount / var-home-nix.service (persistent store at /var/home/nix)
##   - nix-daemon.service (enabled; creates the daemon socket itself)
##   - gregos-nix-graphics.service (bind-mounts both runtime trees at boot)
##   - /usr/bin/home-manager plus the default flake templates under
##     /usr/share/gregos/home-manager

# nix-core ships the CLI and nix.conf, nix-system the store layout and nixbld
# users, nix-legacy nix-store/nix-env. The nix metapackage pulls core+system.
# Fedora's Nix uses /usr/bin/busybox as the sandbox /bin/sh; without the
# busybox package every sandboxed build fails with
#   error: getting attributes of path "/usr/bin/busybox"
dnf5 install -y busybox nix nix-daemon nix-legacy

for nix_package in busybox nix nix-daemon nix-legacy nix-core nix-system nix-filesystem; do
    if ! rpm -q "${nix_package}" >/dev/null 2>&1; then
        echo "the ${nix_package} package is missing after installation" >&2
        exit 1
    fi
done

if [[ ! -x /usr/bin/busybox ]]; then
    echo "busybox is missing; Nix's sandbox shell is /usr/bin/busybox" >&2
    exit 1
fi

if ! nix --version | grep -q '^nix (Nix) '; then
    echo "the installed nix is not the official implementation" >&2
    nix --version >&2
    exit 1
fi

# Nixpkgs' packages and their bubblewrap wrappers expect the NixOS timezone
# path /etc/zoneinfo, not Fedora's /usr/share/zoneinfo. Wrapped packages bind
# /etc/zoneinfo into their sandbox, so without the NixOS-style link every
# bwrap-wrapped application fails at startup with:
#   bwrap: Can't find source path /etc/zoneinfo: No such file or directory
# The link itself is shipped in system_files (applied with the image files
# above); verify it here so a future cleanup cannot silently reintroduce the
# failure.
if [[ ! -d /usr/share/zoneinfo ]]; then
    echo "/usr/share/zoneinfo is missing; cannot provide the Nix /etc/zoneinfo path" >&2
    exit 1
fi
if [[ ! -L /etc/zoneinfo ]] || [[ "$(readlink /etc/zoneinfo)" != "/usr/share/zoneinfo" ]]; then
    echo "/etc/zoneinfo is not a symlink to /usr/share/zoneinfo (got: $(readlink /etc/zoneinfo 2>/dev/null || echo 'not a symlink'))" >&2
    exit 1
fi
if [[ ! -r /etc/zoneinfo/UTC ]]; then
    echo "/etc/zoneinfo does not resolve to a readable timezone database" >&2
    exit 1
fi

# gregOS settings live in /etc/nix/nix.custom.conf (shipped in system_files);
# the RPM-owned /etc/nix/nix.conf gets one include line so they survive package
# updates.
if ! grep -q '^include[[:space:]]\+nix\.custom\.conf$' /etc/nix/nix.conf; then
    printf '%s\n' 'include nix.custom.conf' >> /etc/nix/nix.conf
fi
if [[ ! -r /etc/nix/nix.custom.conf ]]; then
    echo "/etc/nix/nix.custom.conf is missing" >&2
    exit 1
fi

nix_config="$(HOME=/tmp nix config show 2>/dev/null)"
sandbox_paths="$(awk -F ' = ' '$1 == "sandbox-paths" { print $2 }' <<<"${nix_config}")"
if [[ "${sandbox_paths}" != */usr/bin/busybox* ]]; then
    echo "Nix's sandbox-paths (${sandbox_paths}) do not point at /usr/bin/busybox" >&2
    exit 1
fi

for nix_pattern in \
    '^experimental-features = .*flakes' \
    '^experimental-features = .*nix-command' \
    '^auto-optimise-store = true$' \
    '^substituters = .*https://nix-community\.cachix\.org' \
    '^trusted-public-keys = .*nix-community\.cachix\.org-1:' \
    '^trusted-users = root @wheel$' \
    '^ssl-cert-file = .*/etc/pki/ca-trust/extracted/pem/tls-ca-bundle\.pem$'; do
    if ! grep -Eq "${nix_pattern}" <<<"${nix_config}"; then
        echo "the effective Nix configuration does not match ${nix_pattern}" >&2
        exit 1
    fi
done

if [[ ! -r /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem ]]; then
    echo "the Fedora CA bundle required by Nix is missing" >&2
    exit 1
fi

# /nix is the mount point for nix.mount. Anything written below it here would
# be hidden by the bind mount, so only the empty directory is part of the
# image; the store is initialised on the persistent backing directory at boot.
mkdir -p /nix
if [[ ! -d /nix ]]; then
    echo "/nix could not be created as the Nix mount point" >&2
    exit 1
fi

# nix-system ships sysusers.d/nix.conf and creates the build users when the
# package is installed. Verify them so the daemon's build-users-group resolves.
if ! getent group nixbld >/dev/null 2>&1; then
    echo "the nixbld group was not created by the nix-system package" >&2
    exit 1
fi
for nix_build_user in nixbld-1 nixbld-10; do
    if ! getent passwd "${nix_build_user}" >/dev/null 2>&1; then
        echo "the ${nix_build_user} build user was not created by the nix-system package" >&2
        exit 1
    fi
done

for nix_binary in /usr/bin/nix /usr/bin/nix-store /usr/bin/nix-daemon /usr/libexec/gregos/nix-store; do
    if [[ ! -x "${nix_binary}" ]]; then
        echo "required Nix binary is missing or not executable: ${nix_binary}" >&2
        exit 1
    fi
done
for nix_unit_file in \
    /usr/lib/systemd/system/nix-daemon.service \
    /usr/lib/systemd/system/nix-daemon.socket \
    /usr/lib/systemd/system/gregos-nix-store.service; do
    if [[ ! -r "${nix_unit_file}" ]]; then
        echo "required Nix unit file is missing: ${nix_unit_file}" >&2
        exit 1
    fi
done

# Home Manager launcher and the templates used by `home-manager switch`.
for home_manager_binary in /usr/bin/home-manager /usr/libexec/gregos/home-manager-setup; do
    if [[ ! -x "${home_manager_binary}" ]]; then
        echo "Home Manager helper is missing or not executable: ${home_manager_binary}" >&2
        exit 1
    fi
done
for home_manager_template in \
    /usr/share/gregos/home-manager/flake.nix \
    /usr/share/gregos/home-manager/home.nix \
    /usr/share/gregos/home-manager/ref; do
    if [[ ! -r "${home_manager_template}" ]]; then
        echo "Home Manager template is missing: ${home_manager_template}" >&2
        exit 1
    fi
done

# PAM sessions (including niri) get their environment from /etc/environment;
# systemd user services use environment.d. Both need the Fedora CA bundle
# because Fedora's Nix profile scripts look for /etc/pki/tls/certs/ca-bundle.crt,
# which this image does not ship. NIXPKGS_ALLOW_UNFREE makes the default
# unfree policy explicit for impure evaluation.
for nix_environment in \
    'NIX_SSL_CERT_FILE=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem' \
    'NIXPKGS_ALLOW_UNFREE=1'; do
    nix_environment_key="${nix_environment%%=*}"
    if ! grep -q "^${nix_environment_key}=" /etc/environment 2>/dev/null; then
        printf '%s\n' "${nix_environment}" >> /etc/environment
    fi
done

for nix_environment_file in /etc/environment /usr/lib/environment.d/10-gregos-nix.conf; do
    if ! grep -q '^NIXPKGS_ALLOW_UNFREE=1$' "${nix_environment_file}"; then
        echo "${nix_environment_file} does not allow unfree packages" >&2
        exit 1
    fi
done

## 32-bit userspace for the second driver bundle. Nix's FHS environment looks
## for /run/opengl-driver-32 on x86_64; without the i686 Mesa/NVIDIA libraries
## 32-bit Wine/Proton games only see the 64-bit ICDs.
if [[ "$(uname -m)" == "x86_64" ]]; then
    for mesa32_package in mesa-vulkan-drivers.i686 mesa-dri-drivers.i686; do
        if ! rpm -q "${mesa32_package}" >/dev/null 2>&1; then
            # NVIDIA supplies its own 32-bit Vulkan/GL stack; Mesa is only a
            # fallback there, so a missing Mesa i686 subpackage is not fatal.
            if [[ "${BASE_IMAGE:-}" == *nvidia* ]]; then
                dnf5 install -y "${mesa32_package}" || true
            else
                dnf5 install -y "${mesa32_package}"
            fi
        fi
    done
    if [[ "${BASE_IMAGE:-}" == *nvidia* ]] \
        && ! compgen -G '/usr/lib/libGLX_nvidia.so*' >/dev/null \
        && ! compgen -G '/usr/lib32/libGLX_nvidia.so*' >/dev/null \
        && ! compgen -G '/usr/lib/i386-linux-gnu/libGLX_nvidia.so*' >/dev/null; then
        dnf5 install -y xorg-x11-drv-nvidia-libs.i686
    fi
fi

# Build the host graphics/compute bundles. This is deliberately an image-build
# step, not a Nix build: it keeps the driver ABI matched to the running host
# kernel and rejects a host driver whose glibc requirement is newer than the
# image's own glibc. The bundles also carry the CUDA/ROCm/OpenCL/Level Zero
# user-space libraries.
/ctx/nix-host-graphics.sh

if [[ ! -s /usr/lib/gregos/nix-graphics/libs.list ]]; then
    echo "the host graphics bundle is empty (no /usr/lib/gregos/nix-graphics/libs.list)" >&2
    exit 1
fi

# The bundle carries the VA-API/VDPAU drivers, never the host loaders. Nix's
# libva/libvdpau are patched to search /run/opengl-driver{,-32}/lib/{dri,vdpau};
# a host loader bundled here shadows the Nix copy through addDriverRunpath and
# searches Fedora's driver directory, where its dependencies (such as iHD's
# libigdgmm) are invisible to the Nix loader. That silently disables hardware
# encoding in OBS, GStreamer and FFmpeg.
for graphics_manifest in \
    /usr/lib/gregos/nix-graphics/libs.list \
    /usr/lib/gregos/nix-graphics-32/libs.list; do
    [[ -s "${graphics_manifest}" ]] || continue
    if grep -qE '^lib/(libva|libvdpau)[.-]' "${graphics_manifest}"; then
        echo "${graphics_manifest} contains a host VA-API/VDPAU loader" >&2
        grep -E '^lib/(libva|libvdpau)[.-]' "${graphics_manifest}" >&2
        exit 1
    fi
done

if [[ ! -x /usr/libexec/gregos/nix-graphics ]]; then
    echo "the host graphics service script is missing" >&2
    exit 1
fi

# Host applications must keep using the host stack. Nix binaries find
# /run/opengl-driver through their own RUNPATH, so exporting these paths
# system-wide would only make KWin/niri/Xwayland load the Nix driver copy (and
# on NVIDIA, break compositor initialisation).
if grep -qsE '^(LD_LIBRARY_PATH|LIBGL_DRIVERS_PATH|LIBVA_DRIVERS_PATH|VDPAU_DRIVER_PATH|VK_DRIVER_FILES|VK_ICD_FILENAMES|__EGL_VENDOR_LIBRARY_FILENAMES|__EGL_EXTERNAL_PLATFORM_CONFIG_DIRS|OCL_ICD_VENDORS)=.*/run/opengl-driver' /etc/environment; then
    echo "the host /etc/environment exports Nix graphics paths" >&2
    exit 1
fi
if compgen -G '/usr/lib/environment.d/*gregos-nix-graphics*' >/dev/null \
    || compgen -G '/etc/profile.d/*gregos-nix-graphics*' >/dev/null; then
    echo "a host-wide Nix graphics environment file is still installed" >&2
    exit 1
fi

if ! compgen -G "/usr/lib/gregos/nix-graphics/share/vulkan/icd.d/*.json" >/dev/null; then
    echo "the host graphics bundle contains no Vulkan ICD" >&2
    exit 1
fi

# Nix's libgbm loads its backend from the NixOS-style lib/gbm path. Without it,
# Chromium/Firefox/Electron applications log MESA-LOADER failures and fall back
# to software rendering even when the DRI and Vulkan drivers are present.
if ! grep -qx 'lib/gbm/dri_gbm.so' /usr/lib/gregos/nix-graphics/libs.list \
    || [[ ! -r /usr/lib/gregos/nix-graphics/lib/gbm/dri_gbm.so ]]; then
    echo "the host graphics bundle has no lib/gbm/dri_gbm.so" >&2
    exit 1
fi

# 32-bit Nix applications (Wine/Proton, 32-bit launchers) need the second
# bundle. On x86_64 it must exist and carry at least one Vulkan ICD; on other
# architectures the orchestrator skips it.
if [[ "$(uname -m)" == "x86_64" ]]; then
    if [[ ! -s /usr/lib/gregos/nix-graphics-32/libs.list ]]; then
        echo "the 32-bit host graphics bundle is empty (no /usr/lib/gregos/nix-graphics-32/libs.list)" >&2
        exit 1
    fi
    if ! compgen -G "/usr/lib/gregos/nix-graphics-32/share/vulkan/icd.d/*.json" >/dev/null; then
        echo "the 32-bit host graphics bundle contains no Vulkan ICD" >&2
        exit 1
    fi
    # The i686 Mesa package provides the 32-bit GBM backend on every variant
    # that ships it. If the host has it, the bundle must expose it too.
    if [[ -e /usr/lib/gbm/dri_gbm.so || -e /usr/lib32/gbm/dri_gbm.so ]]; then
        if ! grep -qx 'lib/gbm/dri_gbm.so' /usr/lib/gregos/nix-graphics-32/libs.list \
            || [[ ! -r /usr/lib/gregos/nix-graphics-32/lib/gbm/dri_gbm.so ]]; then
            echo "the 32-bit host graphics bundle has no lib/gbm/dri_gbm.so" >&2
            exit 1
        fi
    fi
fi

# A CUDA-capable base must actually contribute the driver API, otherwise the
# host bundle was built from a Mesa-only stack.
if [[ "${BASE_IMAGE:-}" == *nvidia* ]]; then
    if ! grep -qx 'lib/libcuda.so.1' /usr/lib/gregos/nix-graphics/libs.list; then
        echo "NVIDIA base image detected but the host graphics bundle has no libcuda.so.1" >&2
        exit 1
    fi
    # The Nix driver tree must contain both vendors. Nix glvnd selects the
    # NVIDIA vendor through GLX_EXT_libglvnd or __GLX_VENDOR_LIBRARY_NAME, and
    # EGL/Wayland picks 10_nvidia.json; a missing vendor library would silently
    # fall back to Mesa/llvmpipe for every Nix application.
    for nvidia_lib in libGLX_nvidia.so libEGL_nvidia.so; do
        if ! grep -q "^lib/${nvidia_lib}" /usr/lib/gregos/nix-graphics/libs.list; then
            echo "NVIDIA base image detected but the host graphics bundle has no ${nvidia_lib}" >&2
            exit 1
        fi
    done
    if [[ ! -r /usr/lib/gregos/nix-graphics/share/glvnd/egl_vendor.d/10_nvidia.json ]]; then
        echo "NVIDIA base image detected but the host graphics bundle has no EGL vendor descriptor" >&2
        exit 1
    fi
    if ! grep -q '/run/opengl-driver/lib/' \
        /usr/lib/gregos/nix-graphics/share/glvnd/egl_vendor.d/10_nvidia.json; then
        echo "the NVIDIA EGL vendor descriptor does not point into /run/opengl-driver" >&2
        exit 1
    fi
    if ! compgen -G '/usr/lib/gregos/nix-graphics/share/vulkan/icd.d/nvidia_icd*.json' >/dev/null; then
        echo "NVIDIA base image detected but the host graphics bundle has no NVIDIA Vulkan ICD" >&2
        exit 1
    fi
fi

# The NVIDIA variants must also provide the 32-bit userspace, otherwise 32-bit
# Wine/Proton games fall back to llvmpipe or fail to create a Vulkan instance.
if [[ "${BASE_IMAGE:-}" == *nvidia* ]]; then
    if ! grep -q '^lib/libGLX_nvidia\.so' /usr/lib/gregos/nix-graphics-32/libs.list; then
        echo "NVIDIA base image detected but the 32-bit host graphics bundle has no libGLX_nvidia" >&2
        exit 1
    fi
    if ! grep -q '^lib/libEGL_nvidia\.so' /usr/lib/gregos/nix-graphics-32/libs.list; then
        echo "NVIDIA base image detected but the 32-bit host graphics bundle has no libEGL_nvidia" >&2
        exit 1
    fi
    if [[ ! -r /usr/lib/gregos/nix-graphics-32/share/glvnd/egl_vendor.d/10_nvidia.json ]]; then
        echo "NVIDIA base image detected but the 32-bit bundle has no EGL vendor descriptor" >&2
        exit 1
    fi
    if ! compgen -G "/usr/lib/gregos/nix-graphics-32/share/vulkan/icd.d/nvidia_icd*.json" >/dev/null; then
        echo "NVIDIA base image detected but the 32-bit bundle has no NVIDIA Vulkan ICD" >&2
        exit 1
    fi
fi

# gregOS-nova has no proprietary NVIDIA userspace, so its Nix bundle must not
# contain any either: Mesa NVK and the DRI drivers are the entire graphics
# stack. Verifying the bundle here is what makes "Nix apps are accelerated"
# true for the open variant instead of an assumption.
if [[ "${image_variant}" == "nova" ]]; then
    for nova_nix_lib in lib/libvulkan_nouveau.so lib/dri/nouveau_dri.so lib/dri/zink_dri.so; do
        if ! grep -qx "${nova_nix_lib}" /usr/lib/gregos/nix-graphics/libs.list; then
            echo "the host graphics bundle is missing ${nova_nix_lib} for gregOS-nova" >&2
            exit 1
        fi
    done

    if grep -q '^lib/libnvidia-' /usr/lib/gregos/nix-graphics/libs.list; then
        echo "the host graphics bundle contains proprietary NVIDIA libraries on gregOS-nova" >&2
        exit 1
    fi

    if [[ "$(uname -m)" == "x86_64" ]]; then
        for nova_nix_lib in lib/libvulkan_nouveau.so lib/dri/nouveau_dri.so lib/dri/zink_dri.so; do
            if ! grep -qx "${nova_nix_lib}" /usr/lib/gregos/nix-graphics-32/libs.list; then
                echo "the 32-bit host graphics bundle is missing ${nova_nix_lib} for gregOS-nova" >&2
                exit 1
            fi
        done
        if grep -q '^lib/libnvidia-' /usr/lib/gregos/nix-graphics-32/libs.list; then
            echo "the 32-bit host graphics bundle contains proprietary NVIDIA libraries on gregOS-nova" >&2
            exit 1
        fi
        if ! grep -q '/run/opengl-driver-32/lib/libvulkan_nouveau.so' \
            /usr/lib/gregos/nix-graphics-32/share/vulkan/icd.d/nouveau_icd.i686.json; then
            echo "the 32-bit host graphics bundle does not point the nouveau Vulkan ICD at NVK" >&2
            exit 1
        fi
    fi

    if ! grep -q '/run/opengl-driver/lib/libvulkan_nouveau.so' \
        /usr/lib/gregos/nix-graphics/share/vulkan/icd.d/nouveau_icd.x86_64.json; then
        echo "the host graphics bundle does not point the nouveau Vulkan ICD at NVK" >&2
        exit 1
    fi

    if grep -q '^__GLX_VENDOR_LIBRARY_NAME=' /etc/environment 2>/dev/null; then
        echo "__GLX_VENDOR_LIBRARY_NAME must not be set on gregOS-nova (it selects the proprietary GLX vendor)" >&2
        exit 1
    fi
fi

# Enable the runtime units. nix.mount pulls in var-home-nix.service through
# its [Install] RequiredBy=. The daemon service is enabled directly rather
# than nix-daemon.socket: systemd creates socket files in the init_t domain,
# which SELinux does not allow inside the persistent store, while the daemon
# service runs unconfined and creates its own socket after
# gregos-nix-store.service has initialised the store.
nix_units=(
    nix.mount
    gregos-nix-store.service
    gregos-nix-graphics.service
    nix-daemon.service
)
for unit in "${nix_units[@]}"; do
    systemctl enable "${unit}"
done
for unit in "${nix_units[@]}"; do
    if ! systemctl is-enabled "${unit}" >/dev/null 2>&1; then
        echo "systemd unit '${unit}' is not enabled after enablement" >&2
        exit 1
    fi
done

# nix-daemon.socket would try to bind the same path from init_t and fail; the
# service owns the socket on this image. Mask the unit so an enable symlink
# left over from an earlier image cannot bring it back.
systemctl mask nix-daemon.socket
if [[ "$(systemctl is-enabled nix-daemon.socket 2>/dev/null || true)" != "masked" ]]; then
    echo "nix-daemon.socket must be masked; nix-daemon.service creates the socket" >&2
    exit 1
fi

nix --version

# The package transactions after the gaming cleanup (snapd, Nix, 32-bit
# drivers) must not pull a launcher back in through dependencies or weak
# dependencies. The cleanup's own checks ran before those transactions.
for game_pkg in heroic lutris steam; do
    if rpm -q "${game_pkg}" >/dev/null 2>&1; then
        echo "game launcher package '${game_pkg}' was installed at the end of the build" >&2
        exit 1
    fi
done

# Neither may they bring the removed Btrfs snapshot stack back.
for btrfs_snapshot_pkg in btrfs-assistant snapper snapper-libs btrfsmaintenance; do
    if rpm -q "${btrfs_snapshot_pkg}" >/dev/null 2>&1; then
        echo "Btrfs snapshot package '${btrfs_snapshot_pkg}' was installed at the end of the build" >&2
        exit 1
    fi
done

# The KDE cleanup ran before the snap/Nix/fingerprint transactions. None of them
# may pull a Plasma desktop component or the KDE Secret Service back in.
assert_kde_cleanup
