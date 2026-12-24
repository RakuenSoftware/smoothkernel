# cachyos-7.4.0

Base patch lane for Linux `7.4` final (`linux-7.4.tar.xz`,
SHA256 `59e4a4492710120c2bbbb4308a230137d40e5c3addfda656ef443153f02c5db6`),
sourced from
[CachyOS/kernel-patches](https://github.com/CachyOS/kernel-patches/tree/54512f714f1a14813933fa7d3974fa47d09783ca/7.4)
at commit `54512f714f1a14813933fa7d3974fa47d09783ca` (BORE 7.0.4, 2026-12-21).

Replaces the experimental `cachyos-7.4-rc6` lane now that Linux `7.4` has
reached final release on kernel.org.

## Patch order

- `0001-bore.patch`: BORE 7.0.4 scheduler from `7.4/sched/0001-bore-cachy.patch`,
  with one hunk in `kernel/sched/fair.c` rebased to remove the `#ifdef CONFIG_CACHY`
  context lines so it applies with zero fuzz to pristine upstream `linux-7.4`.
- `0002-acpi-call.patch`: verbatim `7.4/misc/0001-acpi-call.patch`.
- `0003-rt-i915.patch`: verbatim `7.4/misc/0001-rt-i915.patch`.
