#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# build-kernel.sh — fetch a kernel.org tarball, apply vendored patch
# lanes, seed the canonical .config, and either refresh configs/ or
# produce linux-image / linux-headers / linux-libc-dev .deb files via
# the in-tree `make bindeb-pkg` target.
#
# Required env (set in build.env or the calling shell):
#   KERNEL_VERSION    e.g. 6.18.22
#   LOCALVERSION      e.g. -smoothkernel (must start with -)
#
# Optional env:
#   DEB_ARCH          Debian architecture: amd64 or arm64 (default amd64)
#   CONFIG_SOURCE     path to canonical .config seed
#   KERNEL_ARCH       kernel ARCH override (default mapped from DEB_ARCH)
#   CROSS_COMPILE     kernel cross-compiler prefix, if not building native
#   KERNEL_DEFCONFIG  defconfig target used when creating a new config
#   OUT_DIR           where the .debs land (default $(pwd)/out)
#   BUILD_THREADS     -j N for make (default $(nproc))
#   CACHYOS_PATCHSET  default cachyos-$KERNEL_VERSION
#   NOBARA_PATCHSET   default nobara-picks
#   POST_NOBARA_PATCHSET default post-nobara-$KERNEL_VERSION
#   MODE              build (default) or update-config
#   STRIP_DEBUG_INFO  if "1" (default), disable debug-info packaging
#                     to slim the image and speed up packaging
#   BUILD_NUMBER      default recipes/build-number.sh (commit count of HEAD)
#
# Experimental variants (see docs/BUILDING.md, "Experimental variants").
# Everything below needs VARIANT; without it the build is the production
# kernel and any non-default value is refused.
#   VARIANT           short name, e.g. bore-off. Gives the build its own
#                     kernel release (<ver>-<N>-smoothkernel-exp-<variant>),
#                     package version (<ver>-<N>~exp.<variant>, sorting below
#                     production), build directory and output directory
#                     ($OUT_DIR/experimental/<variant>). No linux-libc-dev and
#                     no metapackages are emitted, so nothing pulls it in
#                     through apt and boot-newest never selects it.
#   KERNEL_BORE       1 (default) or 0
#   KERNEL_HZ         1000 (default), 500, 300, 250 or 100
#   KERNEL_PREEMPT    full (default), lazy, voluntary or none: the boot-time
#                     default; PREEMPT_DYNAMIC stays on in every variant
#   KERNEL_CC         gcc (default) or clang (LLVM=1)
#   KERNEL_LTO        none (default), thin or full; thin/full need clang
#   KERNEL_PATCHES    lanes (default) or none: build pristine upstream source
#   KERNEL_CONFIG_FRAGMENT  file of CONFIG_ lines applied after the profile;
#                     every line is asserted in the resolved config
#   KERNEL_SOURCE_SHA256    required for -rc versions (e.g. 7.4-rc5), which
#                     are fetched from git.kernel.org/torvalds/t/ and have
#                     no kernel.org sha256sums.asc entry; RCs need VARIANT
#
# Each build is its own kernel, as Debian does it: the build number goes into
# the kernel release (7.2.10-<N>-smoothkernel) and the package version
# (7.2.10-<N>), so a new build installs alongside the running kernel instead
# of replacing its modules, and apt sees every build as an upgrade. The
# linux-image-smoothkernel and linux-headers-smoothkernel metapackages depend
# on this build's packages; a system that installs them follows every new
# kernel through ordinary apt upgrades.
#
# Signing (see docs/signing.md). All optional; unset builds an unsigned
# kernel, which runs only with Secure Boot off.
#   MODULE_SIGNING_KEY   PEM holding the module-signing private key AND its
#                        certificate. Packaged modules are signed with it and
#                        the certificate is embedded in the kernel's builtin
#                        trusted keyring, so shipped modules load without any
#                        per-machine enrolment. Unset => the kernel generates
#                        an ephemeral throwaway key at build time.
#   SECUREBOOT_SIGNING_KEY   private key (PEM) used to sign the kernel IMAGE
#   SECUREBOOT_SIGNING_CERT  matching certificate (PEM) for that key
#                        Both required together. Without them the image has no
#                        EFI signature and shim refuses it on a Secure Boot
#                        machine with "bad shim signature".

set -euo pipefail

: "${KERNEL_VERSION:?KERNEL_VERSION required (e.g. 6.18.22)}"
: "${LOCALVERSION:?LOCALVERSION required (e.g. -smoothkernel)}"
[[ "$LOCALVERSION" == -* ]] || { echo "LOCALVERSION must start with '-'"; exit 1; }

MODULE_SIGNING_KEY="${MODULE_SIGNING_KEY:-}"
SECUREBOOT_SIGNING_KEY="${SECUREBOOT_SIGNING_KEY:-}"
SECUREBOOT_SIGNING_CERT="${SECUREBOOT_SIGNING_CERT:-}"

# Fail early on a half-configured signing setup rather than silently shipping
# an unsigned image that only fails later, on a Secure Boot machine.
if [[ -n "$SECUREBOOT_SIGNING_KEY" || -n "$SECUREBOOT_SIGNING_CERT" ]]; then
    if [[ -z "$SECUREBOOT_SIGNING_KEY" || -z "$SECUREBOOT_SIGNING_CERT" ]]; then
        echo "ERROR: SECUREBOOT_SIGNING_KEY and SECUREBOOT_SIGNING_CERT must be set together" >&2
        exit 1
    fi
    for f in "$SECUREBOOT_SIGNING_KEY" "$SECUREBOOT_SIGNING_CERT"; do
        [[ -r "$f" ]] || { echo "ERROR: cannot read Secure Boot signing material: $f" >&2; exit 1; }
    done
fi
if [[ -n "$MODULE_SIGNING_KEY" && ! -r "$MODULE_SIGNING_KEY" ]]; then
    echo "ERROR: cannot read MODULE_SIGNING_KEY: $MODULE_SIGNING_KEY" >&2
    exit 1
fi

DEB_ARCH="${DEB_ARCH:-amd64}"
OUT_DIR="${OUT_DIR:-$(pwd)/out}"
BUILD_THREADS="${BUILD_THREADS:-$(nproc)}"
CACHYOS_PATCHSET="${CACHYOS_PATCHSET:-cachyos-$KERNEL_VERSION}"
NOBARA_PATCHSET="${NOBARA_PATCHSET:-nobara-picks}"
POST_NOBARA_PATCHSET="${POST_NOBARA_PATCHSET:-post-nobara-$KERNEL_VERSION}"
MODE="${MODE:-build}"
STRIP_DEBUG_INFO="${STRIP_DEBUG_INFO:-1}"
KERNEL_DEFCONFIG="${KERNEL_DEFCONFIG:-defconfig}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG_SOURCE="${CONFIG_SOURCE:-$ROOT/configs/smooth-$DEB_ARCH.config}"

