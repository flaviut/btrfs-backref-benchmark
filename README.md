# btrfs Indirect Data Backref Lookup Benchmark

Self-contained KVM benchmark, correctness suite, and kernel patches for optimizing indirect data backref resolution (`BTRFS_EXTENT_DATA_REF_KEY`) in `fs/btrfs/backref.c` (`BTRFS_IOC_LOGICAL_INO_V2`).

## Background

Resolving indirect data backrefs one at a time in `resolve_indirect_refs()` can repeatedly scan the same file extent items in $O(N^2)$ time in two common cases:

1. **Wrapped offsets (`offset >= LLONG_MAX`):** cloning slices into file offsets smaller than their `data_offset` causes `file_offset - data_offset` to underflow; `resolve_indirect_ref()` clamps the search key to offset `0` and scans from the beginning of the inode for every wrapped backref.
2. **Overlapping non-wrapped (positive) offsets (`offset < LLONG_MAX`):** cloning slices of a large extent into a large file (such as deduplicated VM disk images) starts each lookup at `file_offset - data_offset` and scans forward across the same file extent leaves as neighboring backrefs.

This repository compares two kernels based on `1dde469a0019` (Btrfs development tree, v7.4-rc7 based):

1. **Before (`1dde469a0019`)** — unpatched kernel ($O(N^2)$).
2. **After (`patches/final-batch-data-refs.patch`)** — groups positive-count indirect data refs for the same `(root_id, ino)` in a temporary rbtree, walks file extent items once, skips gaps within a leaf via `btrfs_bin_search()` and across leaves via `btrfs_search_slot()` whenever no wrapped refs remain, and accumulates inode lists directly on the refs (splitting only when matches span multiple leaves). Handles wrapped offsets, overlapping positive offsets, split extents (`count > 1`), snapshots, compressed extents, delayed drops, and sparse non-overlapping ranges with no measurable regression.

## Usage

Requirements on the host: `gcc`, `ldd`, `cpio`, `mkfs.btrfs`, and `qemu-system-x86_64` (with KVM; set `ACCEL=tcg` to run without KVM).

```bash
./benchmark_backref.sh /path/to/bzImage
```

A minimal x86-64 QEMU/KVM kernel config is provided in [`kernel.config`](kernel.config). Every query verifies the exact set of `(inum, offset, root)` triples against the clone layout (rejecting duplicates, missing bytes, and truncation).

## Synthetic KVM Benchmark Results (37 cases)

Measured on an AMD Ryzen 9 5900X host in a 1-vCPU KVM guest (2 GiB RAM, fresh 2 GiB raw virtio disks per workload, `btrfs-progs 7.3`, Linux `1dde469a0019`), with three interleaved boots of each kernel. Each case runs 3 warm-ups, then timed ioctls for 10 s (at least 10 runs). The table shows the median of the three per-boot medians, rounded to 2 significant figures. Per-boot run counts, medians and 5th/95th percentiles are in [`logs/`](logs/).

