# Building SmoothKernel

This guide covers local builds of the kernel and OpenZFS packages. It is written
for maintainers and downstream package builders; normal Smooth* users consume
these packages through apt.

## Build Host

The supported build host is Debian or Ubuntu with a modern toolchain. The GitHub
release workflow currently runs amd64 builds on `ubuntu-24.04` and arm64 builds
on `ubuntu-24.04-arm`, so those are the reference CI environments.

Install the same dependency set used by CI:

```sh
sudo apt-get update
sudo apt-get install -y \
  build-essential bc bison flex libelf-dev libssl-dev libncurses-dev \
  libdw-dev pahole rsync debhelper kmod fakeroot dpkg-dev cpio xz-utils zstd \
  autoconf automake libtool gawk dh-python dh-dkms po-debconf lsb-release \
  uuid-dev libudev-dev libblkid-dev libtirpc-dev libcurl4-openssl-dev \
  libaio-dev libattr1-dev libffi-dev zlib1g-dev libpam0g-dev \
  python3 python3-dev python3-all-dev python3-cffi python3-setuptools python3-packaging python3-sphinx \
  python3-distlib parted
```

Expect a kernel build to need many GB of disk and substantial CPU time. Keep
`BUILD_THREADS` below the point where the machine swaps; a slow no-swap build is
better than a highly parallel build that OOMs.

## Build Environment

Copy the example environment and review it before building:

```sh
cp examples/smooth.env build.env
$EDITOR build.env
make show
```

`Makefile` includes `build.env` by default. To use a different file:

```sh
make ENV_FILE=/path/to/my-build.env show
make ENV_FILE=/path/to/my-build.env kernel DEB_ARCH=amd64
```

## Environment Variables

| Variable | Required | Default | Meaning |
|---|---:|---|---|
| `KERNEL_VERSION` | yes | none | Kernel.org version to build, for example `7.2.15`. Release candidates (`7.4-rc5`) build only as an experimental `VARIANT`. |
| `LOCALVERSION` | yes | none | Kernel release suffix. The checked-in examples use `-smoothkernel`, producing package names such as `linux-image-7.2.15-87-smoothkernel`. |
| `ZFS_VERSION` | yes for `make zfs` | none | OpenZFS release version, for example `2.4.2`. |
| `DEB_ARCH` | no | `amd64` | Debian architecture to build: `amd64` or `arm64`. |
| `CONFIG_SOURCE` | no | `configs/smooth-$(DEB_ARCH).config` in the example | Seed `.config`. |
| `CACHYOS_PATCHSET` | no | `cachyos-$(KERNEL_VERSION)` | First patch lane under `patches/`. |
| `NOBARA_PATCHSET` | no | `nobara-picks` | Second patch lane under `patches/`. |
| `POST_NOBARA_PATCHSET` | no | `post-nobara-$(KERNEL_VERSION)` | Final patch lane under `patches/`. |
| `OUT_DIR` | no | `$(pwd)/out` | Where finished `.deb` files are copied. |
| `BUILD_THREADS` | no | `$(nproc)` | Parallelism for kernel and ZFS builds. |
| `STRIP_DEBUG_INFO` | no | `1` | Disables kernel debug info and debug package generation to reduce build size and package size. |
| `NET_TUNING` | no | `1` | Enables BBR/FQ and related network-path options in the build profile. |
| `SERVER_TUNING` | no | `1` | Enables general appliance/server config toggles. |
| `APPLIANCE_TRIM` | no | `1` | Trims hardware families outside the Smooth* support target while preserving desktop/HTPC basics. |

## Kernel Build

```sh
make kernel DEB_ARCH=amd64
make kernel DEB_ARCH=arm64
```

The recipe:

1. Downloads `linux-$KERNEL_VERSION.tar.xz` from kernel.org.
2. Downloads kernel.org `sha256sums.asc` (or uses `KERNEL_SOURCE_SHA256` when set).
3. Checks the tarball hash against that file's exact entry.
4. Extracts a clean source tree under `build/kernel-$KERNEL_VERSION-$DEB_ARCH/`.
5. Applies the three ordered patch lanes (a missing lane directory is reported).
6. Seeds `.config` from `CONFIG_SOURCE`.
7. Runs `make olddefconfig`.
8. Applies the SmoothKernel profile.
9. Asserts the resolved config: BORE, `HZ`, preemption model, compiler and LTO
   must be what the profile asked for, and the SmoothRouter netfilter set must
   be present. `olddefconfig` drops symbols silently, so a build whose BORE lane
   did not apply fails here instead of shipping without BORE.
10. Takes the kernel release from the tree (`make kernelrelease`).
11. Runs `make bindeb-pkg`.
12. Copies matching `.deb` files to `OUT_DIR` and builds the metapackages.

Current hash checking verifies the downloaded tarball against kernel.org's
checksum file. If you need full provenance verification, add GPG verification of
`sha256sums.asc` before treating the build as release-grade.

## Kernel Outputs

`bindeb-pkg` produces versioned Debian package names based on the kernel release
string. With:

```sh
KERNEL_VERSION=7.2.15
LOCALVERSION=-smoothkernel
BUILD_NUMBER=87        # default: commit count of HEAD (recipes/build-number.sh)
```

expect names in this shape:

```text
linux-image-7.2.15-87-smoothkernel_7.2.15-87_amd64.deb
linux-headers-7.2.15-87-smoothkernel_7.2.15-87_amd64.deb
linux-libc-dev_7.2.15-87_amd64.deb
linux-image-smoothkernel_7.2.15-87_amd64.deb      (metapackage)
linux-headers-smoothkernel_7.2.15-87_amd64.deb    (metapackage)
```

The metapackages depend on exactly this build's versioned packages, so a system
that installs them follows each new build through ordinary apt upgrades.

## Refreshing Config

Use this when bumping kernel versions or when a patch lane adds/removes config
symbols:

```sh
make kernel-config-update-all
```

The target performs the same source/patch/config setup as `make kernel`, then
writes the resulting config to:

```text
configs/smooth-<arch>.config
configs/<kernel-version>/smooth-<arch>.config
```

Always review the diff. New symbols can silently add unwanted drivers, disable
needed support, or drift from the invariants in [kernel-config.md](kernel-config.md).

## OpenZFS Build

```sh
make zfs DEB_ARCH=amd64
make zfs DEB_ARCH=arm64
```

The recipe downloads the configured OpenZFS release, builds it with OpenZFS's
own Debian packaging (`make native-deb-utils`, which declares real package
dependencies) and copies the resulting `openzfs-*` `.deb` files to `OUT_DIR`.
The `openzfs-zfs-dkms` package is not
tied to one kernel at package build time; it builds on the target machine
against installed SmoothKernel headers.

Kernel selection is still gated by OpenZFS compatibility. See
[bumping-kernel.md](bumping-kernel.md) for the `Linux-Maximum` rule.

## Test Install

On a disposable test machine:

```sh
scp out/<arch>/*.deb test-box:/tmp/
ssh test-box 'sudo dpkg -i /tmp/*.deb'
ssh test-box 'sudo reboot'
```

After reboot:

```sh
uname -r
dpkg -l | grep -E 'linux-image|linux-headers|zfs'
dkms status
```

For Secure Boot tests, also check module signers as described in
[signing.md](signing.md).

## Clean Builds

Remove build trees and output packages:

```sh
make clean
```

This removes `build/` and `OUT_DIR`. It does not remove `build.env`.

## Experimental variants

Performance work (scheduler, timer, preemption and compiler A/B tests) needs
kernels that differ from production in exactly one setting and can never be
mistaken for it. Set `VARIANT` to build one:

```sh
make kernel VARIANT=bore-off KERNEL_BORE=0
make kernel VARIANT=hz250    KERNEL_HZ=250
make kernel VARIANT=clang    KERNEL_CC=clang
make kernel VARIANT=thinlto  KERNEL_CC=clang KERNEL_LTO=thin
make kernel VARIANT=p2pdma   KERNEL_CONFIG_FRAGMENT=$PWD/p2pdma.config
make kernel VARIANT=upstream KERNEL_PATCHES=none KERNEL_BORE=0
make kernel VARIANT=rc5 KERNEL_VERSION=7.4-rc5 KERNEL_SOURCE_SHA256=<sha256>
```

| Variable | Default | Meaning |
|---|---|---|
| `VARIANT` | empty (production) | Lowercase name; enables everything below |
| `KERNEL_BORE` | `1` | `0` builds the same tree with `SCHED_BORE` off |
| `KERNEL_HZ` | `1000` | `100`, `250`, `300`, `500` or `1000` |
| `KERNEL_PREEMPT` | `full` | Boot default: `none`, `voluntary`, `full` or `lazy`. `PREEMPT_DYNAMIC` stays on, so `preempt=` can also switch it without a rebuild |
| `KERNEL_CC` | `gcc` | `clang` adds `LLVM=1` to every make invocation |
| `KERNEL_LTO` | `none` | `thin` or `full`; needs `KERNEL_CC=clang` |
| `KERNEL_PATCHES` | `lanes` | `none` builds pristine upstream source |
| `KERNEL_CONFIG_FRAGMENT` | none | `CONFIG_` lines applied after the profile; each must survive `olddefconfig` |
| `KERNEL_SOURCE_SHA256` | none | Pins the source tarball; required for `-rc` versions, which come from `git.kernel.org/torvalds/t/` and have no kernel.org checksum entry |

A variant build:

- gets its own kernel release, `7.2.15-87-smoothkernel-exp-bore-off`, and
  package version, `7.2.15-87~exp.bore.off`, which sorts below the production
  build of the same number. RCs use `7.4~rc5-…`, below the final `7.4`;
- builds in `build/kernel-<version>-<arch>-exp-<variant>/` and writes to
  `$OUT_DIR/experimental/<variant>/`, never to the production output;
- emits only `linux-image` and `linux-headers`: no `linux-libc-dev` (one
  package name shared by every kernel, which an experiment must not replace)
  and no metapackages, so apt never follows it. `boot-newest` skips any
  `-exp-` release, so installing a variant never changes the default boot,
  even when its build number is higher than production's. Install the two
  `.deb` files directly and choose the kernel in GRUB (`grub-reboot` for a
  one-off boot);
- can be checked against the packaged OpenZFS DKMS source with
  `make check-zfs-dkms VARIANT=<variant>` after `make zfs`;
- writes `<release>.manifest` and `<release>.config` beside the packages:
  source hash, SmoothKernel commit and dirty state, knobs, fragment hash,
  resolved config hash, compiler version and every applied patch's hash.
  Compare manifests to confirm two builds differ only in the intended setting.

Without `VARIANT`, any non-default knob or an `-rc` version is refused, and
`MODE=update-config` refuses a `VARIANT`, so the canonical configs and the
production kernel stay exactly the profile. A variant sets its own
`CONFIG_LOCALVERSION`, so it recompiles from scratch rather than reusing the
production build's ccache entries.

Release CI never sets `VARIANT`. Experimental packages are local artifacts:
do not attach them to a GitHub release, because smoothapt ingests every
release `release.yml` publishes into the shared `common` suite.

## Local vs Promotable Artifacts

Local builds are useful for patch bring-up, config review, and smoke testing.
Promotable Smooth* artifacts should come from the release path that has the
required provenance, signing, and validation gates. See
[CI_RELEASES.md](CI_RELEASES.md) and [signing.md](signing.md).