VARIANT="${VARIANT:-}"
KERNEL_BORE="${KERNEL_BORE:-1}"
KERNEL_HZ="${KERNEL_HZ:-1000}"
KERNEL_PREEMPT="${KERNEL_PREEMPT:-full}"
KERNEL_CC="${KERNEL_CC:-gcc}"
KERNEL_LTO="${KERNEL_LTO:-none}"
KERNEL_PATCHES="${KERNEL_PATCHES:-lanes}"
KERNEL_CONFIG_FRAGMENT="${KERNEL_CONFIG_FRAGMENT:-}"
KERNEL_SOURCE_SHA256="${KERNEL_SOURCE_SHA256:-}"

die() { echo "ERROR: $*" >&2; exit 1; }

case "$KERNEL_BORE" in 0|1) ;; *) die "KERNEL_BORE must be 0 or 1, got '$KERNEL_BORE'" ;; esac
case "$KERNEL_HZ" in 100|250|300|500|1000) ;; *) die "KERNEL_HZ must be 100, 250, 300, 500 or 1000, got '$KERNEL_HZ'" ;; esac
case "$KERNEL_PREEMPT" in none|voluntary|full|lazy) ;; *) die "KERNEL_PREEMPT must be none, voluntary, full or lazy, got '$KERNEL_PREEMPT'" ;; esac
case "$KERNEL_CC" in gcc|clang) ;; *) die "KERNEL_CC must be gcc or clang, got '$KERNEL_CC'" ;; esac
case "$KERNEL_LTO" in none|thin|full) ;; *) die "KERNEL_LTO must be none, thin or full, got '$KERNEL_LTO'" ;; esac
case "$KERNEL_PATCHES" in lanes|none) ;; *) die "KERNEL_PATCHES must be lanes or none, got '$KERNEL_PATCHES'" ;; esac
if [[ "$KERNEL_LTO" != none && "$KERNEL_CC" != clang ]]; then
    die "KERNEL_LTO=$KERNEL_LTO needs KERNEL_CC=clang"
fi

IS_RC=0
if [[ "$KERNEL_VERSION" =~ ^[0-9]+\.[0-9]+-rc[0-9]+$ ]]; then
    IS_RC=1