| Case | Clones | Matches | Before | After | Speedup |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `scale-500` | 500 | 1 | 3.6 ms | 0.28 ms | 13× |
| `scale-500-ignore` | 500 | 501 | 3.7 ms | 0.36 ms | 10× |
| `scale-500-commit` | 500 | 1 | 3.6 ms | 0.28 ms | 13× |
| `scale-1000` | 1,000 | 1 | 14 ms | 0.42 ms | 32× |
| `scale-2500` | 2,500 | 1 | 83 ms | 0.91 ms | 92× |
| `scale-5000` | 5,000 | 1 | 330 ms | 1.7 ms | 190× |
| `scale-10000` | 10,000 | 1 | 1,300 ms | 3.5 ms | 380× |
| `scale-25000` | 25,000 | 28 | 8,400 ms | 9.2 ms | 910× |
| `scale-25000-high` | 25,000 | 24,974 | 8,400 ms | 15 ms | 560× |
| `scale-25000-snap` | 25,000 | 56 | 8,400 ms | 9.4 ms | 890× |
| `decreasing-10000` | 10,000 | 2 | 1,300 ms | 3.5 ms | 380× |
| `decreasing-10000-ignore` | 10,000 | 10,001 | 1,300 ms | 5.7 ms | 230× |
| `decreasing-10000-commit` | 10,000 | 2 | 1,300 ms | 3.5 ms | 380× |
| `split-4000-hit` (`count=8`) | 4,000 | 3 | 50 ms | 0.49 ms | 100× |
| `split-4000-miss` (`count=8`) | 4,000 | 1 | 50 ms | 0.47 ms | 110× |
| `split-4000-ignore` (`count=8`) | 4,000 | 4,001 | 51 ms | 1.7 ms | 31× |
| `split-4000-delayed-drop` | 4,000 | 3 | 44 ms | 0.47 ms | 94× |
| `split-4000-snap-cow` | 4,000 | 6 | 44 ms | 0.48 ms | 90× |
| `mixed-1024-snap-cow` | 1,024 | 1,026 | 1.4 ms | 0.45 ms | 3.1× |
| `mixed-1024-snap-ignore` | 1,024 | 2,050 | 1.5 ms | 0.49 ms | 3.0× |
| `zstd-500` *(475 pos + 25 wrap)* | 500 | 501 | 0.82 ms | 0.36 ms | 2.3× |
| `zstd-500-ignore` | 500 | 501 | 0.82 ms | 0.36 ms | 2.3× |
| `zstd-500-commit` | 500 | 501 | 0.83 ms | 0.36 ms | 2.3× |
| `pos-overlap-10000` | 10,000 | 28 | 1,300 ms | 3.6 ms | 370× |
| `pos-overlap-10000-ignore` | 10,000 | 10,001 | 1,300 ms | 5.7 ms | 230× |
| `pos-overlap-10000-commit` | 10,000 | 28 | 1,300 ms | 3.6 ms | 370× |
| `pos-qcow2-10000` *(interleaved)* | 10,000 | 4 | 790 ms | 3.7 ms | 210× |
| `pos-qcow2-10000-ignore` | 10,000 | 10,001 | 790 ms | 6.4 ms | 120× |
| `pos-split-4000-hit` (`count=8`) | 4,000 | 501 | 50 ms | 0.59 ms | 85× |
| `pos-split-4000-miss` (`count=8`) | 4,000 | 1 | 50 ms | 0.47 ms | 110× |
| `pos-split-4000-ignore` (`count=8`) | 4,000 | 4,001 | 52 ms | 1.9 ms | 27× |
| `pos-split-4000-delayed-drop` | 4,000 | 501 | 44 ms | 0.57 ms | 77× |
| `pos-split-4000-snap-cow` | 4,000 | 1,002 | 44 ms | 0.59 ms | 74× |
| `mixed-wrap-pos-10000` | 10,000 | 1,429 | 96 ms | 1.3 ms | 74× |
| `mixed-wrap-pos-10000-ignore` | 10,000 | 10,001 | 96 ms | 1.6 ms | 61× |
| `pos-sparse-50-in-20k` *(regression guard)* | 50 | 51 | 0.26 ms | 0.26 ms | 1.0× |
| `pos-sparse-inleaf+4G-gaps` | 1,150 | 1,151 | 1.2 ms | 0.89 ms | 1.4× |

## Real-World `bees` Replay Results

Replaying 289 logical addresses captured from `bees` on a production Btrfs workstation (22 deduplicated VM QCOW2 images) via `BTRFS_IOC_LOGICAL_INO_V2`:

* **Controlled warm-cache replay (275 identical-digest queries):** total wall time dropped from **38.67 s → 9.16 s (4.22× faster)**, median latency from **75.67 ms → 26.76 ms (2.83×)**, p95 from **448.16 ms → 76.61 ms (5.85×)**, and worst latency from **1,371.28 ms → 177.50 ms (7.73×)**, with **275/275 queries faster** (0 regressions, min speedup 1.54×, max 26.5×). *(273 identical, complete, nonempty queries: 38.53 s → 9.11 s, 4.23× faster.)*
* **Live 60 s `bees` samples:** deduplication throughput rose from **1.23 MiB/s → 54.06 MiB/s** (73.94 MiB → 3,244.97 MiB in 60 s; CPU 1.12 → 1.44 cores; live workload changed between samples).

## Additional Verification

* **Built-in Btrfs selftests:** passed across 4K, 16K, 32K, and 64K node sizes.
* **Debug / stress verification:** tested with `CONFIG_BTRFS_ASSERT`, `CONFIG_BTRFS_DEBUG`, `CONFIG_PROVE_LOCKING`, `CONFIG_DEBUG_KMEMLEAK`, `failslab`, `slub_debug=FZPU`, split singleton refs, randomized mixed offsets, and `xfstests` btrfs backref/send/qgroup/fiemap tests.
* **Static checks:** `scripts/checkpatch.pl --strict --no-signoff` (0 errors, 0 warnings, 0 checks) and `make W=1 fs/btrfs/backref.o` (0 warnings).
