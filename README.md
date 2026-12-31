# btrfs Indirect Data Backref Lookup Benchmark

Self-contained KVM benchmark, correctness suite, and kernel patches for optimizing indirect data backref resolution (`BTRFS_EXTENT_DATA_REF_KEY`) in `fs/btrfs/backref.c` (`BTRFS_IOC_LOGICAL_INO_V2`).

## Background

Resolving indirect data backrefs one at a time in `resolve_indirect_refs()` can repeatedly scan the same file extent items in $O(N^2)$ time in two common cases:

1. **Wrapped offsets (`offset >= LLONG_MAX`):** cloning slices into file offsets smaller than their `data_offset` causes `file_offset - data_offset` to underflow; `resolve_indirect_ref()` clamps the search key to offset `0` and scans from the beginning of the inode for every wrapped backref.
2. **Overlapping non-wrapped (positive) offsets (`offset < LLONG_MAX`):** cloning slices of a large extent into a large file (such as deduplicated VM disk images) starts each lookup at `file_offset - data_offset` and scans forward across the same file extent leaves as neighboring backrefs.

This repository compares three revisions against upstream Linux `77676de0ade1`:

1. **Before (`77676de0ade1`)** — upstream kernel ($O(N^2)$).
2. **Initial patch (`patches/initial-opportunistic-scan.patch`)** — opportunistic lookup of singleton (`ref->count == 1`) peers encountered during `add_all_parents()`. Fast on ascending offsets, but skips `count > 1` split extents, only partially helps randomized positive offsets (`pos-qcow2-10000`), and regresses to $O(N^2 \log N)$ (~2.2× slower than unpatched) when wrapped offsets decrease with file offset (`pos[i] = 2*i + 1`).
3. **Final patch (`patches/final-batch-data-refs.patch`)** — groups positive-count indirect data refs for the same `(root_id, ino)` in a temporary rbtree, walks file extent items once, skips gaps within a leaf via `btrfs_bin_search()` and across leaves via `btrfs_search_slot()` whenever no wrapped refs remain, and accumulates inode lists directly on the refs (splitting only when matches span multiple leaves). Handles wrapped offsets, overlapping positive offsets, split extents (`count > 1`), snapshots, compressed extents, delayed drops, and sparse non-overlapping ranges with no regression.

*(Both patch files are standalone alternatives against `77676de0ade1`; apply only one at a time.)*

## Usage

Requirements on the host: `gcc`, `ldd`, `cpio`, `mkfs.btrfs`, and `qemu-system-x86_64` (with KVM; set `ACCEL=tcg` to run without KVM).

```bash
./benchmark_backref.sh /path/to/bzImage
```

A minimal x86-64 QEMU/KVM kernel config is provided in [`kernel.config`](kernel.config). Every query verifies the exact set of `(inum, offset, root)` triples against the clone layout (rejecting duplicates, missing bytes, and truncation).

## Synthetic KVM Benchmark Results (37 cases)

Measured on an AMD Ryzen 9 5900X host in a 1-vCPU KVM guest (2 GiB RAM, fresh 2 GiB raw virtio disks per workload, `btrfs-progs 7.3`, Linux `77676de0ade1`), 1 warm-up followed by the median of 5 warm `CLOCK_MONOTONIC` ioctl timings (3 for the slowest 25k/decreasing/overlap/live-drop cases). Raw per-sample logs are in [`logs/`](logs/).