elif [[ ! "$KERNEL_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    die "KERNEL_VERSION must be x.y, x.y.z or x.y-rcN, got '$KERNEL_VERSION'"
fi

if [[ -n "$VARIANT" ]]; then
    [[ "$VARIANT" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] \
        || die "VARIANT must be lowercase letters, digits and single hyphens, got '$VARIANT'"
    [[ "$MODE" != "update-config" ]] \
        || die "VARIANT builds must not refresh the canonical configs (MODE=update-config)"
    if [[ -n "$KERNEL_CONFIG_FRAGMENT" && ! -r "$KERNEL_CONFIG_FRAGMENT" ]]; then
        die "cannot read KERNEL_CONFIG_FRAGMENT: $KERNEL_CONFIG_FRAGMENT"
    fi
    # Its own release and output: an experiment can never be mistaken for, or
    # uploaded as, the production kernel.
    LOCALVERSION="${LOCALVERSION}-exp-${VARIANT}"
    OUT_DIR="$OUT_DIR/experimental/$VARIANT"
else
    # The production kernel is exactly the profile. Refuse experiment knobs
    # rather than build a "production" kernel that is not.
    nondefault=()
    [[ "$KERNEL_BORE" == 1 ]]        || nondefault+=("KERNEL_BORE=$KERNEL_BORE")
    [[ "$KERNEL_HZ" == 1000 ]]       || nondefault+=("KERNEL_HZ=$KERNEL_HZ")
    [[ "$KERNEL_PREEMPT" == full ]]  || nondefault+=("KERNEL_PREEMPT=$KERNEL_PREEMPT")
    [[ "$KERNEL_CC" == gcc ]]        || nondefault+=("KERNEL_CC=$KERNEL_CC")
    [[ "$KERNEL_LTO" == none ]]      || nondefault+=("KERNEL_LTO=$KERNEL_LTO")
    [[ "$KERNEL_PATCHES" == lanes ]] || nondefault+=("KERNEL_PATCHES=$KERNEL_PATCHES")
    [[ -z "$KERNEL_CONFIG_FRAGMENT" ]] || nondefault+=("KERNEL_CONFIG_FRAGMENT")
    if [[ ${#nondefault[@]} -gt 0 ]]; then
        die "${nondefault[*]} only apply to experimental builds; set VARIANT"
    fi
    [[ "$IS_RC" == 0 ]] || die "release candidate $KERNEL_VERSION builds only as an experimental VARIANT"
fi
if [[ "$IS_RC" == 1 && -z "$KERNEL_SOURCE_SHA256" ]]; then
    die "$KERNEL_VERSION has no kernel.org checksum file; pin KERNEL_SOURCE_SHA256"
fi

case "$DEB_ARCH" in
    amd64)
        KERNEL_ARCH="${KERNEL_ARCH:-x86}"
        if [[ -z "${CROSS_COMPILE+x}" && "$(uname -m)" != "x86_64" ]]; then
            CROSS_COMPILE="x86_64-linux-gnu-"
        else
            CROSS_COMPILE="${CROSS_COMPILE:-}"
        fi
        ;;
    arm64)
        KERNEL_ARCH="${KERNEL_ARCH:-arm64}"
        if [[ -z "${CROSS_COMPILE+x}" && "$(uname -m)" != "aarch64" && "$(uname -m)" != "arm64" ]]; then
            CROSS_COMPILE="aarch64-linux-gnu-"
        else
            CROSS_COMPILE="${CROSS_COMPILE:-}"
        fi
        ;;
    *)
        echo "ERROR: unsupported DEB_ARCH '$DEB_ARCH' (expected amd64 or arm64)" >&2
        exit 1
        ;;
esac

BUILD_DIR="$ROOT/build/kernel-$KERNEL_VERSION-$DEB_ARCH${VARIANT:+-exp-$VARIANT}"
KERNEL_MAJOR="${KERNEL_VERSION%%.*}"
SRC_DIR="linux-$KERNEL_VERSION"
if [[ "$IS_RC" == 1 ]]; then
    # Mainline RCs are published as git.kernel.org snapshot tarballs only.
    TARBALL="linux-$KERNEL_VERSION.tar.gz"
    SOURCE_URL="https://git.kernel.org/torvalds/t/$TARBALL"
    SHA_FILE=""
    # Debian orders 7.4~rc5 below 7.4, so the final release is an upgrade.
    UPSTREAM_DEB_VERSION="${KERNEL_VERSION/-rc/~rc}"
else
    TARBALL="linux-$KERNEL_VERSION.tar.xz"
    SOURCE_URL="https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_MAJOR}.x/$TARBALL"
    SHA_FILE="sha256sums.asc"
    UPSTREAM_DEB_VERSION="$KERNEL_VERSION"
fi
PATCH_ROOT="$ROOT/patches"
VERSIONED_CONFIG_DIR="$ROOT/configs/$KERNEL_VERSION"
VERSIONED_CONFIG="$VERSIONED_CONFIG_DIR/smooth-$DEB_ARCH.config"

# The config keeps the plain LOCALVERSION. A package build adds the build
# number through a localversion file in the source tree, which the kernel puts
# ahead of CONFIG_LOCALVERSION (scripts/setlocalversion). Kept out of the
# config, it stays out of autoconf.h, which every file includes, so a new
# build number does not change what is compiled and ccache can reuse it.
#
# KERNEL_RELEASE here is the expected value; after configuration it is replaced
# by what the tree itself reports (make kernelrelease), which differs for x.y
# and x.y-rcN versions (7.4 -> 7.4.0, 7.4-rc5 -> 7.4.0-rc5).
if [[ "$MODE" != "update-config" ]]; then
    BUILD_NUMBER="$("$ROOT/recipes/build-number.sh")"
    KERNEL_RELEASE="${KERNEL_VERSION}-${BUILD_NUMBER}${LOCALVERSION}"   # e.g. 7.2.10-68-smoothkernel
    PKG_VERSION="${UPSTREAM_DEB_VERSION}-${BUILD_NUMBER}"               # e.g. 7.2.10-68
    if [[ -n "$VARIANT" ]]; then
        # ~ sorts below the production build of the same number. Debian
        # revisions allow no hyphen, so the variant's hyphens become dots.
        PKG_VERSION="${PKG_VERSION}~exp.${VARIANT//-/.}"                # e.g. 7.2.10-68~exp.bore.off
    fi
fi

# Make arguments shared by every invocation (olddefconfig, kernelrelease and
# the package build), so the compiler that resolves the config is the one
# that builds it. The package build runs with MAKEFLAGS unset, so a compiler
# passed only through MAKEFLAGS would configure for one compiler and build
# with another; it belongs here instead.
kernel_make_args=(ARCH="$KERNEL_ARCH" KBUILD_DEBARCH="$DEB_ARCH")
if [[ -n "$CROSS_COMPILE" ]]; then
    kernel_make_args+=(CROSS_COMPILE="$CROSS_COMPILE")
fi
if [[ "$KERNEL_CC" == clang ]]; then
    kernel_make_args+=(LLVM=1)
fi

kernel_make() {
    make "${kernel_make_args[@]}" "$@"
}

apply_patch_stack() {
    local patch_dir="$1"
    local patch found=0

    if [[ ! -d "$patch_dir" ]]; then
        # Not fatal (a lane may be empty for a version), but never silent: a
        # misnamed lane builds a kernel without its patches. The resolved
        # config check after the profile fails if that dropped BORE.
        echo "==> WARNING: patch lane $patch_dir does not exist; skipping it"
        return 0
    fi

    while IFS= read -r patch; do
        [[ -n "$patch" ]] || continue
        if [[ $found -eq 0 ]]; then
            echo "==> applying patches from $patch_dir"
            found=1
        fi
        echo "    -> $(basename "$patch")"
        patch -Np1 < "$patch"
    done < <(find "$patch_dir" -maxdepth 1 -type f -name '*.patch' | sort)
}

add_headers_virtual_provides() {
    local deb="$1"
    local tmp control version provides

    tmp="$(mktemp -d)"
    dpkg-deb -R "$deb" "$tmp" >/dev/null
    control="$tmp/DEBIAN/control"
    version="$(sed -n 's/^Version: //p' "$control" | head -1)"
    provides="linux-headers (= ${version})"

    if grep -q '^Provides:' "$control"; then
        if ! grep -Eq '(^Provides:|,)[[:space:]]*linux-headers([[:space:],(]|$)' "$control"; then
            sed -i "s/^Provides: /Provides: ${provides}, /" "$control"
        fi
    else
        sed -i "/^Version: /a Provides: ${provides}" "$control"
    fi

    add_headers_postinst "$tmp"
    add_headers_tool_depends "$tmp"

    dpkg-deb -b "$tmp" "${deb}.patched" >/dev/null
    mv "${deb}.patched" "$deb"
    rm -rf "$tmp"
}

# bindeb-pkg's headers package has no maintainer scripts. The image's postinst
# runs /etc/kernel/postinst.d/dkms, which skips a kernel whose headers aren't
# configured yet, and apt is free to configure the image first. Debian's
# headers packages rerun /etc/kernel/header_postinst.d (DKMS's hook) when they
# are configured; without that, nothing ever builds DKMS modules for the new
# kernel. A SmoothNAS box upgraded that way booted 7.2.14-83 without ZFS.
add_headers_postinst() {
    local root="$1"
    local package krel postinst

    package="$(sed -n 's/^Package: //p' "$root/DEBIAN/control" | head -1)"
    krel="${package#linux-headers-}"
    if [[ -z "$krel" || "$krel" == "$package" ]]; then
        echo "ERROR: cannot derive the kernel release from headers package '$package'" >&2
        exit 1
    fi
    postinst="$root/DEBIAN/postinst"
    if [[ -e "$postinst" ]]; then
        echo "ERROR: bindeb-pkg now ships a headers postinst; merge the DKMS hook into it" >&2
        exit 1
    fi
    cat > "$postinst" <<EOF
#!/bin/sh
set -e

# Added by SmoothKernel: build DKMS modules for ${krel} once its headers are
# configured, as Debian's linux-headers packages do.
[ "\$1" = configure ] || exit 0
if [ -d /etc/kernel/header_postinst.d ]; then
	DEB_MAINT_PARAMS="\$*" run-parts --report --exit-on-error --arg="${krel}" \\
		/etc/kernel/header_postinst.d
fi
exit 0
EOF
    chmod 755 "$postinst"
}

# The headers package ships prebuilt host tools that every out-of-tree module
# build runs (objtool on x86 links libelf; sign-file links libcrypto), but
# bindeb-pkg declares no Depends. On a system without libelf, DKMS can't build
# a single module. Declare the libraries those tools link, and fail the build
# if one links a library this map doesn't know, rather than ship a package
# that installs but can't build.
add_headers_tool_depends() {
    local root="$1"
    local control="$root/DEBIAN/control"
    local -A pkg_for=(
        [libelf.so.1]="libelf1t64 | libelf1"
        [libcrypto.so.3]="libssl3t64 | libssl3"
        [libz.so.1]="zlib1g"
        [libzstd.so.1]="libzstd1"
        [liblzma.so.5]="liblzma5"
    )
    local -A needed=()
    local f lib unknown=""

    while IFS= read -r -d '' f; do
        [[ "$(head -c 4 "$f" 2>/dev/null | od -An -tx1 | tr -d ' \n')" == 7f454c46 ]] || continue
        while read -r lib; do
            case "$lib" in
                libc.so.*|libm.so.*|libpthread.so.*|libdl.so.*|librt.so.*|ld-linux*) ;;
                *)
                    if [[ -n "${pkg_for[$lib]:-}" ]]; then
                        needed[$lib]=1
                    else
                        unknown+=" ${f#"$root"/} needs $lib;"
                    fi
                    ;;
            esac
        done < <(readelf -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
    done < <(find "$root" -path "$root/DEBIAN" -prune -o -type f -perm -u+x -print0)

    if [[ -n "$unknown" ]]; then
        echo "ERROR: headers host tools link libraries with no package mapping:$unknown" >&2
        echo "       add them to add_headers_tool_depends in recipes/build-kernel.sh" >&2
        exit 1
    fi
    [[ ${#needed[@]} -gt 0 ]] || return 0

    local depends="" l
    for l in $(printf '%s\n' "${!needed[@]}" | sort); do
        depends+="${depends:+, }${pkg_for[$l]}"
    done
    echo "    headers Depends: $depends"
    if grep -q '^Depends:' "$control"; then
        sed -i "s/^Depends: /Depends: ${depends}, /" "$control"
    else
        sed -i "/^Version: /a Depends: ${depends}" "$control"
    fi
}

# Lay out, under <root>, the boot-newest script, the /etc/kernel hooks that run
# it (before GRUB's zz-update-grub) and the maintainer scripts that apply it
# when the package itself is installed or removed.
add_boot_newest_hooks() {
    local root="$1" dir
    install -d "$root/usr/share/smoothkernel"
    sed "s/@LOCALVERSION@/${LOCALVERSION}/g" "$ROOT/templates/boot-newest-kernel.in" \
        > "$root/usr/share/smoothkernel/boot-newest"
    chmod 755 "$root/usr/share/smoothkernel/boot-newest"
    sh -n "$root/usr/share/smoothkernel/boot-newest"
    for dir in postinst.d postrm.d; do
        install -d "$root/etc/kernel/$dir"
        cat > "$root/etc/kernel/$dir/zy-smoothkernel-boot-newest" <<'HOOK'
#!/bin/sh
# linux-image-smoothkernel: keep GRUB on the newest installed SmoothKernel.
# zz-update-grub runs after this and writes it into grub.cfg.
[ -x /usr/share/smoothkernel/boot-newest ] || exit 0
exec /usr/share/smoothkernel/boot-newest
HOOK
        chmod 755 "$root/etc/kernel/$dir/zy-smoothkernel-boot-newest"
        echo "/etc/kernel/$dir/zy-smoothkernel-boot-newest" >> "$root/DEBIAN/conffiles"
    done
    # The kernel this package depends on is configured before the package, so
    # its hooks ran without this one; apply it now, as zz-update-grub would.
    cat > "$root/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
	/usr/share/smoothkernel/boot-newest
	if command -v update-grub >/dev/null 2>&1 && [ -e /boot/grub/grub.cfg ]; then
		update-grub
	fi
fi
POSTINST
    cat > "$root/DEBIAN/postrm" <<'POSTRM'
#!/bin/sh
set -e
if [ "$1" = remove ] || [ "$1" = purge ]; then
	rm -f /etc/default/grub.d/50-smoothkernel.cfg
	if command -v update-grub >/dev/null 2>&1 && [ -e /boot/grub/grub.cfg ]; then
		update-grub
	fi
fi
POSTRM
    chmod 755 "$root/DEBIAN/postinst" "$root/DEBIAN/postrm"
}

# Build a metapackage <name>_<PKG_VERSION>_<arch>.deb that depends on exactly
# this build's <target>. Systems install the metapackage; each new build's
# metapackage pulls in that build's kernel through an ordinary apt upgrade.
#
# With "boot-newest" as a fourth argument it also carries the kernel hooks that
# keep GRUB booting the newest installed SmoothKernel (see
# templates/boot-newest-kernel.in).
build_metapackage() {
    local name="$1" target="$2" description="$3" extra="${4:-}"
    local tmp deb maintainer
    # Same maintainer as the packages bindeb-pkg built in this run.
    maintainer="$(dpkg-deb -f "$OUT_DIR/linux-image-${KERNEL_RELEASE}_${PKG_VERSION}_${DEB_ARCH}.deb" Maintainer)"
    tmp="$(mktemp -d)"
    mkdir -p "$tmp/DEBIAN"
    if [[ "$extra" == boot-newest ]]; then
        add_boot_newest_hooks "$tmp"
    fi
    cat > "$tmp/DEBIAN/control" <<CONTROL
Package: ${name}
Version: ${PKG_VERSION}
Architecture: ${DEB_ARCH}
Maintainer: ${maintainer}
Section: kernel
Priority: optional
Depends: ${target} (= ${PKG_VERSION})
Description: ${description}
 Depends on the current SmoothKernel build, so installing this package
 keeps the system on the newest SmoothKernel through apt upgrades.
CONTROL
    deb="$OUT_DIR/${name}_${PKG_VERSION}_${DEB_ARCH}.deb"
    dpkg-deb --root-owner-group -b "$tmp" "$deb" >/dev/null
    rm -rf "$tmp"
    echo "    built $(basename "$deb")"
}

# Sign the kernel image inside a built linux-image .deb, so the packaged
# vmlinuz carries an EFI signature and shim will load it under Secure Boot.
# bindeb-pkg has no signing step of its own, so this unpacks, signs, repacks —
# the same approach add_headers_virtual_provides() already uses.
sign_kernel_image_in_deb() {
    local deb="$1"
    local tmp img

    tmp="$(mktemp -d)"
    dpkg-deb -R "$deb" "$tmp" >/dev/null

    # -print -quit rather than `| head -1`: under `set -o pipefail` find takes
    # SIGPIPE when head exits early, which fails the whole script silently.
    img="$(find "$tmp/boot" -maxdepth 1 -name 'vmlinuz-*' -print -quit)"
    if [[ -z "$img" ]]; then
        echo "ERROR: no vmlinuz found in $(basename "$deb")" >&2
        rm -rf "$tmp"; exit 1
    fi

    sbsign --key "$SECUREBOOT_SIGNING_KEY" --cert "$SECUREBOOT_SIGNING_CERT" \
           --output "$img.signed" "$img"
    mv "$img.signed" "$img"

    # Verify before repacking. sbsign exiting 0 is not proof the signature is
    # attached and readable, and an unbootable kernel discovered on the test
    # machine is far more expensive than failing here.
    if ! sbverify --list "$img" 2>&1 | grep -q 'signature'; then
        echo "ERROR: signed image has no readable signature table" >&2
        sbverify --list "$img" 2>&1 | sed 's/^/    /' >&2
        rm -rf "$tmp"; exit 1
    fi

    dpkg-deb -b "$tmp" "${deb}.signed" >/dev/null
    mv "${deb}.signed" "$deb"
    rm -rf "$tmp"
    echo "    signed $(basename "$deb")"
}

# Assert that what we built matches what we intended to build. Called after
# packaging; failures here are release-blocking, not advisory.
verify_signing() {
    local deb="$1"
    local tmp img mod signer

    tmp="$(mktemp -d)"
    dpkg-deb -R "$deb" "$tmp" >/dev/null

    if [[ -n "$MODULE_SIGNING_KEY" ]]; then
        mod="$(find "$tmp/lib/modules" -name '*.ko*' -print -quit 2>/dev/null)"
        if [[ -z "$mod" ]]; then
            echo "ERROR: no module found to verify signing against" >&2
            rm -rf "$tmp"; exit 1
        fi
        # .ko.xz has to be decompressed before modinfo can read the signature.
        case "$mod" in
            *.xz) xz -dk "$mod" 2>/dev/null; mod="${mod%.xz}" ;;
            *.zst) zstd -dq -k "$mod" 2>/dev/null; mod="${mod%.zst}" ;;
        esac
        signer="$(modinfo -F signer "$mod" 2>/dev/null | head -1)"
        if [[ -z "$signer" ]]; then
            echo "ERROR: packaged module $(basename "$mod") is UNSIGNED" >&2
            rm -rf "$tmp"; exit 1
        fi
        if [[ "$signer" == "Build time autogenerated kernel key" ]]; then
            echo "ERROR: packaged module signed with the ephemeral build key" >&2
            echo "       despite MODULE_SIGNING_KEY being set." >&2
            rm -rf "$tmp"; exit 1
        fi
        echo "    module signer: $signer"
    fi

    if [[ -n "$SECUREBOOT_SIGNING_KEY" ]]; then
        img="$(find "$tmp/boot" -maxdepth 1 -name 'vmlinuz-*' -print -quit)"
        if ! sbverify --list "$img" 2>&1 | grep -q 'signature'; then
            echo "ERROR: packaged kernel image is not Secure Boot signed" >&2
            rm -rf "$tmp"; exit 1
        fi
        echo "    image signature: present"
    fi

    rm -rf "$tmp"
}

apply_smoothkernel_profile() {
    echo "==> applying SmoothKernel profile"

    scripts/config --enable MODULES \
                   --enable MODULE_SIG \
                   --enable MODULE_SIG_ALL \
                   --enable MODULE_SIG_SHA256 \
                   --disable MODULE_SIG_SHA1 \
                   --disable MODULE_SIG_SHA384 \
                   --disable MODULE_SIG_SHA512 \
                   --disable MODULE_SIG_SHA3_256 \
                   --disable MODULE_SIG_SHA3_384 \
                   --disable MODULE_SIG_SHA3_512

    # Production: full preemption (dynamic), HZ=1000, BORE. A VARIANT may
    # change each one independently (checked again in check_resolved_config).
    local hz preempt_sym
    for hz in 100 250 300 500 1000; do
        if [[ "$hz" == "$KERNEL_HZ" ]]; then
            scripts/config --enable "HZ_$hz"
        else
            scripts/config --disable "HZ_$hz"
        fi
    done
    case "$KERNEL_PREEMPT" in
        none)      preempt_sym=PREEMPT_NONE ;;
        voluntary) preempt_sym=PREEMPT_VOLUNTARY ;;
        full)      preempt_sym=PREEMPT ;;
        lazy)      preempt_sym=PREEMPT_LAZY ;;
    esac
    scripts/config --disable PREEMPT_NONE \
                   --disable PREEMPT_VOLUNTARY \
                   --disable PREEMPT \
                   --disable PREEMPT_LAZY \
                   --enable "$preempt_sym" \
                   --enable PREEMPT_DYNAMIC
    if [[ "$KERNEL_BORE" == 1 ]]; then
        scripts/config --enable SCHED_BORE
    else
        scripts/config --disable SCHED_BORE
    fi

    if [[ "$STRIP_DEBUG_INFO" = "1" ]]; then
        echo "==> stripping debug-info bloat"
        scripts/config --disable DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT \
                       --disable DEBUG_INFO_DWARF5 \
                       --disable DEBUG_INFO_DWARF4 \
                       --disable DEBUG_INFO_REDUCED \
                       --enable DEBUG_INFO_NONE \
                       --disable DEBUG_INFO_BTF \
                       --disable SYSTEM_TRUSTED_KEYS \
                       --disable SYSTEM_REVOCATION_KEYS
    fi

    # Module signing key. Must come after the block above, which clears
    # SYSTEM_TRUSTED_KEYS.
    #
    # MODULE_SIG_KEY is the PEM the kernel signs modules with. Pointing
    # SYSTEM_TRUSTED_KEYS at the same PEM embeds its certificate in the builtin
    # trusted keyring, so packaged modules are trusted without any per-machine
    # enrolment. DKMS modules are a separate trust domain (per-host MOK) —
    # see docs/signing.md.
    if [[ -n "$MODULE_SIGNING_KEY" ]]; then
        echo "==> signing modules with the supplied release key"
        scripts/config --set-str MODULE_SIG_KEY "$MODULE_SIGNING_KEY" \
                       --set-str SYSTEM_TRUSTED_KEYS "$MODULE_SIGNING_KEY"
    else
        echo "==> WARNING: MODULE_SIGNING_KEY unset — the kernel will generate an"
        echo "    ephemeral module-signing key. Packaged modules will report"
        echo "    signer 'Build time autogenerated kernel key'. Unsigned kernels"
        echo "    run only with Secure Boot off (docs/signing.md)."
    fi

    # NAS / server network-path tuning.
    NET_TUNING="${NET_TUNING:-1}"
    if [[ "$NET_TUNING" = "1" ]]; then
        echo "==> applying NAS network-path tuning"
        scripts/config --enable NET_SCHED \
                       --enable TCP_CONG_ADVANCED \
                       --enable TCP_CONG_BBR \
                       --disable DEFAULT_CUBIC \
                       --enable DEFAULT_BBR \
                       --set-str DEFAULT_TCP_CONG "bbr" \
                       --enable NET_SCH_FQ \
                       --disable DEFAULT_FQ_CODEL \
                       --enable DEFAULT_FQ \
                       --set-str DEFAULT_NET_SCH "fq" \
                       --enable NET_RX_BUSY_POLL \
                       --enable TCP_MD5SIG \
                       --module TCP_CONG_DCTCP
        scripts/config --enable NET_SCH_DEFAULT \
                       --enable DEFAULT_FQ \
                       --set-str DEFAULT_NET_SCH "fq"
    fi

    # Server / appliance general tuning.
    SERVER_TUNING="${SERVER_TUNING:-1}"
    if [[ "$SERVER_TUNING" = "1" ]]; then
        echo "==> applying server / appliance general tuning"
        scripts/config --enable PREEMPT_DYNAMIC \
                       --enable RCU_NOCB_CPU \
                       --enable BLK_WBT_MQ
    fi

    echo "==> applying shared storage / network / workstation support"
    scripts/config --module EXT4_FS \
                   --module XFS_FS \
                   --module BTRFS_FS \
                   --module NTFS3_FS \
                   --module F2FS_FS \
                   --module EXFAT_FS \
                   --module VFAT_FS \
                   --module MSDOS_FS \
                   --module NFS_FS \
                   --module NFSD \
                   --module CIFS
    # Router netfilter path (SmoothRouter). The NFT_* expressions below depend
    # on parents that have no default — NF_TABLES_INET, NF_NAT, NF_FLOW_TABLE —
    # so they are set explicitly; otherwise olddefconfig silently drops the
    # children on a seed that lacks the parents (the arm64 seed did, shipping
    # a kernel with no NAT, no inet tables and no flowtable).
    # scripts/check-router-config.sh asserts the result for every arch.
    scripts/config --enable NETFILTER \
                   --enable NETFILTER_ADVANCED \
                   --module NF_CONNTRACK \
                   --enable NF_CONNTRACK_MARK \
                   --enable NF_CONNTRACK_PROCFS \
                   --module NF_NAT \
                   --module NF_TABLES \
                   --enable NF_TABLES_INET \
                   --enable NF_TABLES_IPV4 \
                   --enable NF_TABLES_IPV6 \
                   --enable NF_TABLES_NETDEV \
                   --module NFT_CT \
                   --module NFT_MASQ \
                   --module NFT_NAT \
                   --module NFT_REJECT \
                   --module NFT_REJECT_INET \
                   --module NFT_LOG \
                   --module NFT_LIMIT \
                   --module NFT_COUNTER \
                   --module NFT_FIB \
                   --module NFT_FIB_INET \
                   --module NFT_FIB_IPV4 \
                   --module NFT_FIB_IPV6 \
                   --module NFT_REDIR \
                   --module NF_FLOW_TABLE \
                   --module NF_FLOW_TABLE_INET \
                   --module NFT_FLOW_OFFLOAD \
                   --module WIREGUARD
    scripts/config --module PPP \
                   --module PPPOX \
                   --module PPPOE \
                   --module PPP_ASYNC \
                   --module VLAN_8021Q \
                   --module BRIDGE \
                   --module IFB \
                   --module NET_SCH_CAKE \
                   --module NET_SCH_HTB \
                   --module LEDS_TRIGGER_NETDEV \
                   --module DUMMY
    scripts/config --module BLK_DEV_NVME \
                   --module ATA \
                   --module SATA_AHCI \
                   --module BLK_DEV_DM \
                   --enable MD \
                   --module USB_STORAGE
    scripts/config --module E1000E \
                   --module IGC \
                   --module IXGBE \
                   --module I40E \
                   --module R8169 \
                   --enable R8169_LEDS \
                   --module ATLANTIC \
                   --module MLX4_EN \
                   --module MLX5_CORE \
                   --module BNXT

    # Appliance driver trim.
    APPLIANCE_TRIM="${APPLIANCE_TRIM:-1}"
    if [[ "$APPLIANCE_TRIM" = "1" ]]; then
        echo "==> trimming cross-flavor-irrelevant legacy / appliance hardware"

        # Keep HTPC / Desktop paths intact in the shared kernel.
        # Real GPU drivers for bare-metal installs; VM display drivers
        # (virtio-vga, QEMU std/bochs) so guest kernels can drive Xorg in
        # KVM/QEMU/PVE. SYSFB_SIMPLEFB + DRM_SIMPLEDRM are intentionally
        # excluded: SIMPLEFB registers a built-in platform device early in
        # start_kernel from EFI GOP screen_info, and on some bare-metal AMD
        # UEFI firmware that registration silently hangs the boot before
        # the kernel banner ever prints (KASLR/SME/mitigations toggles do
        # not unstick it). simpledrm without simplefb has nothing to bind.
        scripts/config --module DRM \
                       --module DRM_RADEON \
                       --module DRM_AMDGPU \
                       --enable DRM_AMDGPU_USERPTR \
                       --enable HSA_AMD \
                       --enable HSA_AMD_SVM \
                       --enable PCI_P2PDMA \
                       --enable DMABUF_MOVE_NOTIFY \
                       --enable HSA_AMD_P2P \
                       --module DRM_NOUVEAU \
                       --module DRM_I915 \
                       --module DRM_XE \
                       --module DRM_VMWGFX \
                       --module DRM_QXL \
                       --module DRM_VBOXVIDEO \
                       --module DRM_VIRTIO_GPU \
                       --enable DRM_VIRTIO_GPU_KMS \
                       --module DRM_BOCHS \
                       --disable DRM_SIMPLEDRM \
                       --disable SYSFB_SIMPLEFB \
                       --enable SOUND \
                       --module SND \
                       --enable WLAN \
                       --module CFG80211 \
                       --module MAC80211 \
                       --enable MEDIA_SUPPORT \
                       --module GAMEPORT \
                       --enable INPUT_JOYSTICK \
                       --enable INPUT_TABLET \
                       --enable INPUT_TOUCHSCREEN \
                       --enable ACCESSIBILITY
        scripts/config --disable HAMRADIO \
                       --disable ISDN \
                       --disable ATM \
                       --disable LAPB \
                       --disable PHONET \
                       --disable SLIP \
                       --disable PARPORT
        scripts/config --disable BATMAN_ADV \
                       --disable IEEE802154 \
                       --disable 6LOWPAN
        scripts/config --disable PCMCIA \
                       --disable MTD
        scripts/config --disable MAC_PARTITION \
                       --disable AMIGA_PARTITION \
                       --disable ATARI_PARTITION \
                       --disable SUN_PARTITION
        scripts/config --disable SCSI_AIC79XX \
                       --disable SCSI_AIC7XXX \
                       --disable SCSI_3W_9XXX \
                       --disable SCSI_QLOGIC_1280 \
                       --disable BLK_DEV_3W_XXXX_RAID
        scripts/config --disable MINIX_FS
        scripts/config --disable COMEDI
    fi

    # Keep the minimal Bluetooth HID path needed for Nobara's controller picks.
    scripts/config --module BT \
                   --module BT_HIDP
    if [[ -f drivers/hid/xpadneo/Kconfig ]]; then
        scripts/config --module HID_XPADNEO
    fi

    # Enable the CachyOS acpi_call pick as a module when the base lane added it
    # (x86-only symbol in drivers/platform/x86; absent on arm64, where this is a
    # no-op). Without this the vendored 0002-acpi-call.patch would be inert.
    if grep -q '^config ACPI_CALL$' drivers/platform/x86/Kconfig 2>/dev/null; then
        scripts/config --module ACPI_CALL
    fi

    case "$KERNEL_LTO" in
        none) scripts/config --enable LTO_NONE --disable LTO_CLANG_THIN --disable LTO_CLANG_FULL ;;
        thin) scripts/config --disable LTO_NONE --enable LTO_CLANG_THIN --disable LTO_CLANG_FULL ;;
        full) scripts/config --disable LTO_NONE --disable LTO_CLANG_THIN --enable LTO_CLANG_FULL ;;
    esac

    if [[ -n "$KERNEL_CONFIG_FRAGMENT" ]]; then
        echo "==> applying config fragment $KERNEL_CONFIG_FRAGMENT"
        # Appended lines override earlier ones; olddefconfig resolves them and
        # check_resolved_config proves each one survived.
        grep -E '^(CONFIG_[A-Za-z0-9_]+=|# CONFIG_[A-Za-z0-9_]+ is not set$)' \
            "$KERNEL_CONFIG_FRAGMENT" >> .config || true
    fi

    scripts/config --set-str LOCALVERSION "$LOCALVERSION"
    kernel_make olddefconfig </dev/null >/dev/null
}

