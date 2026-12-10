# cachyos-7.4-rc6 (experimental only)

Experimental base patch lane for mainline Linux `7.4-rc6`, sourced from
[CachyOS/kernel-patches](https://github.com/CachyOS/kernel-patches/tree/60397cf2e2c4ea91f97213d9afaa78f9d76c5505/7.4)
at commit `60397cf2e2c4ea91f97213d9afaa78f9d76c5505` (2026-12-10).

## Experimental isolation

This lane is for `VARIANT=` builds only. Do not set `KERNEL_VERSION=7.4-rc6`
in `examples/smooth.env` until Linux `7.4` reaches final mainline release.
Variant builds emit only `linux-{image,headers}-7.4.0-rc6-*-smoothkernel-exp-*`
under `out/<arch>/experimental/<variant>/` and never produce production
metapackages (`linux-image-smoothkernel`, `linux-headers-smoothkernel`, or
`linux-libc-dev`), so SmoothRouter, SmoothNAS, SmoothHTPC, and SmoothDesktop
cannot ingest this lane automatically.

## Patch order

- `0001-bore.patch`: BORE scheduler from `7.4/sched/0001-bore-cachy.patch`,
  with one hunk in `kernel/sched/fair.c` rebased to remove the `#ifdef CONFIG_CACHY`
  context lines so it applies cleanly to pristine upstream `linux-7.4-rc6`.
- `0002-acpi-call.patch`: verbatim `7.4/misc/0001-acpi-call.patch`.
- `0003-rt-i915.patch`: verbatim `7.4/misc/0001-rt-i915.patch`.

## Verification

Applied in build-recipe order with `nobara-picks` (all 3 patches clean) and
`post-nobara-7.2.10` (all 3 patches clean) to `linux-7.4-rc6.tar.gz`
(`SHA256: 82992140f2ad30987797e29b35a68e84dcbd6a51d4e66815ebb26952429eb825`).

Built and booted bare-metal on AMD Threadripper 3970X + dual RX 7900 XTX
(`VARIANT=rc6-bore-thinlto`, `KERNEL_BORE=1`, `KERNEL_CC=clang`,
`KERNEL_LTO=thin`, `CONFIG_X86_NATIVE_CPU=y`, `iommu=pt`, `DPM=auto`):
`kernel.sched_bore=1` verified, dual `amdgpu`/KFD + RADV + Radiance `8x128k`
(`686.7 tok/s` at `c=8`, `194.1 tok/s` at `c=1`) and `llama-bench` HIP/Vulkan
passed with zero regressions.

Example experimental build invocation:

```sh
KERNEL_VERSION=7.4-rc6 \
KERNEL_SOURCE_SHA256=82992140f2ad30987797e29b35a68e84dcbd6a51d4e66815ebb26952429eb825 \
CACHYOS_PATCHSET=cachyos-7.4-rc6 \
POST_NOBARA_PATCHSET=post-nobara-7.2.10 \
VARIANT=rc6-bore-thinlto \
KERNEL_BORE=1 \
KERNEL_CC=clang \
KERNEL_LTO=thin \
bash recipes/build-kernel.sh
```

## Removal

Replace this lane with `cachyos-7.4.0` (and switch to kernel.org stable
checksums) once Linux `7.4` final ships and passes full flavor qualification.
