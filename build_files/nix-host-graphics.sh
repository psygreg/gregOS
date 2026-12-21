#!/bin/bash

# Build the host graphics/compute driver bundles used by Nix applications.
#
# Nixpkgs' libglvnd, libgbm, Vulkan loader and the NixOS graphics layout expect:
#
#   /run/opengl-driver     64-bit host drivers
#   /run/opengl-driver-32  32-bit host drivers (on x86_64)
#
# libgbm loads its DRI backend from lib/gbm inside those trees, so the bundles
# carry the host dri_gbm.so alongside the DRI drivers.
#
# On NixOS both directories are built from nixpkgs. This image deliberately
# uses the *host* drivers instead, so they always match the running kernel and
# GPU stack (including CUDA and ROCm/OpenCL). The image build creates two
# regular-file bundles under /usr/lib/gregos; gregos-nix-graphics.service
# bind-mounts them at the runtime paths on every boot.
#
# Every file in a bundle is a regular file or a text manifest, never a symlink.
# The image build copies the host driver dependency closure, rewrites its
# library paths to the runtime directory and patches each ELF with an RPATH
# that keeps the closure self-contained. This avoids both the rpm-ostree
# chunker's corrupted-symlink bug and the most common host/nix ABI mixing
# problem.
#
# The bundles are only exposed at the NixOS runtime paths. Nix binaries already
# look there through the RUNPATH that nixpkgs' addDriverRunpath bakes into them,
# and Nix's libglvnd/vulkan-loader search those trees for vendor and ICD files.
# The host environment is deliberately left alone: exporting LD_LIBRARY_PATH or
# the vendor/ICD variables from /etc/environment made host applications load
# this tree first, which broke NVIDIA compositors (KWin) on other systems and
# risks doing the same here after a partial driver update.
#
# The image ships Fedora's Nix, which is linked against the image's own glibc;
# Nix applications from the store bring their own glibc. If a copied host
# driver needs a newer GLIBC symbol version than the image provides (for
# example a library from an external ROCm tree), the image build fails instead
# of producing a subtly broken runtime.

set -euo pipefail

bundle_root="${NIX_GRAPHICS_BUNDLE_ROOT:-/usr/lib/gregos}"
runtime_root="${NIX_GRAPHICS_RUNTIME_ROOT:-/run}"
vulkan_icd_dir="${NIX_GRAPHICS_VULKAN_ICD_DIR:-/usr/share/vulkan/icd.d}"

bits="${1:-}"

if [[ -z "${bits}" ]]; then
    "${0}" 64
    if [[ "$(uname -m)" == "x86_64" ]]; then
        "${0}" 32
    fi

    libs64="$(wc -l < "${bundle_root}/nix-graphics/libs.list")"
    libs32=0
    if [[ -s "${bundle_root}/nix-graphics-32/libs.list" ]]; then
        libs32="$(wc -l < "${bundle_root}/nix-graphics-32/libs.list")"
    fi
    if ((libs32)); then
        echo "Host graphics bundles: ${libs64} 64-bit libraries, ${libs32} 32-bit libraries"
    else
        echo "Host graphics bundle: ${libs64} 64-bit libraries"
    fi
    exit 0
fi

case "${bits}" in
    64)
        bundle="${bundle_root}/nix-graphics"
        runtime="${runtime_root}/opengl-driver"
        lib_token=lib64
        rpath="${runtime}/lib:${runtime}/lib/dri:\$ORIGIN"
        lib_dirs=(/usr/lib64 /lib64 /usr/lib /lib)
        dri_dirs=(/usr/lib64/dri /usr/lib/dri)
        gbm_dirs=(/usr/lib64/gbm /usr/lib/gbm)
        ;;
    32)
        bundle="${bundle_root}/nix-graphics-32"
        runtime="${runtime_root}/opengl-driver-32"
        lib_token=lib
        rpath="${runtime}/lib:${runtime}/lib/dri:\$ORIGIN"
        lib_dirs=(/usr/lib/i386-linux-gnu /usr/lib32 /lib32 /usr/lib /lib)
        dri_dirs=(/usr/lib/i386-linux-gnu/dri /usr/lib32/dri /usr/lib/dri)
        gbm_dirs=(/usr/lib/i386-linux-gnu/gbm /usr/lib32/gbm /usr/lib/gbm /lib/gbm)
        ;;
    *)
        echo "unsupported architecture: ${bits}" >&2
        exit 1
        ;;