# Assert the requested profile against the resolved .config. olddefconfig
# silently drops a symbol whose dependencies are unmet or that does not exist,
# so "scripts/config --enable SCHED_BORE" on a tree whose BORE patch lane was
# not applied yields a kernel without BORE and no error.
check_resolved_config() {
    local failed=0 line sym want

    expect_config() {
        local sym="$1" want="$2" got
        got="$(grep -E "^CONFIG_${sym}=" .config | head -1 | cut -d= -f2- || true)"
        [[ -n "$got" ]] || got=n
        if [[ "$got" != "$want" ]]; then
            echo "ERROR: resolved config has CONFIG_${sym}=${got}, expected ${want}" >&2
            failed=1
        fi
    }

    expect_config "HZ" "$KERNEL_HZ"
    expect_config PREEMPT_DYNAMIC y
    case "$KERNEL_PREEMPT" in
        none)      expect_config PREEMPT_NONE y ;;
        voluntary) expect_config PREEMPT_VOLUNTARY y ;;
        full)      expect_config PREEMPT y ;;
        lazy)      expect_config PREEMPT_LAZY y ;;
    esac
    if [[ "$KERNEL_BORE" == 1 ]]; then
        expect_config SCHED_BORE y
    else
        expect_config SCHED_BORE n
    fi
    if [[ "$KERNEL_CC" == clang ]]; then
        expect_config CC_IS_CLANG y
    else
        expect_config CC_IS_GCC y
    fi
    case "$KERNEL_LTO" in
        none) expect_config LTO_NONE y ;;
        thin) expect_config LTO_CLANG_THIN y ;;
        full) expect_config LTO_CLANG_FULL y ;;
    esac

    if [[ -n "$KERNEL_CONFIG_FRAGMENT" ]]; then
        while IFS= read -r line; do
            if [[ "$line" =~ ^CONFIG_([A-Za-z0-9_]+)=(.*)$ ]]; then
                sym="${BASH_REMATCH[1]}"; want="${BASH_REMATCH[2]}"
            elif [[ "$line" =~ ^#\ CONFIG_([A-Za-z0-9_]+)\ is\ not\ set$ ]]; then
                sym="${BASH_REMATCH[1]}"; want=n
            else
                continue
            fi
            expect_config "$sym" "$want"
        done < "$KERNEL_CONFIG_FRAGMENT"
    fi

    [[ "$failed" == 0 ]] || die "resolved config does not match the requested profile"
    echo "==> resolved config matches the requested profile"
}

# Record what an experimental build was made from, next to its packages:
# results are only comparable between builds whose manifests differ in the
# one intended variable.
write_variant_manifest() {
    local manifest="$OUT_DIR/${KERNEL_RELEASE}.manifest"
    local lane f
    {
        echo "variant: $VARIANT"
        echo "kernel_release: $KERNEL_RELEASE"
        echo "package_version: $PKG_VERSION"
        echo "smoothkernel_commit: $(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
        echo "smoothkernel_dirty: $(git -C "$ROOT" status --porcelain 2>/dev/null | grep -q . && echo yes || echo no)"
        echo "source: $SOURCE_URL"
        echo "source_sha256: $(sha256sum "$BUILD_DIR/$TARBALL" | cut -d' ' -f1)"
        echo "knobs: KERNEL_BORE=$KERNEL_BORE KERNEL_HZ=$KERNEL_HZ KERNEL_PREEMPT=$KERNEL_PREEMPT KERNEL_CC=$KERNEL_CC KERNEL_LTO=$KERNEL_LTO KERNEL_PATCHES=$KERNEL_PATCHES"
        if [[ -n "$KERNEL_CONFIG_FRAGMENT" ]]; then
            echo "config_fragment_sha256: $(sha256sum "$KERNEL_CONFIG_FRAGMENT" | cut -d' ' -f1)"
        fi
        echo "resolved_config_sha256: $(sha256sum .config | cut -d' ' -f1)"
        echo "compiler: $(grep -E '^CONFIG_CC_VERSION_TEXT=' .config | cut -d= -f2- | tr -d '"')"
        echo "patches:"
        if [[ "$KERNEL_PATCHES" == lanes ]]; then
            for lane in "$CACHYOS_PATCHSET" "$NOBARA_PATCHSET" "$POST_NOBARA_PATCHSET"; do
                [[ -d "$PATCH_ROOT/$lane" ]] || continue
                while IFS= read -r f; do
                    echo "  $lane/$(basename "$f") $(sha256sum "$f" | cut -d' ' -f1)"
                done < <(find "$PATCH_ROOT/$lane" -maxdepth 1 -type f -name '*.patch' | sort)
            done
        fi
    } > "$manifest"
    cp .config "$OUT_DIR/${KERNEL_RELEASE}.config"
    echo "    wrote $(basename "$manifest") and $(basename "$OUT_DIR/${KERNEL_RELEASE}.config")"
}

mkdir -p "$BUILD_DIR" "$OUT_DIR"
cd "$BUILD_DIR"

if [[ ! -f "$TARBALL" ]]; then
    echo "==> downloading $TARBALL"
    curl -fsSL -o "$TARBALL" "$SOURCE_URL"
fi
echo "==> verifying sha256"
if [[ -n "$KERNEL_SOURCE_SHA256" ]]; then
    # An explicit pin wins over the kernel.org file (and is the only check an
    # RC snapshot has).
    printf '%s  %s\n' "$KERNEL_SOURCE_SHA256" "$TARBALL" | sha256sum -c -
else
    if [[ ! -f "$SHA_FILE" ]]; then
        curl -fsSL -O "https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_MAJOR}.x/$SHA_FILE"
    fi
    # Exact filename match: "linux-7.4.tar.xz" must not also match
    # "linux-7.4.1.tar.xz" or a .sign line.
    awk -v f="$TARBALL" '$2 == f' "$SHA_FILE" | grep -q . \
        || die "$TARBALL is not listed in $SHA_FILE"
    awk -v f="$TARBALL" '$2 == f' "$SHA_FILE" | sha256sum -c -
fi

rm -rf "$SRC_DIR"
echo "==> extracting"
tar xf "$TARBALL"
[[ -d "$SRC_DIR" ]] || die "$TARBALL did not extract to $SRC_DIR"

cd "$SRC_DIR"

if [[ "$KERNEL_PATCHES" == lanes ]]; then
    apply_patch_stack "$PATCH_ROOT/$CACHYOS_PATCHSET"
    apply_patch_stack "$PATCH_ROOT/$NOBARA_PATCHSET"
    apply_patch_stack "$PATCH_ROOT/$POST_NOBARA_PATCHSET"
else
    echo "==> KERNEL_PATCHES=none: building pristine upstream source"
fi

echo "==> build arch: DEB_ARCH=$DEB_ARCH ARCH=$KERNEL_ARCH"
if [[ -n "$CROSS_COMPILE" ]]; then
    echo "==> cross compiler prefix: $CROSS_COMPILE"
fi

if [[ -f "$CONFIG_SOURCE" ]]; then
    echo "==> seeding .config from $CONFIG_SOURCE"
    cp "$CONFIG_SOURCE" .config
    kernel_make olddefconfig </dev/null >/dev/null
elif [[ "$MODE" == "update-config" ]]; then
    echo "==> no config at $CONFIG_SOURCE; seeding from $KERNEL_DEFCONFIG"
    kernel_make "$KERNEL_DEFCONFIG" </dev/null >/dev/null
else
    echo "ERROR: CONFIG_SOURCE does not exist: $CONFIG_SOURCE" >&2
    echo "Run 'make kernel-config-update DEB_ARCH=$DEB_ARCH' to create it." >&2
    exit 1
fi

apply_smoothkernel_profile

# Assert the resolved config, not just the seed: olddefconfig drops any
# symbol whose dependencies are unmet, and that is how a kernel without NAT
# shipped for arm64.
check_resolved_config
"$ROOT/scripts/check-router-config.sh" .config

if [[ "$MODE" == "update-config" ]]; then
    echo "==> writing refreshed configs"
    mkdir -p "$VERSIONED_CONFIG_DIR"
    cp .config "$CONFIG_SOURCE"
    cp .config "$VERSIONED_CONFIG"
    echo "==> wrote $CONFIG_SOURCE"
    echo "==> wrote $VERSIONED_CONFIG"
    exit 0
fi

# The build number, ahead of CONFIG_LOCALVERSION (see KERNEL_RELEASE above).
# The .deb names checked below confirm the resulting release.
printf '%s\n' "-${BUILD_NUMBER}" > localversion-00-build

# The release the tree will actually build. It differs from the constructed
# value for x.y and x.y-rcN versions, whose Makefile reports x.y.0[-rcN].
expected_release="$KERNEL_RELEASE"
# kernelrelease reads CONFIG_LOCALVERSION from include/config/auto.conf, which
# olddefconfig leaves stale (it still holds the seed's value); syncconfig
# regenerates it from the final .config, as the package build would.
env -u LOCALVERSION -u MAKEFLAGS make "${kernel_make_args[@]}" -s syncconfig </dev/null >/dev/null
KERNEL_RELEASE="$(env -u LOCALVERSION -u MAKEFLAGS make "${kernel_make_args[@]}" -s kernelrelease)"
[[ -n "$KERNEL_RELEASE" ]] || die "make kernelrelease printed nothing"
if [[ "$KERNEL_RELEASE" != "$expected_release" ]]; then
    echo "==> kernel release is $KERNEL_RELEASE (not $expected_release)"
fi

echo "==> building (-j${BUILD_THREADS})"
date
# Recursive make must not inherit LOCALVERSION from the top-level wrapper,
# or bindeb-pkg appends the suffix on top of CONFIG_LOCALVERSION again.
env -u LOCALVERSION -u MAKEFLAGS make "${kernel_make_args[@]}" -j"$BUILD_THREADS" \
    KDEB_PKGVERSION="$PKG_VERSION" bindeb-pkg
date

echo "==> collecting .debs into $OUT_DIR"
shopt -s nullglob
moved=()
# bindeb-pkg produces linux-image / linux-image-dbg / linux-headers /
# linux-libc-dev for KERNEL_RELEASE, versioned PKG_VERSION. Exact names: a
# glob would also take linux-image-<release>-dbg, and stale debs from an
# earlier build left in the build directory.
for f in "../linux-image-${KERNEL_RELEASE}_${PKG_VERSION}_${DEB_ARCH}.deb" \
         "../linux-headers-${KERNEL_RELEASE}_${PKG_VERSION}_${DEB_ARCH}.deb" \
         "../linux-libc-dev_${PKG_VERSION}_${DEB_ARCH}.deb"; do
    if [[ ! -f "$f" ]]; then
        echo "ERROR: bindeb-pkg did not produce $(basename "$f")" >&2
        ls -la ../ | grep '\.deb$' >&2
        exit 1
    fi
    dest="$OUT_DIR/$(basename "$f")"
    cp -v "$f" "$dest"
    if [[ "$(basename "$dest")" == linux-headers-* ]]; then
        add_headers_virtual_provides "$dest"
    fi
    if [[ "$(basename "$dest")" == linux-image-* ]]; then
        if [[ -n "$SECUREBOOT_SIGNING_KEY" ]]; then
            echo "==> Secure Boot signing $(basename "$dest")"
            sign_kernel_image_in_deb "$dest"
        else
            echo "==> WARNING: no SECUREBOOT_SIGNING_KEY — kernel image is unsigned"
            echo "    and shim will reject it on a Secure Boot machine."
        fi
        echo "==> verifying signing of $(basename "$dest")"
        verify_signing "$dest"
    fi
    moved+=("$f")
done
if [[ ${#moved[@]} -lt 3 ]]; then
    echo "ERROR: expected image + headers + libc-dev .debs for ${KERNEL_RELEASE} (${PKG_VERSION}), got ${#moved[@]}" >&2
    ls -la ../ | grep '\.deb$' >&2
    exit 1
fi

if [[ -n "$VARIANT" ]]; then
    # linux-libc-dev is a single unversioned package name shared by every
    # kernel: publishing an experiment's copy would replace the production
    # userspace headers. Metapackages would make apt follow the experiment.
    rm -f "$OUT_DIR/linux-libc-dev_${PKG_VERSION}_${DEB_ARCH}.deb"
    write_variant_manifest
    echo "==> done. Built experimental ${KERNEL_RELEASE} (${PKG_VERSION}) in $OUT_DIR"
    echo "    image + headers only: no linux-libc-dev, no metapackages. Install with"
    echo "    apt install ./linux-{image,headers}-${KERNEL_RELEASE}_*.deb and pick it in GRUB."
    exit 0
fi

echo "==> building metapackages"
build_metapackage linux-image-smoothkernel "linux-image-${KERNEL_RELEASE}" \
    "SmoothKernel image (latest build)" boot-newest
build_metapackage linux-headers-smoothkernel "linux-headers-${KERNEL_RELEASE}" \
    "SmoothKernel headers (latest build)"
echo "==> done. Built ${#moved[@]} .debs + 2 metapackages for ${KERNEL_RELEASE} in $OUT_DIR"
