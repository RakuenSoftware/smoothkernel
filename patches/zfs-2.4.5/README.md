# zfs-2.4.5

Carry patches applied to the pristine OpenZFS `2.4.5` release tarball before
`autogen.sh` runs (`ZFS_PATCHSET=zfs-2.4.5`).

## Contents

- `0001-debian-conflict-with-alien-built-packages.patch`: carried forward from
  `zfs-2.4.4`; ensures native `openzfs-*` packages replace earlier alien-built
  packages cleanly.
- `0002-linux-arc-spl-reclaim-thread.patch`: upstream OpenZFS PR #19507
  (`a6a5a4d49cc3`).
- `0003-linux-7.4-pg-private.patch`: upstream OpenZFS PR #19507
  (`9cd78541e274`, Linux 7.4 removed `PG_private`).
- `0004-linux-include-umh.patch`: backport of upstream OpenZFS PR #19507
  (`d24051935fa8`, include `<linux/umh.h>` directly in `zfs_ctldir.c`).
- `0005-linux-7.4-pagewriteback.patch`: upstream OpenZFS PR #19507
  (`5670081d8a08`, Linux 7.4 removed `PageWriteback()`).
- `0006-linux-7.4-const-mnt-idmap.patch`: backport of upstream OpenZFS PR #19507
  (`41096c296238` / `0d51cb602628`, `const struct mnt_idmap *` in VFS callbacks
  and configure checks for Linux 7.4, preserving compatibility with Linux < 7.4).
- `0007-linux-7.4-meta.patch`: upstream OpenZFS PR #20358 (`d72b86562b32`,
  raises `META` `Linux-Maximum: 7.4`).

## Verification

All 7 patches apply with zero fuzz onto pristine `zfs-2.4.5.tar.gz`, and
`./autogen.sh && ./configure --with-config=kernel` + full `spl.o` / `zfs.o`
compilation passes with zero C warnings or errors against patched Linux `7.4`.

## Removal condition

Drop patches `0002` through `0007` when OpenZFS `2.4.6` (or newer) ships native
Linux `7.4` support upstream; keep `0001` until alien-built ZFS upgrades are no
longer in the field.