esac

if ! command -v patchelf >/dev/null 2>&1 \
    || ! command -v readelf >/dev/null 2>&1 \
    || ! command -v jq >/dev/null 2>&1; then
    dnf5 install -y patchelf binutils jq
fi

image_glibc="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}' || true)"

rm -rf "${bundle}"
install -d "${bundle}/lib" "${bundle}/lib/dri" "${bundle}/lib/gbm" "${bundle}/share"

declare -A added=()
declare -A canonical=()
declare -a libs=()
declare -a missing=()

elf_bits() {
    local path="$1" class
    class="$(LC_ALL=C readelf -h "${path}" 2>/dev/null \
        | awk -F: '/Class:/ { gsub(/ /, "", $2); print $2; exit }')"
    case "${class}" in
        ELF64) printf '%s\n' 64 ;;
        ELF32) printf '%s\n' 32 ;;
    esac
}

resolve_host_lib() {
    local lib="$1" dir found

    if [[ "${lib}" = /* ]]; then
        if [[ -e "${lib}" ]] && [[ "$(elf_bits "${lib}")" == "${bits}" ]]; then
            printf '%s\n' "${lib}"
            return 0
        fi
        # Some vendor descriptors hard-code the 64-bit path even on a system
        # that also ships the 32-bit library. Fall back to the basename in the
        # target architecture's library directories.
        lib="$(basename "${lib}")"
    fi

    for dir in "${lib_dirs[@]}"; do
        if [[ -e "${dir}/${lib}" ]] \
            && [[ "$(elf_bits "${dir}/${lib}")" == "${bits}" ]]; then
            printf '%s\n' "${dir}/${lib}"
            return 0
        fi
    done

    while IFS= read -r found; do
        if [[ -e "${found}" ]] \
            && [[ "$(elf_bits "${found}")" == "${bits}" ]]; then
            printf '%s\n' "${found}"
            return 0
        fi
    done < <(ldconfig -p 2>/dev/null \
        | awk -v name="${lib}" '$1 == name { print $NF }')

    return 1
}

add_lib() {
    local src="$1" destdir="${2:-lib}" base rel real first

    if [[ -L "${src}" && ! -e "${src}" ]]; then
        return 0
    fi
    [[ -e "${src}" || -L "${src}" ]] || return 0
    [[ "$(elf_bits "${src}")" == "${bits}" ]] || return 0

    base="$(basename "${src}")"
    rel="${destdir}/${base}"

    # Container-runtime integration, or the nvidia-settings GTK plugin, not
    # graphics/compute drivers; never ship them. The GTK plugin would pull the
    # host GTK/GLib/GIO stack into /run/opengl-driver/lib, where Nix apps can
    # pick it up through addDriverRunpath's LD_LIBRARY_PATH entry and mix host
    # and Nix libraries (for example host libgio without a matching libmount).
    case "${base}" in
        libnvidia-container*|libnvidia-gtk3.so*) return 0 ;;
    esac

    # The VA-API/VDPAU *loaders* are not drivers. nixpkgs builds its libva and
    # libvdpau to search the NixOS driver paths in this bundle; a host loader
    # with the same SONAME shadows that copy through addDriverRunpath's
    # /run/opengl-driver/lib entry and then looks in Fedora's own driver
    # directories. Those host drivers cannot resolve host-only dependencies
    # (for example iHD's libigdgmm) through the Nix loader, so hardware
    # encoding silently disappears. Ship the drivers only and let the Nix
    # application's closure provide the loaders.
    case "${base}" in
        libva.so*|libva-*.so*|libvdpau.so*|libvdpau_*.so*) return 0 ;;
    esac

    if [[ -n "${added[${rel}]:-}" ]]; then
        return 0
    fi
    added["${rel}"]=1
    libs+=("${rel}")

    install -d "$(dirname "${bundle}/${rel}")"

    # Versioned libraries usually exist under several names (libfoo.so,
    # libfoo.so.1, libfoo.so.1.2.3). Copy the payload once and hardlink the
    # aliases so /usr does not carry three extra copies of large driver blobs;
    # every entry is still a regular file, never a symlink.
    real="$(readlink -f "${src}")"
    first="${canonical[${real}]:-}"
    if [[ -n "${first}" && -e "${bundle}/${first}" ]]; then
        ln -f "${bundle}/${first}" "${bundle}/${rel}"
        return 0
    fi
    canonical["${real}"]="${rel}"

    cp -L --preserve=mode,timestamps "${src}" "${bundle}/${rel}"
    patchelf --set-rpath "${rpath}" "${bundle}/${rel}"
}

add_glob() {
    local dir="$1" destdir="$2" pattern file
    shift 2

    [[ -d "${dir}" ]] || return 0
    for pattern in "$@"; do
        for file in "${dir}"/${pattern}; do
            [[ -e "${file}" || -L "${file}" ]] || continue
            add_lib "${file}" "${destdir}"
        done
    done
}

for lib_dir in "${lib_dirs[@]}"; do
    # Mesa/OpenGL/EGL/GLES and Vulkan vendor libraries. The glvnd and Vulkan
    # loaders themselves are intentionally not copied: Nix applications must
    # keep their own libGL/libEGL/libvulkan from the Nix store. Only the vendor
    # and DRI plugins use this path. VA-API/VDPAU loaders are likewise left to
    # the Nix closure; the drivers under lib/dri and lib/vdpau are copied below.
    add_glob "${lib_dir}" lib \
        'libGLX_*.so*' 'libEGL_*.so*' 'libGLESv1_CM_*.so*' 'libGLESv2_*.so*' \
        'libglapi.so*' 'libvulkan_*.so*'
    # Layers whose manifest uses a relative library_path (VkLayer_MESA_device_select)
    # are resolved through the Nix Vulkan loader's RUNPATH, so their libraries
    # must be here even though the manifests themselves stay in /usr/share.
    # Manifests that name an absolute path keep loading their host copy, exactly
    # as for host apps.
    add_glob "${lib_dir}" lib 'libVkLayer_*.so*'

    # NVIDIA userspace driver and CUDA/compute runtime interfaces.
    add_glob "${lib_dir}" lib \
        'libnvidia-*.so*' 'libcuda*.so*' 'libnvcuvid*.so*' 'libnvoptix*.so*' \
        'libcudadebugger*.so*' 'libnvEncode*.so*'

    # ROCm, Level Zero and OpenCL vendor implementations. The host kernel driver
    # (amdgpu and /dev/kfd for ROCm) is what makes these usable; the user-space
    # libraries are exposed through the bundle where Nix applications can find
    # them.
    add_glob "${lib_dir}" lib \
        'libhsa-runtime64.so*' 'libamdhip64.so*' 'librocblas*.so*' \
        'librocsolver*.so*' 'librocfft*.so*' 'libmiopen*.so*' 'libhip*.so*' \
        'libze_*.so*' 'libRusticlOpenCL.so*' 'libigdrcl.so*' 'libnvidia-opencl.so*'
done

for dri_dir in "${dri_dirs[@]}"; do
    add_glob "${dri_dir}" lib/dri '*.so'
done

# Nix's libgbm loads its backend from the NixOS-style lib/gbm directory
# (GBM_BACKENDS_PATH defaults to /run/opengl-driver/lib/gbm). Without
# dri_gbm.so, Nix Chromium/Firefox/Electron applications log MESA-LOADER
# failures and fall back to software rendering even though the DRI drivers and
# Vulkan ICDs are present.
for gbm_dir in "${gbm_dirs[@]}"; do
    add_glob "${gbm_dir}" lib/gbm '*.so*'
done

if [[ "${bits}" == 64 ]]; then
    add_glob /usr/lib64/vdpau lib/vdpau '*.so*'
    if [[ -d /opt/rocm/lib ]]; then
        add_glob /opt/rocm/lib lib 'lib*.so*'
    fi
else
    for vdpau_dir in \
        /usr/lib/vdpau /usr/lib32/vdpau /usr/lib/i386-linux-gnu/vdpau; do
        add_glob "${vdpau_dir}" lib/vdpau '*.so*'
    done
fi

# The dependency closure and validation run after all descriptors have added
# their libraries, so vendor ICD implementations are included too.

# JSON descriptors: rewrite library_path to the runtime bundle path. The
# descriptor files themselves stay regular files in the image and are linked
# into /run by the boot service.
rewrite_json() {
    local src="$1" out="$2" field="$3" required="$4" lib resolved base

    lib="$(jq -r "${field} // empty" "${src}")"
    [[ -n "${lib}" && "${lib}" != "null" ]] || return 0
    lib="${lib//\$\{LIB\}/${lib_token}}"
    lib="${lib//\$LIB/${lib_token}}"

    resolved="$(resolve_host_lib "${lib}" || true)"
    if [[ -z "${resolved}" ]]; then
        if [[ "${required}" == 1 ]]; then
            missing+=("${lib} (library_path in ${src})")
        fi
        return 0
    fi

    base="$(basename "${resolved}")"
    add_lib "${resolved}" lib
    install -d "$(dirname "${out}")"
    jq --arg path "${runtime}/lib/${base}" \
        "${field} = \$path" "${src}" > "${out}"
}

for src in "${vulkan_icd_dir}"/*.json; do
    [[ -e "${src}" ]] || continue
    base="$(basename "${src}")"
    arch=0
    case "${base}" in
        *.i686.json|*.x86.json) arch=32 ;;
        *.x86_64.json|*.amd64.json) arch=64 ;;
    esac
    [[ "${arch}" -ne 0 && "${arch}" -ne "${bits}" ]] && continue
    required=0
    if [[ "${arch}" -eq "${bits}" || "${bits}" -eq 64 ]]; then
        required=1
    fi
    rewrite_json "${src}" "${bundle}/share/vulkan/icd.d/${base}" \
        '.ICD.library_path' "${required}"
done

# Vulkan layers are deliberately not bundled: the loader always scans the
# host layer directories in addition to VK_LAYER_PATH, so shipping the same
# layers here would load each one twice. Nix applications get layers from
# their own Nix profile (nix shell sets XDG_DATA_DIRS).

for src in /usr/share/glvnd/egl_vendor.d/*.json; do
    [[ -e "${src}" ]] || continue
    required=0
    [[ "${bits}" == 64 ]] && required=1
    rewrite_json "${src}" "${bundle}/share/glvnd/egl_vendor.d/$(basename "${src}")" \
        '.ICD.library_path' "${required}"
done

for src in /usr/share/egl/egl_external_platform.d/*.json; do
    [[ -e "${src}" ]] || continue
    required=0
    [[ "${bits}" == 64 ]] && required=1
    rewrite_json "${src}" "${bundle}/share/egl/egl_external_platform.d/$(basename "${src}")" \
        '.ICD.library_path' "${required}"
done

for icd_dir in /etc/OpenCL/vendors /usr/share/OpenCL/vendors; do
    for src in "${icd_dir}"/*.icd; do
        [[ -e "${src}" ]] || continue
        lib="$(head -n1 "${src}" | tr -d '[:space:]')"
        [[ -n "${lib}" ]] || continue
        lib="${lib//\$\{LIB\}/${lib_token}}"
        lib="${lib//\$LIB/${lib_token}}"
        resolved="$(resolve_host_lib "${lib}" || true)"
        if [[ -z "${resolved}" ]]; then
            if [[ "${bits}" == 64 ]]; then
                missing+=("${lib} (OpenCL ICD ${src})")
            fi
            continue
        fi
        base="$(basename "${resolved}")"
        add_lib "${resolved}" lib
        install -d "${bundle}/etc/OpenCL/vendors" "${bundle}/share/OpenCL/vendors"
        printf '%s\n' "${runtime}/lib/${base}" \
            > "${bundle}/etc/OpenCL/vendors/$(basename "${src}")"
        cp -f -- "${bundle}/etc/OpenCL/vendors/$(basename "${src}")" \
            "${bundle}/share/OpenCL/vendors/$(basename "${src}")"
    done
done

# Resolve the complete ELF dependency closure. Core glibc libraries are
# provided by whichever glibc loads the application (the image's glibc for
# Fedora's Nix, the application's own glibc for Nix-store programs); everything
# else is copied so the driver copies never search a host path that could mix
# a second glibc into a Nix process.
# Match only the core glibc SONAMEs themselves. Prefix matching libc/libm
# would also skip real dependencies such as libmount, libcairo and libcrypto,
# leaving Nix applications to mix host libraries into their runtime.
core_lib_re='^(libc|libm|libpthread|libdl|librt|libutil|libresolv|libanl|libnsl|libmvec)\.so|^libnss_.*\.so|^ld-linux.*\.so'
loader_lib_re='^(libGL|libEGL|libGLESv1_CM|libGLESv2|libGLX|libGLdispatch|libOpenCL|libvulkan)\.so'
# The VA-API/VDPAU loaders come from the Nix application's closure. Pulling a
# host loader in as a driver dependency would shadow that copy and reintroduce
# the host driver-path problem add_lib() filters out.
nix_loader_lib_re='^lib(va|vdpau)[._-]'

queue=("${libs[@]}")
while ((${#queue[@]})); do
    rel="${queue[0]}"
    queue=("${queue[@]:1}")
    file="${bundle}/${rel}"

    while IFS= read -r needed; do
        [[ -n "${needed}" ]] || continue
        if [[ "${needed}" =~ ${core_lib_re} || "${needed}" =~ ${loader_lib_re} \
            || "${needed}" =~ ${nix_loader_lib_re} ]]; then
            continue
        fi

        resolved="$(resolve_host_lib "${needed}" || true)"
        if [[ -z "${resolved}" ]]; then
            missing+=("${needed} (needed by ${rel})")
            continue
        fi

        before=${#libs[@]}
        add_lib "${resolved}" lib
        if (( ${#libs[@]} > before )); then
            queue+=("lib/${resolved##*/}")
        fi
    done < <(LC_ALL=C readelf -d "${file}" 2>/dev/null \
        | awk '/\(NEEDED\)/ { gsub(/\[|\]/, "", $NF); print $NF }')
done

if ((${#missing[@]})); then
    printf 'host graphics dependency closure is incomplete (%s-bit):\n' "${bits}" >&2
    printf '  %s\n' "${missing[@]}" >&2
    exit 1
fi

# If a host driver was built against a newer glibc than the image ships, it
# cannot be loaded safely here. Fail the image build instead of shipping an
# acceleration setup that crashes at runtime.
if [[ -n "${image_glibc}" ]]; then
    for rel in "${libs[@]}"; do
        host_glibc="$(LC_ALL=C readelf --version-info "${bundle}/${rel}" 2>/dev/null \
            | grep -o 'GLIBC_2\.[0-9]*' \
            | sed 's/^GLIBC_//' \
            | sort -V \
            | tail -n1 || true)"
        [[ -n "${host_glibc}" ]] || continue

        newest="$(printf '%s\n%s\n' "${image_glibc}" "${host_glibc}" | sort -V | tail -n1)"
        if [[ "${newest}" != "${image_glibc}" ]]; then
            echo "${rel} requires GLIBC_${host_glibc}, but the image provides ${image_glibc}" >&2
            exit 1
        fi
    done
fi

# The manifest is consumed by gregos-nix-graphics.service, which validates the
# bundle before bind-mounting it at the runtime path. Keeping only regular
# files outside /run means the OCI chunker never sees the
# symlink-plus-SELinux-xattr pattern it corrupts.
printf '%s\n' "${libs[@]}" | sort -u > "${bundle}/libs.list"

# The loaders must stay out even if a future glob or DT_NEEDED chain adds one
# back: only the Nix-provided libva/libvdpau know to look under this tree.
if grep -qE '^lib/(libva|libvdpau)[.-]' "${bundle}/libs.list"; then
    echo "host VA-API/VDPAU loaders leaked into the ${bits}-bit graphics bundle:" >&2
    grep -E '^lib/(libva|libvdpau)[.-]' "${bundle}/libs.list" >&2
    exit 1
fi

# The nvidia-settings GTK plugin is not part of the runtime bundle; keep it out
# if a future glob or dependency chain tries to add it back.
if grep -qE '^lib/libnvidia-gtk3\.so' "${bundle}/libs.list"; then
    echo "the nvidia-settings GTK plugin leaked into the ${bits}-bit graphics bundle:" >&2
    grep -E '^lib/libnvidia-gtk3\.so' "${bundle}/libs.list" >&2
    exit 1
fi

# Nix clients find this tree through the paths baked into their RUNPATH and
# loaders (addDriverRunpath), so no host-wide environment variables are written.
echo "Host graphics bundle (${bits}-bit): ${#libs[@]} libraries"
