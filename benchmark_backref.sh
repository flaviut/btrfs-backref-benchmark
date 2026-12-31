#!/usr/bin/env bash
# Self-contained KVM benchmark and correctness suite for btrfs indirect data
# backref resolution (BTRFS_IOC_LOGICAL_INO_V2), covering wrapped offsets,
# overlapping positive offsets, mixed wrapped+positive, split extents,
# compressed extents, snapshots/CoW, delayed drops, and sparse non-overlapping
# regression guards.
#
# Usage:
#   ./benchmark_backref.sh /path/to/bzImage
#
# Requirements on host:
#   gcc, ldd, cpio, mkfs.btrfs, qemu-system-x86_64 (with KVM; set ACCEL=tcg to disable)
set -euo pipefail

if [ $# -lt 1 ]; then
	echo "Usage: $0 /path/to/bzImage" >&2
	exit 1
fi

KERNEL=$(realpath "$1")
QEMU="${QEMU:-qemu-system-x86_64}"
ACCEL="${ACCEL:-kvm}"
TIMEOUT="${TIMEOUT:-1800}"

for cmd in gcc ldd cpio mkfs.btrfs "$QEMU"; do
	if ! command -v "$cmd" >/dev/null 2>&1; then
		echo "Error: required tool '$cmd' not found in PATH" >&2
		exit 1
	fi
done

if [ "$ACCEL" = "kvm" ] && [ ! -r /dev/kvm ]; then
	echo "Warning: /dev/kvm not accessible; set ACCEL=tcg to run without KVM" >&2
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/btrfs-backref-bench.XXXXXXXX")
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/bench.c" <<'EOF'
#define _GNU_SOURCE
#include <assert.h>
#include <fcntl.h>
#include <linux/btrfs.h>
#include <linux/fiemap.h>
#include <linux/fs.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET
#define BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET (1ULL << 0)
#endif
#ifndef BTRFS_LOGICAL_INO_ARGS_COMMIT_ROOT
#define BTRFS_LOGICAL_INO_ARGS_COMMIT_ROOT (1ULL << 1)
#endif

#define OK(x)                       \
	do {                        \
		if ((x) < 0) {      \
			perror(#x); \
			exit(1);    \
		}                   \
	} while (0)

#define B 4096ULL
#define SIZE (112 * 1024 * 1024)
#define MAX 25000
#define BUF (4 * 1024 * 1024)
#define WARMUPS 3
#define MIN_REPS 10
#define MAX_REPS 1000000
#define MIN_NS 10000000000ULL

struct clone_rec {
	unsigned long long file_off; /* in bytes */
	unsigned long long data_off; /* in bytes, ~0ULL if punched */
};

static char source[SIZE];
static unsigned long long addr, ino, dst;
static unsigned long long pos[MAX];
static struct clone_rec clones[MAX];
static int nclones;
static unsigned long long times[MAX_REPS];

static unsigned long long now_ns(void)
{
	struct timespec t;
	OK(clock_gettime(CLOCK_MONOTONIC, &t));
	return (unsigned long long)t.tv_sec * 1000000000ULL + t.tv_nsec;
}

static int cmp_u64(const void *a, const void *b)
{
	const unsigned long long *x = a, *y = b;
	return (*x > *y) - (*x < *y);
}

static int cmp_rec(const void *a, const void *b)
{
	const struct clone_rec *x = a, *y = b;
	return (x->file_off > y->file_off) - (x->file_off < y->file_off);
}

static int find_clone(unsigned long long file_off)
{
	int lo = 0, hi = nclones - 1;
	while (lo <= hi) {
		int mid = lo + (hi - lo) / 2;
		if (clones[mid].file_off == file_off)
			return mid;
		if (clones[mid].file_off < file_off)
			lo = mid + 1;
		else
			hi = mid - 1;
	}
	return -1;
}

static int more_reps(int r, unsigned long long start)
{
	if (r < MIN_REPS)
		return 1;
	return r < MAX_REPS && now_ns() - start < MIN_NS;
}

static void report(const char *name, int n, unsigned int hits, int reps)
{
	qsort(times, reps, sizeof(*times), cmp_u64);
	printf("BENCH %-28s n=%-5d hits=%-5u reps=%-6d median_ms=%8.3f p5_ms=%8.3f p95_ms=%8.3f\n",
	       name, n, hits, reps, times[reps / 2] / 1e6,
	       times[reps * 5 / 100] / 1e6, times[reps * 95 / 100] / 1e6);
}

static void query(int fd, int n, unsigned long long target, int flags,
		  int compressed, int snap, const char *name)
{
	struct btrfs_data_container *c = calloc(1, BUF);
	assert(c);
	struct btrfs_ioctl_logical_ino_args q = {
		.logical = addr + target,
		.size = BUF,
		.inodes = (unsigned long)c,
		.flags = flags,
	};
	unsigned char seen[2][MAX + 1];
	int all = compressed || !!(flags & BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET);
	int expected = 1;

	for (int i = 0; i < n; i++)
		expected += (pos[i] != ~0ULL) && (all || pos[i] == target / B);

	unsigned long long start = 0;
	int reps = 0;
	for (int r = -WARMUPS; more_reps(r, start); r++) {
		if (r == 0)
			start = now_ns();
		memset(seen, 0, sizeof(seen));
		unsigned long long t0 = now_ns();
		OK(ioctl(fd, BTRFS_IOC_LOGICAL_INO_V2, &q));
		unsigned long long dt = now_ns() - t0;
		if (r >= 0)
			times[reps++] = dt;

		if (c->elem_missed || c->bytes_missing ||
		    c->elem_cnt != (unsigned int)(3 * expected * (1 + snap))) {
			fprintf(stderr,
				"FAIL %s: missed=%u bytes_missing=%u cnt=%u expected=%d\n",
				name, c->elem_missed, c->bytes_missing,
				c->elem_cnt, 3 * expected * (1 + snap));
			exit(1);
		}
		for (unsigned int j = 0; j < c->elem_cnt; j += 3) {
			unsigned long long id = c->val[j], off = c->val[j + 1],
					   root = c->val[j + 2];
			assert(root == 5 || (snap && root == 256));
			int i = n;
			if (id == ino) {
				assert(off == (all ? 0 : target));
			} else {
				assert(id == dst &&
				       off / B < (unsigned long long)n &&
				       off % B == (all ? 0 : target % B));
				i = off / B;
				assert(pos[i] != ~0ULL);
				assert(all || pos[i] == target / B);
			}
			assert(!seen[root != 5][i]++);
		}
	}

	report(name, n, c->elem_cnt / 3, reps);
	free(c);
}

static void query_clones(int fd, unsigned long long target, int flags, int snap,
			 const char *name)
{
	struct btrfs_data_container *c = calloc(1, BUF);
	assert(c);
	struct btrfs_ioctl_logical_ino_args q = {
		.logical = addr + target,
		.size = BUF,
		.inodes = (unsigned long)c,
		.flags = flags,
	};
	unsigned char seen[2][MAX + 1];
	int all = !!(flags & BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET);
	int expected = 1;

	qsort(clones, nclones, sizeof(*clones), cmp_rec);
	for (int i = 0; i < nclones; i++)
		expected += (clones[i].data_off != ~0ULL) &&
			    (all || clones[i].data_off == (target / B) * B);

	unsigned long long start = 0;
	int reps = 0;
	for (int r = -WARMUPS; more_reps(r, start); r++) {
		if (r == 0)
			start = now_ns();
		memset(seen, 0, sizeof(seen));
		unsigned long long t0 = now_ns();
		OK(ioctl(fd, BTRFS_IOC_LOGICAL_INO_V2, &q));
		unsigned long long dt = now_ns() - t0;
		if (r >= 0)
			times[reps++] = dt;

		if (c->elem_missed || c->bytes_missing ||
		    c->elem_cnt != (unsigned int)(3 * expected * (1 + snap))) {
			fprintf(stderr,
				"FAIL %s: missed=%u bytes_missing=%u cnt=%u expected=%d\n",
				name, c->elem_missed, c->bytes_missing,
				c->elem_cnt, 3 * expected * (1 + snap));
			exit(1);
		}
		for (unsigned int j = 0; j < c->elem_cnt; j += 3) {
			unsigned long long id = c->val[j], off = c->val[j + 1],
					   root = c->val[j + 2];
			assert(root == 5 || (snap && root == 256));
			int idx = nclones;
			if (id == ino) {
				assert(off == (all ? 0 : target));
			} else {
				unsigned long long base_off = (off / B) * B;
				assert(id == dst);
				assert(off % B == (all ? 0 : target % B));
				idx = find_clone(base_off);
				assert(idx >= 0 && clones[idx].data_off != ~0ULL);
				assert(all ||
				       clones[idx].data_off == (target / B) * B);
			}
			assert(!seen[root != 5][idx]++);
		}
	}

	report(name, nclones, c->elem_cnt / 3, reps);
	free(c);
}

static void setup_source(int *s_out, int *d_out, int *filler_out, int compressed)
{
	int size = compressed ? 131072 : SIZE;
	int s = open("src", O_CREAT | O_EXCL | O_RDWR, 0600);
	int d = open("dst", O_CREAT | O_EXCL | O_RDWR, 0600);
	OK(s);
	OK(d);
	struct stat st;
	OK(fstat(s, &st));
	ino = st.st_ino;
	OK(fstat(d, &st));
	dst = st.st_ino;

	memset(source, 42, size);
	assert(write(s, source, size) == size);
	if (filler_out) {
		int f = open("filler", O_CREAT | O_EXCL | O_RDWR, 0600);
		OK(f);
		memset(source, 99, 4 * 1024 * 1024);
		assert(write(f, source, 4 * 1024 * 1024) == 4 * 1024 * 1024);
		*filler_out = f;
	}
	OK(syncfs(s));

	struct {
		struct fiemap fm;
		struct fiemap_extent fe[4];
	} map = { .fm = { .fm_length = ~0ULL, .fm_extent_count = 4 } };
	OK(ioctl(s, FS_IOC_FIEMAP, &map));
	addr = map.fe[0].fe_physical;
	assert(map.fm.fm_mapped_extents == 1 &&
	       map.fe[0].fe_length == (unsigned long long)size &&
	       !!(map.fe[0].fe_flags & FIEMAP_EXTENT_ENCODED) == compressed);

	nclones = 0;
	*s_out = s;
	*d_out = d;
}

static void add_clone(int s, int d, unsigned long long file_off,
		      unsigned long long data_off)
{
	struct file_clone_range r = {
		.src_fd = s,
		.src_offset = data_off,
		.src_length = B,
		.dest_offset = file_off,
	};
	OK(ioctl(d, FICLONERANGE, &r));
	assert(nclones < MAX);
	clones[nclones].file_off = file_off;
	clones[nclones].data_off = data_off;
	nclones++;
}

static void run_scale(void)
{
	int s, d;
	setup_source(&s, &d, NULL, 0);
	unsigned long long target = 25999 * B + 17;

	for (int i = 0; i < MAX; i++) {
		pos[i] = (i < MAX - 27) ? 26000 : 25999;
		struct file_clone_range r = {
			.src_fd = s,
			.src_offset = pos[i] * B,
			.src_length = B,
			.dest_offset = i * B,
		};
		OK(ioctl(d, FICLONERANGE, &r));
		int n = i + 1;
		if (n == 500 || n == 1000 || n == 2500 || n == 5000 ||
		    n == 10000 || n == MAX) {
			char label[32];
			OK(syncfs(s));
			snprintf(label, sizeof(label), "scale-%d", n);
			query(s, n, target, 0, 0, 0, label);
			if (n == 500) {
				query(s, n, target,
				      BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET, 0,
				      0, "scale-500-ignore");
				query(s, n, target,
				      BTRFS_LOGICAL_INO_ARGS_COMMIT_ROOT, 0,
				      0, "scale-500-commit");
			}
		}
	}
	query(s, MAX, 26000 * B + 4095, 0, 0, 0, "scale-25000-high");

	int dir = open(".", O_RDONLY | O_DIRECTORY);
	OK(dir);
	struct btrfs_ioctl_vol_args_v2 snap = { .fd = dir, .name = "snap" };
	OK(ioctl(dir, BTRFS_IOC_SNAP_CREATE_V2, &snap));
	OK(syncfs(s));
	query(s, MAX, target, 0, 0, 1, "scale-25000-snap");
	close(dir);
	close(d);
	close(s);
}

static void run_decreasing(void)
{
	int s, d;
	setup_source(&s, &d, NULL, 0);
	int n = 10000;

	/* Strictly decreasing wrapped offsets: key.offset - data_offset = -(i+1)*B */
	for (int i = 0; i < n; i++) {
		pos[i] = 2 * i + 1;
		struct file_clone_range r = {
			.src_fd = s,
			.src_offset = pos[i] * B,
			.src_length = B,
			.dest_offset = i * B,
		};
		OK(ioctl(d, FICLONERANGE, &r));
	}
	OK(syncfs(s));
	query(s, n, (2 * 9999 + 1) * B + 13, 0, 0, 0, "decreasing-10000");
	query(s, n, (2 * 9999 + 1) * B + 13,
	      BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET, 0, 0,
	      "decreasing-10000-ignore");
	query(s, n, (2 * 5000 + 1) * B + 7, BTRFS_LOGICAL_INO_ARGS_COMMIT_ROOT,
	      0, 0, "decreasing-10000-commit");
	close(d);
	close(s);
}

static void run_split(void)
{
	int s, d;
	setup_source(&s, &d, NULL, 0);
	int n = 4000;

	/* 500 wrapped refs x count=8 each, spread across multiple leaves */
	for (int i = 0; i < n; i++) {
		int g = i % 500;
		pos[i] = 20000 + g + i;
		struct file_clone_range r = {
			.src_fd = s,
			.src_offset = pos[i] * B,
			.src_length = B,
			.dest_offset = i * B,
		};
		OK(ioctl(d, FICLONERANGE, &r));
	}
	OK(syncfs(s));
	query(s, n, 22000 * B + 123, 0, 0, 0, "split-4000-hit");
	query(s, n, 100 * B + 5, 0, 0, 0, "split-4000-miss");
	query(s, n, 22000 * B + 123, BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET, 0,
	      0, "split-4000-ignore");

	/* Unsynced hole punch creates live delayed DROP refs */
	for (int i = 0; i < 1000; i += 2) {
		OK(fallocate(d, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
			     i * B, B));
		pos[i] = ~0ULL;
	}
	query(s, n, 22000 * B + 123, 0, 0, 0, "split-4000-delayed-drop");
	OK(syncfs(s));

	int dir = open(".", O_RDONLY | O_DIRECTORY);
	OK(dir);
	struct btrfs_ioctl_vol_args_v2 snap = { .fd = dir, .name = "snap" };
	OK(ioctl(dir, BTRFS_IOC_SNAP_CREATE_V2, &snap));
	OK(syncfs(s));
	/* CoW a middle leaf after snapshot */
	{
		struct file_clone_range r = {
			.src_fd = s,
			.src_offset = pos[2001] * B,
			.src_length = B,
			.dest_offset = 2001 * B,
		};
		OK(ioctl(d, FICLONERANGE, &r));
	}
	OK(syncfs(s));
	query(s, n, 22000 * B + 123, 0, 0, 1, "split-4000-snap-cow");
	close(dir);
	close(d);
	close(s);
}

static void run_mixed(void)
{
	int s, d;
	setup_source(&s, &d, NULL, 0);
	int n = 1024;

	for (int i = 0; i < n; i++) {
		pos[i] = (i % 2) ? 17 : 200 + i % 8;
		struct file_clone_range r = {
			.src_fd = s,
			.src_offset = pos[i] * B,
			.src_length = B,
			.dest_offset = i * B,
		};
		OK(ioctl(d, FICLONERANGE, &r));
	}
	OK(syncfs(s));
	int dir = open(".", O_RDONLY | O_DIRECTORY);
	OK(dir);
	struct btrfs_ioctl_vol_args_v2 snap = { .fd = dir, .name = "snap" };
	OK(ioctl(dir, BTRFS_IOC_SNAP_CREATE_V2, &snap));
	OK(syncfs(s));
	{
		struct file_clone_range r = {
			.src_fd = s,
			.src_offset = pos[512] * B,
			.src_length = B,
			.dest_offset = 512 * B,
		};
		OK(ioctl(d, FICLONERANGE, &r));
	}
	OK(syncfs(s));
	query(s, n, 17 * B + 4095, 0, 0, 1, "mixed-1024-snap-cow");
	query(s, n, 206 * B + 4095, BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET, 0,
	      1, "mixed-1024-snap-ignore");
	close(dir);
	close(d);
	close(s);
}

static void run_zstd(void)
{
	int s, d;
	setup_source(&s, &d, NULL, 1);
	int n = 500;

	for (int i = 0; i < n; i++) {
		pos[i] = 25;
		struct file_clone_range r = {
			.src_fd = s,
			.src_offset = pos[i] * B,
			.src_length = B,
			.dest_offset = i * B,
		};
		OK(ioctl(d, FICLONERANGE, &r));
	}
	OK(syncfs(s));
	query(s, n, 0, 0, 1, 0, "zstd-500");
	query(s, n, 0, BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET, 1, 0,
	      "zstd-500-ignore");
	query(s, n, 0, BTRFS_LOGICAL_INO_ARGS_COMMIT_ROOT, 1, 0,
	      "zstd-500-commit");
	close(d);
	close(s);
}

/* Positive-offset overlapping clones (positive mirror of scale-10000) */
static void run_pos_overlap(void)
{
	int s, d;
	setup_source(&s, &d, NULL, 0);
	unsigned long long base = 100000ULL;
	int n = 10000;

	for (int i = 0; i < n; i++) {
		unsigned long long data_blk = (i < n - 27) ? 26000 : 25999;
		add_clone(s, d, (base + i) * B, data_blk * B);
	}
	OK(syncfs(s));
	query_clones(s, 25999 * B + 17, 0, 0, "pos-overlap-10000");
	query_clones(s, 25999 * B + 17, BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET,
		     0, "pos-overlap-10000-ignore");
	query_clones(s, 25999 * B + 17, BTRFS_LOGICAL_INO_ARGS_COMMIT_ROOT,
		     0, "pos-overlap-10000-commit");
	close(d);
	close(s);
}

/* QCOW2-like interleaved positive overlapping refs with real filler items */
static void run_pos_qcow2(void)
{
	int s, d, f;
	setup_source(&s, &d, &f, 0);
	unsigned long long base = 50000ULL;
	unsigned int rng = 0x12345678U;
	unsigned long long target_blk = 0;

	for (int i = 0; i < 20000; i++) {
		unsigned long long foff = (base + i) * B;
		if (i % 2 == 0) {
			struct file_clone_range r = {
				.src_fd = f,
				.src_offset = (unsigned long long)(i % 512) * B,
				.src_length = B,
				.dest_offset = foff,
			};
			OK(ioctl(d, FICLONERANGE, &r));
		} else {
			rng = rng * 1664525U + 1013904223U;
			unsigned long long dblk = (rng >> 8) % 8000;
			if (i == 19999)
				target_blk = dblk;
			add_clone(s, d, foff, dblk * B);
		}
	}
	OK(syncfs(s));
	query_clones(s, target_blk * B + 13, 0, 0, "pos-qcow2-10000");
	query_clones(s, target_blk * B + 13,
		     BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET, 0,
		     "pos-qcow2-10000-ignore");
	close(f);
	close(d);
	close(s);
}

/* Split positive refs (500 refs x count=8), delayed DROP, snapshot + CoW */
static void run_pos_split(void)
{
	int s, d;
	setup_source(&s, &d, NULL, 0);
	unsigned long long base = 100000ULL;
	int n = 4000;

	for (int i = 0; i < n; i++) {
		int g = i % 500;
		unsigned long long dblk = 20000 + i - g;
		add_clone(s, d, (base + i) * B, dblk * B);
	}
	OK(syncfs(s));
	query_clones(s, 22000 * B + 123, 0, 0, "pos-split-4000-hit");
	query_clones(s, 100 * B + 5, 0, 0, "pos-split-4000-miss");
	query_clones(s, 22000 * B + 123, BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET,
		     0, "pos-split-4000-ignore");

	for (int i = 0; i < 1000; i += 2) {
		OK(fallocate(d, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
			     (base + i) * B, B));
		clones[i].data_off = ~0ULL;
	}
	query_clones(s, 22000 * B + 123, 0, 0, "pos-split-4000-delayed-drop");
	OK(syncfs(s));

	int dir = open(".", O_RDONLY | O_DIRECTORY);
	OK(dir);
	struct btrfs_ioctl_vol_args_v2 snap = { .fd = dir, .name = "snap" };
	OK(ioctl(dir, BTRFS_IOC_SNAP_CREATE_V2, &snap));
	OK(syncfs(s));
	{
		struct file_clone_range r = {
			.src_fd = s,
			.src_offset = clones[2001].data_off,
			.src_length = B,
			.dest_offset = clones[2001].file_off,
		};
		OK(ioctl(d, FICLONERANGE, &r));
	}
	OK(syncfs(s));
	query_clones(s, 22000 * B + 123, 0, 1, "pos-split-4000-snap-cow");
	close(dir);
	close(d);
	close(s);
}

/* Mixed wrapped + positive overlapping in the same inode */
static void run_mixed_wrapped_pos(void)
{
	int s, d;
	setup_source(&s, &d, NULL, 0);

	for (int i = 0; i < 5000; i++)
		add_clone(s, d, i * B, (20000 + (i % 7)) * B);
	for (int i = 0; i < 5000; i++)
		add_clone(s, d, (50000 + i) * B, (20000 + (i % 7)) * B);
	OK(syncfs(s));
	query_clones(s, 20003 * B + 99, 0, 0, "mixed-wrap-pos-10000");
	query_clones(s, 20003 * B + 99, BTRFS_LOGICAL_INO_ARGS_IGNORE_OFFSET,
		     0, "mixed-wrap-pos-10000-ignore");
	close(d);
	close(s);
}

/* Sparse non-overlapping positive refs (regression guard + jump test) */
static void run_pos_sparse(void)
{
	int s, d, f;
	setup_source(&s, &d, &f, 0);

	for (int i = 0; i < 20000; i++) {
		unsigned long long foff = (unsigned long long)i * B;
		if (i % 400 == 0) {
			add_clone(s, d, foff, 0);
		} else {
			struct file_clone_range r = {
				.src_fd = f,
				.src_offset = (unsigned long long)(i % 512) * B,
				.src_length = B,
				.dest_offset = foff,
			};
			OK(ioctl(d, FICLONERANGE, &r));
		}
	}
	OK(syncfs(s));
	query_clones(s, 17, 0, 0, "pos-sparse-50-in-20k");

	for (int i = 0; i < 1000; i++) {
		unsigned long long foff = (100000ULL + i * 2) * B;
		add_clone(s, d, foff, 0);
	}
	for (int i = 0; i < 100; i++) {
		unsigned long long foff = (1024ULL * 1024ULL * (i + 1)) * B;
		add_clone(s, d, foff, 0);
	}
	OK(syncfs(s));
	query_clones(s, 17, 0, 0, "pos-sparse-inleaf+4G-gaps");
	close(f);
	close(d);
	close(s);
}

static void run_phase(const char *dev, const char *opts, void (*fn)(void))
{
	OK(mount(dev, "/mnt", "btrfs", 0, opts));
	int pid = fork();
	OK(pid);
	if (!pid) {
		OK(chdir("/mnt"));
		fn();
		_exit(0);
	}
	int status;
	OK(waitpid(pid, &status, 0));
	assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
	OK(umount("/mnt"));
}

int main(void)
{
	setbuf(stdout, NULL);
	assert(getpid() == 1);
	puts("");
	OK(mount("devtmpfs", "/dev", "devtmpfs", 0, NULL));

	run_phase("/dev/vda", NULL, run_scale);
	run_phase("/dev/vdb", NULL, run_decreasing);
	run_phase("/dev/vdc", NULL, run_split);
	run_phase("/dev/vdd", NULL, run_mixed);
	run_phase("/dev/vde", "compress-force=zstd", run_zstd);
	run_phase("/dev/vdf", NULL, run_pos_overlap);
	run_phase("/dev/vdg", NULL, run_pos_qcow2);
	run_phase("/dev/vdh", NULL, run_pos_split);
	run_phase("/dev/vdi", NULL, run_mixed_wrapped_pos);
	run_phase("/dev/vdj", NULL, run_pos_sparse);

	puts("COMPLETE");
	reboot(RB_POWER_OFF);
	return 1;
}
EOF

mkdir -p "$WORK"/root/{dev,proc,sys,mnt,bin}
gcc -O2 -Wall -Wextra "$WORK/bench.c" -o "$WORK/root/init"
ldd "$WORK/root/init" | awk '{for(i=1;i<=NF;i++) if ($i~/^\//) print $i}' | while read -r f; do
	install -D "$f" "$WORK/root$f"
done
(cd "$WORK/root" && find . | cpio -o -H newc --quiet > "$WORK/initrd")

DRIVES=()
for d in a b c d e f g h i j; do
	truncate -s 2G "$WORK/disk_$d"
	mkfs.btrfs -q -f "$WORK/disk_$d"
	DRIVES+=(-drive "file=$WORK/disk_$d,format=raw,if=virtio")
done

CPU_FLAGS=()
if [ "$ACCEL" = "kvm" ]; then
	CPU_FLAGS=(-accel kvm -cpu host)
else
	CPU_FLAGS=(-accel "$ACCEL")
fi

timeout "$TIMEOUT" "$QEMU" \
	"${CPU_FLAGS[@]}" -m 2048 -smp 1 -no-reboot -nodefaults -nographic \
	-serial stdio \
	-kernel "$KERNEL" \
	-initrd "$WORK/initrd" \
	-append "console=ttyS0 panic=1 quiet" \
	"${DRIVES[@]}" \
	</dev/null | tee "$WORK/result"

grep -q '^COMPLETE' "$WORK/result"
