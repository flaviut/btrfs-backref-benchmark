# btrfs Wrapped Indirect Data Backref Lookup Benchmark

Self-contained KVM benchmark, correctness suite, and kernel patches for optimizing wrapped indirect data backref resolution (`offset >= LLONG_MAX`) in `fs/btrfs/backref.c` (`BTRFS_IOC_LOGICAL_INO_V2`).

## Background

Cloning small ranges of a large extent into file offsets smaller than their data offsets produces indirect data backrefs whose unsigned offset (`file_offset - data_offset`) underflows (`>= LLONG_MAX`). Because `resolve_indirect_ref()` clamps those search keys to offset `0`, resolving each ref independently re-scans the inode's `BTRFS_EXTENT_DATA_KEY` items from `0` and takes $O(N^2)$ time.

This repository compares three revisions against upstream Linux `ec4bfec84a86`:

1. **Before (`ec4bfec84a86`)** — upstream kernel (`O(N^2)`).
2. **Initial patch (`patches/initial-opportunistic-scan.patch`)** — opportunistic lookup of singleton (`ref->count == 1`) peers encountered during `add_all_parents()`. Fast on ascending wrapped offsets, but skips `count > 1` split extents and regresses to $O(N^2 \log N)$ (~2.15× slower than unpatched) when wrapped offsets decrease with file offset (e.g., `pos[i] = 2*i + 1`).
3. **Final patch (`patches/final-batch-wrapped-data-refs.patch`)** — batches contiguous positive-count wrapped data refs per `(root_id, ino)` in `preftrees->indirect` and resolves them in a single forward scan through `resolve_indirect_ref()` / `add_all_parents()`. Achieves $O(M + N \log K)$ worst-case time regardless of clone order and handles split extents (`count > 1`), snapshots, compressed extents, `skip_inode_ref_list`, and `indirect_ref_iterator`.

*(Both patch files are standalone alternatives against `ec4bfec84a86`; apply only one at a time.)*

## Usage

Requirements on the host: `gcc`, `ldd`, `cpio`, `mkfs.btrfs`, and `qemu-system-x86_64` (with KVM; set `ACCEL=tcg` to run without KVM).

```bash
./benchmark_backref.sh /path/to/bzImage
```

A minimal x86-64 QEMU/KVM kernel config is provided in [`kernel.config`](kernel.config). Every query verifies the exact set of `(inum, offset, root)` triples against the clone layout (rejecting duplicates, missing bytes, and truncation).

## Benchmark Results

Measured on an AMD Ryzen 9 5900X host in a 1-vCPU KVM guest (2 GiB RAM, fresh 2 GiB raw virtio disks per workload, `btrfs-progs 7.3`, Linux `ec4bfec84a86`), 1 warm-up followed by the median of 5 warm `CLOCK_MONOTONIC` ioctl timings (3 for the slowest 25k/decreasing/live-drop cases). Raw per-sample logs are in [`logs/`](logs/).