| Case | Clones | Matches | Before (`77676de0`) | Initial patch | Final patch | Final vs Before / Initial |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `scale-500` | 500 | 1 | 3.519 ms | **0.341 ms** | 0.354 ms | 9.94× / 0.96× |
| `scale-500-ignore` | 500 | 501 | 3.553 ms | **0.400 ms** | 0.450 ms | 7.90× / 0.89× |
| `scale-500-commit` | 500 | 1 | 3.487 ms | **0.314 ms** | **0.314 ms** | 11.1× / 1.00× |
| `scale-1000` | 1,000 | 1 | 12.849 ms | **0.530 ms** | 0.553 ms | 23.2× / 0.96× |
| `scale-2500` | 2,500 | 1 | 79.967 ms | **1.103 ms** | 1.153 ms | 69.4× / 0.96× |
| `scale-5000` | 5,000 | 1 | 314.464 ms | 1.894 ms | **1.805 ms** | 174× / 1.05× |
| `scale-10000` | 10,000 | 1 | 1,239.486 ms | 3.788 ms | **3.631 ms** | 341× / 1.04× |
| **`scale-25000`** | **25,000** | **28** | **7,731.650 ms** | **9.870 ms** | **9.592 ms** | **806× / 1.03×** |
| `scale-25000-high` | 25,000 | 24,974 | 7,725.959 ms | **14.348 ms** | 16.808 ms | 460× / 0.85× |
| `scale-25000-snap` | 25,000 | 56 | 7,747.645 ms | 9.958 ms | **9.547 ms** | 812× / 1.04× |
| **`decreasing-10000`** | **10,000** | **2** | **1,236.872 ms** | **2,732.277 ms** *(2.21× slower)* | **3.541 ms** | **349× / 772×** |
| **`decreasing-10000-ignore`** | **10,000** | **10,001** | **1,248.480 ms** | **2,776.173 ms** *(2.22× slower)* | **6.028 ms** | **207× / 461×** |
| **`decreasing-10000-commit`** | **10,000** | **2** | **1,232.631 ms** | **2,766.354 ms** *(2.24× slower)* | **3.532 ms** | **349× / 783×** |
| **`split-4000-hit`** (`count=8`) | **4,000** | **3** | **45.722 ms** | **46.431 ms** | **0.599 ms** | **76.3× / 77.5×** |
| `split-4000-miss` (`count=8`) | 4,000 | 1 | 46.104 ms | 46.155 ms | **0.488 ms** | 94.5× / 94.6× |
| `split-4000-ignore` (`count=8`) | 4,000 | 4,001 | 48.005 ms | 47.996 ms | **1.722 ms** | 27.9× / 27.9× |
| `split-4000-delayed-drop` | 4,000 | 3 | 40.810 ms | 41.014 ms | **0.496 ms** | 82.3× / 82.7× |
| `split-4000-snap-cow` | 4,000 | 6 | 40.369 ms | 40.442 ms | **0.594 ms** | 68.0× / 68.1× |
| `mixed-1024-snap-cow` | 1,024 | 1,026 | 1.456 ms | 1.263 ms | **0.600 ms** | 2.43× / 2.10× |
| `mixed-1024-snap-ignore` | 1,024 | 2,050 | 1.498 ms | 1.233 ms | **0.585 ms** | 2.56× / 2.11× |
| `zstd-500` *(475 pos + 25 wrap)* | 500 | 501 | 0.960 ms | **0.445 ms** | 0.473 ms | 2.03× / 0.94× |
| `zstd-500-ignore` | 500 | 501 | 0.854 ms | **0.402 ms** | 0.407 ms | 2.10× / 0.99× |
| `zstd-500-commit` | 500 | 501 | 0.860 ms | **0.403 ms** | 0.415 ms | 2.07× / 0.97× |
| **`pos-overlap-10000`** | **10,000** | **28** | **1,229.112 ms** | **3.818 ms** | **3.607 ms** | **341× / 1.06×** |
| `pos-overlap-10000-ignore` | 10,000 | 10,001 | 1,237.146 ms | **5.461 ms** | 6.028 ms | 205× / 0.91× |
| `pos-overlap-10000-commit` | 10,000 | 28 | 1,237.726 ms | 3.803 ms | **3.593 ms** | 344× / 1.06× |
| **`pos-qcow2-10000`** *(interleaved)* | **10,000** | **4** | **732.819 ms** | **211.654 ms** | **3.730 ms** | **196× / 56.7×** |
| **`pos-qcow2-10000-ignore`** | **10,000** | **10,001** | **740.062 ms** | **218.310 ms** | **6.629 ms** | **112× / 32.9×** |
| **`pos-split-4000-hit`** (`count=8`) | **4,000** | **501** | **46.517 ms** | **46.615 ms** | **0.754 ms** | **61.7× / 61.8×** |
| `pos-split-4000-miss` (`count=8`) | 4,000 | 1 | 46.189 ms | 46.523 ms | **0.489 ms** | 94.5× / 95.1× |
| `pos-split-4000-ignore` (`count=8`) | 4,000 | 4,001 | 48.322 ms | 48.443 ms | **1.718 ms** | 28.1× / 28.2× |
| `pos-split-4000-delayed-drop` | 4,000 | 501 | 41.415 ms | 41.675 ms | **0.629 ms** | 65.8× / 66.3× |
| `pos-split-4000-snap-cow` | 4,000 | 1,002 | 40.792 ms | 41.071 ms | **0.756 ms** | 54.0× / 54.3× |
| **`mixed-wrap-pos-10000`** | **10,000** | **1,429** | **90.156 ms** | **89.862 ms** | **1.644 ms** | **54.8× / 54.7×** |
| `mixed-wrap-pos-10000-ignore` | 10,000 | 10,001 | 90.763 ms | 90.632 ms | **2.050 ms** | 44.3× / 44.2× |
| `pos-sparse-50-in-20k` *(regression guard)* | 50 | 51 | 0.370 ms | **0.354 ms** | 0.361 ms | 1.02× / 0.98× |
| `pos-sparse-inleaf+4G-gaps` | 1,150 | 1,151 | 1.363 ms | 1.385 ms | **1.252 ms** | 1.09× / 1.11× |

## Real-World `bees` Replay Results

Replaying 289 logical addresses captured from `bees` on a production Btrfs workstation (22 deduplicated VM QCOW2 images) via `BTRFS_IOC_LOGICAL_INO_V2`:

* **Controlled warm-cache replay (275 identical-digest queries):** total wall time dropped from **38.67 s → 9.16 s (4.22× faster)**, median latency from **75.67 ms → 26.76 ms (2.83×)**, p95 from **448.16 ms → 76.61 ms (5.85×)**, and worst latency from **1,371.28 ms → 177.50 ms (7.73×)**, with **275/275 queries faster** (0 regressions, min speedup 1.54×, max 26.5×). *(273 identical, complete, nonempty queries: 38.53 s → 9.11 s, 4.23× faster.)*
* **Live 60 s `bees` samples:** deduplication throughput rose from **1.23 MiB/s → 54.06 MiB/s** (73.94 MiB → 3,244.97 MiB in 60 s; CPU 1.12 → 1.44 cores; live workload changed between samples).

## Additional Verification

* **Built-in Btrfs selftests:** passed across 4K, 16K, 32K, and 64K node sizes.
* **Debug / stress verification:** tested with `CONFIG_BTRFS_ASSERT`, `CONFIG_BTRFS_DEBUG`, `CONFIG_PROVE_LOCKING`, `CONFIG_DEBUG_KMEMLEAK`, `failslab`, `slub_debug=FZPU`, split singleton refs, randomized mixed offsets, and `xfstests` btrfs backref/send/qgroup/fiemap tests.
* **Static checks:** `scripts/checkpatch.pl --strict --no-signoff` (0 errors, 0 warnings, 0 checks) and `make W=1 fs/btrfs/backref.o` (0 warnings).
