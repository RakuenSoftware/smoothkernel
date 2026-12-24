# post-nobara-7.4.0

The three local carry patches from `post-nobara-7.2.10` apply cleanly with zero
fuzz after `cachyos-7.4.0` and `nobara-picks` on Linux `7.4`:

- `0001-drm-flag-non-atomic-async-page-flip-support.patch`
- `0002-drm-amd-display-drop-stale-crtc-async-flip-check.patch`
- `0003-sunrpc-bump-rpc-def-slot-table-entries-to-128.patch`

Kernel source SHA256 (`linux-7.4.tar.xz`):
`59e4a4492710120c2bbbb4308a230137d40e5c3addfda656ef443153f02c5db6`.