| Case | Clones | Matches | Before (`ec4bfec8`) | Initial patch | Final patch | Final vs Before / Initial |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `scale-500` | 500 | 1 | 3.684 ms | 0.361 ms | **0.361 ms** | 10.2× / 1.00× |
| `scale-500-ignore` | 500 | 501 | 3.780 ms | **0.401 ms** | 0.441 ms | 8.6× / 0.91× |
| `scale-500-commit` | 500 | 1 | 3.668 ms | 0.449 ms | **0.324 ms** | 11.3× / 1.39× |
| `scale-1000` | 1,000 | 1 | 13.848 ms | 0.567 ms | **0.498 ms** | 27.8× / 1.14× |
| `scale-2500` | 2,500 | 1 | 84.432 ms | **1.230 ms** | 1.700 ms | 49.7× / 0.72× |
| `scale-5000` | 5,000 | 1 | 335.802 ms | 1.963 ms | **1.953 ms** | 171.9× / 1.01× |
| `scale-10000` | 10,000 | 1 | 1,345.585 ms | 4.115 ms | **3.961 ms** | 339.7× / 1.04× |
| **`scale-25000`** | **25,000** | **28** | **8,437.806 ms** | **10.133 ms** | **10.324 ms** | **817× / 0.98×** |
| `scale-25000-high` | 25,000 | 24,974 | 8,598.968 ms | **14.553 ms** | 17.461 ms | 492× / 0.83× |
| `scale-25000-snap` | 25,000 | 56 | 8,558.436 ms | **10.193 ms** | 10.356 ms | 826× / 0.98× |
| **`decreasing-10000`** | **10,000** | **2** | **1,356.426 ms** | **2,932.034 ms** *(2.16× slower)* | **4.199 ms** | **323× / 698×** |
| **`decreasing-10000-ignore`** | **10,000** | **10,001** | **1,348.615 ms** | **2,903.723 ms** *(2.15× slower)* | **6.318 ms** | **213× / 460×** |
| **`decreasing-10000-commit`** | **10,000** | **2** | **1,358.041 ms** | **2,914.867 ms** *(2.15× slower)* | **3.842 ms** | **353× / 759×** |
| **`split-4000-hit`** (`count=8`) | **4,000** | **3** | **50.537 ms** | **50.269 ms** | **0.756 ms** | **66.8× / 66.5×** |
| `split-4000-miss` (`count=8`) | 4,000 | 1 | 50.397 ms | 50.383 ms | **0.745 ms** | 67.6× / 67.6× |
| `split-4000-ignore` (`count=8`) | 4,000 | 4,001 | 52.525 ms | 52.232 ms | **1.891 ms** | 27.8× / 27.6× |
| `split-4000-delayed-drop` | 4,000 | 3 | 45.104 ms | 44.325 ms | **0.742 ms** | 60.8× / 59.7× |
| `split-4000-snap-cow` | 4,000 | 6 | 44.019 ms | 44.180 ms | **0.747 ms** | 58.9× / 59.1× |
| `mixed-1024-snap-cow` | 1,024 | 1,026 | 1.511 ms | **1.480 ms** | 1.715 ms | 0.88× / 0.86× |
| `mixed-1024-snap-ignore` | 1,024 | 2,050 | 1.601 ms | **1.297 ms** | 1.804 ms | 0.89× / 0.72× |
| `zstd-500` *(475 pos + 25 wrap)* | 500 | 501 | 1.082 ms | **0.472 ms** | 1.052 ms | 1.03× / 0.45× |
| `zstd-500-ignore` | 500 | 501 | 0.911 ms | **0.422 ms** | 1.020 ms | 0.89× / 0.41× |
| `zstd-500-commit` | 500 | 501 | 0.911 ms | **0.412 ms** | 1.024 ms | 0.89× / 0.40× |

## Additional Verification (Final Patch)

Tested in a debug KVM kernel with `CONFIG_BTRFS_FS_RUN_SANITY_TESTS=y`, `CONFIG_BTRFS_ASSERT=y`, `CONFIG_BTRFS_DEBUG=y`, `CONFIG_PROVE_LOCKING=y`, `CONFIG_DEBUG_KMEMLEAK=y`, `CONFIG_FAULT_INJECTION=y`, `CONFIG_FAILSLAB=y`, and `slub_debug=FZPU`:

* **Built-in Btrfs selftests:** all passed on boot.
* **Slab fault injection (`failslab`):** 1,865 injected `-ENOMEM` faults across wrapped singletons, `count=8` split extents, live delayed drops, snapshots, and post-snapshot leaf CoW — 0 unexpected errors, 0 kernel warnings/lockdep splats, 0 `kmemleak` leaks.
* **`xfstests` (2026.09.22):** 25/25 executed btrfs backref, `logical_resolve`, `fiemap`, `send`, and `qgroup` tests passed (`btrfs/004 033 079 097 130 137 140 154 179 199 200 257 258 259 260 263 279 280 281 283 287 299 303 319 322`) with `kmemleak` clean.
* **Static checks:** `scripts/checkpatch.pl --strict --no-signoff` (0 errors, 0 warnings, 0 checks) and `make W=1 fs/btrfs/backref.o` (0 warnings).
