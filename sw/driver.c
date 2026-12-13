#define _GNU_SOURCE

#ifndef _FILE_OFFSET_BITS
#define _FILE_OFFSET_BITS 64
#endif

#include "runtime.h"
#include "build_id.h"
#include <sys/ioctl.h>

#include <errno.h>
#include <fcntl.h>
#include <float.h>
#include <inttypes.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#if !defined(__aarch64__)
#error "gemv_accel requires AArch64 Linux"
#endif

#if defined(__FAST_MATH__)
#error "Do not build with -ffast-math or -Ofast"
#endif

_Static_assert(sizeof(float) == 4, "FP32 is required");
_Static_assert(FLT_RADIX == 2 && FLT_MANT_DIG == 24 &&
               FLT_MAX_EXP == 128, "IEEE binary32 is required");
_Static_assert(sizeof(off_t) >= 8, "64-bit off_t is required");

#define VAR_CSR   UINT64_C(0x20023000)
#define FIXED_CSR UINT64_C(0x20020000)
#define DDR_CSR   UINT64_C(0x20021000)
#define FP32_CSR  UINT64_C(0x20022000)

#define DDR_BEGIN UINT64_C(0xB8000000)
#define DDR_END   UINT64_C(0xC0000000)

#define W_PHYS UINT64_C(0xBA400040)
#define X_PHYS UINT64_C(0xBFF00000)
#define Y_PHYS UINT64_C(0xBFF10000)
#define KVC_PHYS UINT64_C(0xBFA00000)
#define KVC_BYTES (6u * 2u * 256u * 288u * 4u)
#define KVC_MAP_SLOT 8

#define WEIGHT_DDR_END UINT64_C(0xBC000000)
#define EMB_DDR_END UINT64_C(0xBE400000)
#define EMB_PHYS UINT64_C(0xBC000040)
#define EMB_WORDS (32000u * 288u)
#define EMB_BYTES ((size_t)EMB_WORDS * sizeof(uint32_t))
#define EMB_MAP_SLOT 9

#define GUARD_WORDS 16u
#define GUARD_BYTES 64u

_Static_assert(EMB_PHYS - GUARD_BYTES == WEIGHT_DDR_END,
               "Embedding front guard must follow the weight arena");
_Static_assert(EMB_PHYS + EMB_BYTES + GUARD_BYTES <= EMB_DDR_END,
               "Embedding must end below boot metadata");

#define Y_POISON UINT32_C(0x7FC00000)
#define TIMEOUT_NS UINT64_C(60000000000)
#define LOCK_PATH "/run/de25_shared_ddr.lock"
#define RESIDENT_MAP_SLOT 7

enum {
    R_CTRL = 0x00,
    R_STATUS = 0x04,
    R_W_LO = 0x08,
    R_X_LO = 0x10,
    R_Y_LO = 0x18,
    R_CYCLES = 0x20,
    R_VERSION = 0x24,
    R_DEBUG = 0x28,
    R_ROWS = 0x2C,
    R_COLS = 0x30,
    R_MAX_ROWS = 0x34,
    R_MAX_COLS = 0x38,
    R_ROW_INDEX = 0x3C,
    R_COL_INDEX = 0x40,
    R_SCHED_INFO = 0x44,
    R_FP32_SETTLE = 0x48,
    R_BUILD_ID_0 = 0x4C,
    R_BUILD_ID_1 = 0x50,
    R_BUILD_ID_2 = 0x54,
    R_BUILD_ID_3 = 0x58,

    R_PROFILE_INFO = 0x080,
    R_PROFILE_FLAGS = 0x084,
    R_PROFILE_STATE_BASE = 0x100,
    R_PROFILE_EVENT_BASE = 0x140,

    R_WPF_INFO = 0x0A8,
    R_WPF_MAX_COLS = 0x0AC,
    R_WPF_MODE = 0x0B0,
    R_WPF_COUNT_BASE = 0x0B4,

    R_ATT1_CYCLE_COUNT = 0x700,
    R_ATT1_STATE_BASE = 0x704,
    R_ATT1_EVENT_BASE = 0x770,
    R_RMS_ENABLE = 0x800,
    R_RMS_LAYER = 0x804,
    R_RMS_TYPE = 0x808,
    R_RMS_STATUS = 0x80c,
    R_RMS_CAP = 0x810,
    R_RMS_REV = 0x814,
    R_RMS_WEIGHT_INDEX = 0x818,
    R_RMS_WEIGHT_DATA = 0x81c,
    R_RMS_WEIGHT_VALID = 0x820,
    R_RMS_WEIGHT_COMMIT = 0x824,
    R_RMS_CYCLES = 0x828,
    R_RMS_ERROR = 0x82c,
    R_RMS_DEBUG_INDEX = 0x830,
    R_RMS_DEBUG_DATA = 0x834,
    R_RMS_REQUESTS = 0x838,
    R_WO_ENABLE = 0x840,
    R_WO_CAP = 0x844,
    R_WO_REQUESTS = 0x848
};

typedef struct { void *base; size_t length; volatile uint32_t *p; } Mapping;
typedef struct {
    const float *source;
    volatile uint32_t *guard_base;
    uint64_t phys;
    size_t words, capacity_words;
    uint32_t rows, cols;
} ResidentWeight;
typedef struct {
    int mem_fd, lock_fd;
    Mapping maps[11];
    int sampler_prepared, embedding_prepared;
    const float *embedding_source;
    uint32_t max_rows, max_cols;
    int resident_weights, weights_prepared;
    ResidentWeight *weights;
    size_t weight_count;
    int ready, failed, in_flight;
} Accel;
static Accel g = { .mem_fd=-1, .lock_fd=-1 };
static uint32_t rope_positions, kvc_layers, kvc_positions, norm_layers;
static int final_norm_prepared, ctrl_claimed;
static void barrier(void)
{
    __asm__ volatile("dsb sy" ::: "memory");
}

static uint32_t fp_bits(float f)
{
    uint32_t u;
    memcpy(&u, &f, sizeof(u));
    return u;
}

uint64_t fpga_now_ns(void)
{
    struct timespec t;

    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) {
        fprintf(stderr, "clock_gettime failed: %s\n", strerror(errno));

        if (g.in_flight)
            fprintf(stderr,
                    "FPGA completion is unconfirmed; "
                    "no transaction cancellation was performed.\n");

        exit(EXIT_FAILURE);
    }

    return (uint64_t)t.tv_sec * UINT64_C(1000000000) +
           (uint64_t)t.tv_nsec;
}

static uint32_t reg_read(unsigned slot, unsigned offset)
{
    uint32_t u;

    barrier();
    u = g.maps[slot].p[offset / 4];
    barrier();

    return u;
}

static int check_var_identity(void)
{
    const uint32_t expected_version = UINT32_C(0x47564D32);
    const uint32_t expected_id[4] = BP_BUILD_WORDS;
    const uint32_t expected_sched = UINT32_C(0x000C0001);
    const uint32_t expected_settle = UINT32_C(8);

    const unsigned id_offsets[4] = {
        R_BUILD_ID_0, R_BUILD_ID_1, R_BUILD_ID_2, R_BUILD_ID_3
    };

    uint32_t version = reg_read(0, R_VERSION);

    fprintf(stderr,
            "[GEMV-ID] VERSION actual=0x%08" PRIx32
            " expected=0x%08" PRIx32 "\n",
            version, expected_version);
    fflush(stderr);

    if (version != expected_version) {
        fprintf(stderr,
                "[GEMV-ID] FAIL: VERSION mismatch; "
                "extension registers were NOT read.\n");
        return -1;
    }

    uint32_t actual_id[4];
    int id_matches = 1;

    for (unsigned i = 0; i < 4; ++i) {
        actual_id[i] = reg_read(0, id_offsets[i]);
        if (actual_id[i] != expected_id[i])
            id_matches = 0;
    }

    fprintf(stderr,
            "[GEMV-ID] BUILD_ID actual="
            "%08" PRIx32 "%08" PRIx32
            "%08" PRIx32 "%08" PRIx32 "\n",
            actual_id[3], actual_id[2],
            actual_id[1], actual_id[0]);

    fprintf(stderr,
            "[GEMV-ID] BUILD_ID expected="
            "%08" PRIx32 "%08" PRIx32
            "%08" PRIx32 "%08" PRIx32 "\n",
            expected_id[3], expected_id[2],
            expected_id[1], expected_id[0]);
    fflush(stderr);

    if (!id_matches) {
        fprintf(stderr,
                "[GEMV-ID] FAIL: BUILD_ID mismatch; "
                "shared DDR initialization was not started.\n");
        return -1;
    }

    uint32_t sched = reg_read(0, R_SCHED_INFO);
    uint32_t settle = reg_read(0, R_FP32_SETTLE);

    fprintf(stderr,
            "[GEMV-ID] SCHED_INFO actual=0x%08" PRIx32
            " expected=0x%08" PRIx32 "\n",
            sched, expected_sched);

    fprintf(stderr,
            "[GEMV-ID] SCHED_REV=%" PRIu32
            " STREAM_PIPE=%" PRIu32
            " FP32_SETTLE_CYCLES=%" PRIu32
            " expected_settle=%" PRIu32 "\n",
            sched >> 16, sched & UINT32_C(1),
            settle, expected_settle);

    if (sched != expected_sched || settle != expected_settle) {
        fprintf(stderr,
                "[GEMV-ID] FAIL: scheduling parameter mismatch; "
                "shared DDR initialization was not started.\n");
        return -1;
    }

    uint32_t profile_info = reg_read(0, R_PROFILE_INFO);

    fprintf(stderr,
            "[GEMV-ID] PROFILE_INFO actual=0x%08" PRIx32
            " expected=0x47565031\n",
            profile_info);

    if (profile_info != UINT32_C(0x47565031)) {
        fprintf(stderr,
                "[GEMV-ID] FAIL: profiling CSR revision mismatch; "
                "shared DDR initialization was not started.\n");
        return -1;
    }

    uint32_t wpf_info = reg_read(0, R_WPF_INFO);
    uint32_t wpf_max_cols = reg_read(0, R_WPF_MAX_COLS);
    uint32_t expected_wpf_max_cols = 512u;

    fprintf(stderr,
            "[WPF-ID] INFO=0x%08" PRIx32
            " max_overlap_cols=%" PRIu32 "\n",
            wpf_info, wpf_max_cols);

    if (wpf_info != UINT32_C(0x57504631) ||
        wpf_max_cols != expected_wpf_max_cols) {
        fprintf(stderr,
                "[WPF-ID] FAIL: prefetch capability mismatch; "
                "shared DDR initialization was not started.\n");
        return -1;
    }

    uint32_t cal_info = reg_read(0, 0x088);
    if (cal_info != UINT32_C(0x46504331)) {
        fprintf(stderr,
                "[FP32-CAL] FAIL: INFO=0x%08" PRIx32 "\n",
                cal_info);
        return -1;
    }

    uint32_t cal_status = reg_read(0, 0x08C);
    uint32_t mul_capture = reg_read(0, 0x090);
    uint32_t add_capture = reg_read(0, 0x094);
    uint32_t mul_mask = reg_read(0, 0x098);
    uint32_t add_mask = reg_read(0, 0x09C);
    uint32_t cal_samples = reg_read(0, 0x0A0);
    uint32_t add_b_delay = reg_read(0, 0x0A4);

    fprintf(stderr,
            "[FP32-CAL] ADD_EXTERNAL_B_DELAY=%" PRIu32 "\n",
            add_b_delay);

    fprintf(stderr,
            "[FP32-CAL] INFO=0x%08" PRIx32
            " STATUS=0x%08" PRIx32
            " samples=%" PRIu32 "\n",
            cal_info, cal_status, cal_samples);

    fprintf(stderr,
            "[FP32-CAL] MUL_CAPTURE_EDGES=%" PRIu32
            " ADD_CAPTURE_EDGES=%" PRIu32
            " MUL_MASK=0x%04" PRIx32
            " ADD_MASK=0x%04" PRIx32 "\n",
            mul_capture, add_capture, mul_mask, add_mask);

    if (add_b_delay != UINT32_C(2) ||
        cal_status != UINT32_C(0x0000000E) ||
        cal_samples != UINT32_C(112) ||
        mul_capture != UINT32_C(4) ||
        add_capture != UINT32_C(5) ||
        mul_mask != (UINT32_C(1) << (mul_capture - 1)) ||
        add_mask != (UINT32_C(1) << (add_capture - 1))) {
        fprintf(stderr,
                "[FP32-CAL] FAIL: no confirmed continuous-input "
                "alignment; shared DDR initialization was not started.\n");
        return -1;
    }

    fprintf(stderr,
            "[FP32-CAL] PASS: continuous-input alignment found "
            "for the multiplier and B-aligned adder "
            "with ena=3'b111.\n");

    fprintf(stderr,
            "[GEMV-ID] PASS: VERSION, BUILD_ID, schedule and profiling CSRs match.\n");
    return 0;
}

static void reg_write(unsigned offset, uint32_t value)
{
    barrier();
    g.maps[0].p[offset / 4] = value;
    barrier();
}

static int check_cmdline(void)
{
    FILE *f;
    char *line = NULL;
    size_t capacity = 0;
    ssize_t length;
    int count = 0;
    int valid = 1;
    char *save = NULL;

    f = fopen("/proc/cmdline", "r");
    if (!f)
        return -1;

    length = getline(&line, &capacity, f);
    fclose(f);

    if (length < 0) {
        free(line);
        return -1;
    }

    for (char *p = strtok_r(line, " \t\r\n", &save);
         p;
         p = strtok_r(NULL, " \t\r\n", &save)) {

        if (strncmp(p, "mem=", 4) == 0) {
            ++count;

            if (strcmp(p, "mem=896M") != 0)
                valid = 0;
        }
    }

    free(line);
    return valid && count == 1 ? 0 : -1;
}

static int map_physical(unsigned slot, uint64_t phys, size_t bytes)
{
    long page_size = sysconf(_SC_PAGESIZE);
    uint64_t aligned;
    size_t delta, length;
    void *base;

    if (page_size <= 0 ||
        (page_size & (page_size - 1)) != 0)
        return -1;

    if (bytes == 0 ||
        phys > (uint64_t)INT64_MAX ||
        (uint64_t)bytes > (uint64_t)INT64_MAX - phys)
        return -1;

    aligned = phys & ~((uint64_t)page_size - 1);
    delta = (size_t)(phys - aligned);

    if (delta > SIZE_MAX - (size_t)page_size ||
        bytes > SIZE_MAX - delta - (size_t)page_size)
        return -1;

    length = (bytes + delta + (size_t)page_size - 1) &
             ~((size_t)page_size - 1);

    base = mmap(NULL, length,
                PROT_READ | PROT_WRITE,
                MAP_SHARED, g.mem_fd, (off_t)aligned);

    if (base == MAP_FAILED)
        return -1;

    g.maps[slot].base = base;
    g.maps[slot].length = length;
    g.maps[slot].p =
        (volatile uint32_t *)((unsigned char *)base + delta);

    return 0;
}

static volatile uint32_t *data(unsigned slot)
{
    return g.maps[slot].p + GUARD_WORDS;
}

static uint32_t guard_value(unsigned slot, unsigned index, int after)
{
    return UINT32_C(0x13579BDF) ^
           ((uint32_t)slot << 24) ^
           ((uint32_t)index * UINT32_C(0x9E3779B9)) ^
           (after ? UINT32_C(0xFFFF0000) : 0);
}

static void set_guards_at(
    volatile uint32_t *p,
    unsigned slot,
    size_t words)
{
    for (unsigned i = 0; i < GUARD_WORDS; ++i) {
        p[i] = guard_value(slot, i, 0);
        p[GUARD_WORDS + words + i] =
            guard_value(slot, i, 1);
    }
}

static int guards_ok_at(
    volatile uint32_t *p,
    unsigned slot,
    size_t words)
{
    for (unsigned i = 0; i < GUARD_WORDS; ++i) {
        if (p[i] != guard_value(slot, i, 0) ||
            p[GUARD_WORDS + words + i] !=
                guard_value(slot, i, 1))
            return 0;
    }

    return 1;
}

static void set_guards(unsigned slot, size_t words)
{
    set_guards_at(g.maps[slot].p, slot, words);
}

static int guards_ok(unsigned slot, size_t words)
{
    return guards_ok_at(g.maps[slot].p, slot, words);
}

static int all_idle(void)
{
    for (unsigned slot = 0; slot < 4; ++slot) {
        if (reg_read(slot, R_STATUS) & 1u)
            return 0;
    }

    return 1;
}

static int write_checked(unsigned offset, uint32_t value)
{
    reg_write(offset, value);
    return reg_read(0, offset) == value ? 0 : -1;
}

static int run_error(const char *message)
{
    g.failed=1;
    fprintf(stderr,"FPGA error: %s\n",message);
    if(g.in_flight) fprintf(stderr,"FPGA completion unconfirmed; ownership retained; no CLEAR or retry\n");
    return -1;
}
static void close_mappings(void)
{
    if(ctrl_claimed) {
        run_error("CTRL1 ownership unresolved; retaining mappings and lock until process exit");
        return;
    }
    for(unsigned slot=0;slot<11;slot++)
        if(g.maps[slot].length) munmap(g.maps[slot].base,g.maps[slot].length);
    if(g.mem_fd>=0) close(g.mem_fd);
    if(g.lock_fd>=0) close(g.lock_fd);
    free(g.weights);
    g=(Accel){.mem_fd=-1,.lock_fd=-1};
    rope_positions=kvc_layers=kvc_positions=norm_layers=0;
    final_norm_prepared=0;
}
static int open_mappings(void)
{
    const uint32_t max_rows=1536,max_cols=768;
    uint64_t w_bytes,vector_bytes;
    if(g.ready || g.mem_fd>=0 || g.lock_fd>=0) return -1;
    g.resident_weights=1;
    if (geteuid() != 0) {
        fprintf(stderr, "Run the FPGA program with sudo.\n");
        return -1;
    }

    if (check_cmdline() != 0) {
        fprintf(stderr,
                "GEMV requires exactly one mem=896M boot argument.\n");
        return -1;
    }

    if (max_rows < 4 || max_rows > 32768 || (max_rows & 3u) ||
        max_cols < 4 || max_cols > 8192 || (max_cols & 3u)) {
        fprintf(stderr, "Unsupported shape max_rows=%" PRIu32
                " max_cols=%" PRIu32 "\n", max_rows, max_cols);
        return -1;
    }

    w_bytes = (uint64_t)max_rows * max_cols * sizeof(float);
    vector_bytes = (uint64_t)max_cols * sizeof(float);
    uint64_t y_bytes = (uint64_t)max_rows * sizeof(float);
    uint64_t staging_w_bytes = (uint64_t)max_rows * max_cols * sizeof(float);

    if (W_PHYS < DDR_BEGIN + GUARD_BYTES ||
        W_PHYS + w_bytes + GUARD_BYTES > WEIGHT_DDR_END ||
        X_PHYS + vector_bytes + 2 * GUARD_BYTES > Y_PHYS - GUARD_BYTES ||
        Y_PHYS + y_bytes + 2 * GUARD_BYTES > DDR_END ||
        staging_w_bytes > WEIGHT_DDR_END - W_PHYS - GUARD_BYTES) {
        fprintf(stderr,
                "Guarded buffers do not fit the shared DDR layout.\n");
        return -1;
    }

    g.lock_fd = open(LOCK_PATH,
                     O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
                     0600);

    if (g.lock_fd < 0) {
        fprintf(stderr, "open %s: %s\n", LOCK_PATH, strerror(errno));
        goto error;
    }

    if (flock(g.lock_fd, LOCK_EX | LOCK_NB) != 0) {
        fprintf(stderr, "flock %s: %s\n", LOCK_PATH, strerror(errno));
        goto error;
    }

    g.mem_fd = open("/dev/mem", O_RDWR | O_SYNC | O_CLOEXEC);

    if (g.mem_fd < 0) {
        perror("open /dev/mem");
        goto error;
    }

    if (map_physical(0, VAR_CSR, 4096) ||
        map_physical(1, FIXED_CSR, 4096) ||
        map_physical(2, DDR_CSR, 4096) ||
        map_physical(3, FP32_CSR, 4096)) {
        fprintf(stderr, "Cannot map CSR registers.\n");
        goto error;
    }

    if (check_var_identity() != 0)
        goto error;

    if (reg_read(0, 0x640) != 0x4b564331u || reg_read(0, 0x680) != 0x41545431u) {
        fprintf(stderr, "ATT1/KVC1 image required by this driver.\n");
        goto error;
    }
    if (reg_read(0, R_RMS_CAP) != 0x524d534eu ||
        reg_read(0, R_RMS_REV) != 0x00010001u || write_checked(R_RMS_ENABLE, 0)) {
        fprintf(stderr, "RMS1 source-matched image required by this driver.\n");
        goto error;
    }

    if (reg_read(0, R_WO_CAP) != 0x574f3105u || write_checked(R_WO_ENABLE, 0)) {
        fprintf(stderr, "WO1 source-matched image required by this driver.\n");
        goto error;
    }
    if (reg_read(1, R_VERSION) != UINT32_C(0x474D5631) ||
        reg_read(3, 0x18) != UINT32_C(0x46500001)) {
        fprintf(stderr, "Component VERSION/address mismatch.\n");
        goto error;
    }

    if (max_rows > reg_read(0, R_MAX_ROWS) ||
        max_cols > reg_read(0, R_MAX_COLS) ||
        !all_idle()) {
        fprintf(stderr, "Unsupported hardware limits or BUSY state.\n");
        goto error;
    }

    if (map_physical(4, W_PHYS - GUARD_BYTES,
                     (size_t)w_bytes + 2 * GUARD_BYTES) ||
        map_physical(5, X_PHYS - GUARD_BYTES,
                     (size_t)vector_bytes + 2 * GUARD_BYTES) ||
        map_physical(6, Y_PHYS - GUARD_BYTES,
                     (size_t)y_bytes + 2 * GUARD_BYTES)) {
        fprintf(stderr, "Cannot map shared DDR buffers.\n");
        goto error;
    }

    g.max_rows = max_rows;
    g.max_cols = max_cols;
    g.ready=1;
    fprintf(stderr,"[FPGA-READY] max_rows=1536 max_cols=768 fixed_resident=1 guards=1\n");
    return 0;
error:
    close_mappings();
    return -1;
}
static size_t upload_table_checked(
    volatile uint32_t *destination, const float *source, size_t words)
{
    _Alignas(64) uint32_t readback[16384];
    const size_t chunk_words = sizeof(readback) / sizeof(readback[0]);

    memcpy((void *)destination, source, words * sizeof(uint32_t));
    barrier();
    for (size_t offset = 0; offset < words; offset += chunk_words) {
        size_t count = words - offset;
        if (count > chunk_words)
            count = chunk_words;
        memcpy(readback, (const void *)(destination + offset),
               count * sizeof(uint32_t));
        if (memcmp(readback, source + offset, count * sizeof(uint32_t)) != 0) {
            for (size_t index = 0; index < count; ++index) {
                uint32_t expected;
                memcpy(&expected, source + offset + index, sizeof(expected));
                if (readback[index] != expected)
                    return offset + index;
            }
        }
    }
    return words;
}

static int prepare_weights(
    const float *const *weights,
    const uint32_t *rows,
    const uint32_t *cols,
    size_t count)
{
    uint64_t begin = fpga_now_ns();

    if (!g.ready || g.failed || g.in_flight || g.weights_prepared ||
        !weights || !rows || !cols || count == 0)
        return run_error("Invalid shaped weight preparation request");

    for (size_t i = 0; i < count; ++i) {
        if (!weights[i])
            return run_error("NULL weight source");
        for (size_t j = 0; j < i; ++j) {
            if (weights[i] == weights[j])
                return run_error("Duplicate weight source");
        }
        if (rows[i] < 4 || cols[i] < 4 ||
            (rows[i] & 3u) || (cols[i] & 3u) ||
            rows[i] > g.max_rows || cols[i] > g.max_cols)
            return run_error("Invalid shaped resident matrix");
    }

    if (!g.resident_weights) {
        g.weights_prepared = 1;
        fprintf(stderr,
                "[WEIGHTS] mode=copy matrices=%zu "
                "W_copy=every_call\n",
                count);
        return 0;
    }

    if (!all_idle())
        return run_error(
            "A board component is BUSY during weight loading");

    uint64_t pool_begin =
        W_PHYS + (uint64_t)g.max_rows * g.max_cols * sizeof(float) +
        GUARD_BYTES;
    uint64_t pool_limit = WEIGHT_DDR_END;

    uint64_t total_bytes = 0;
    for (size_t i = 0; i < count; ++i) {
        uint64_t words = (uint64_t)rows[i] * cols[i];
        uint64_t stride = words * sizeof(float) + 2 * (uint64_t)GUARD_BYTES;
        if (total_bytes + stride < total_bytes ||
            total_bytes + stride > (uint64_t)SIZE_MAX)
            return run_error("Shaped resident weight map is too large");
        total_bytes += stride;
    }

    if (pool_begin >= pool_limit ||
        total_bytes > pool_limit - pool_begin)
        return run_error(
            "Shaped resident weights do not fit the shared DDR pool");

    if (count > SIZE_MAX / sizeof(*g.weights))
        return run_error("Shaped resident weight allocation overflow");

    g.weights = calloc(count, sizeof(*g.weights));
    if (!g.weights)
        return run_error(
            "Cannot allocate shaped resident weight table");

    if (map_physical(
            RESIDENT_MAP_SLOT,
            pool_begin,
            (size_t)total_bytes) != 0)
        return run_error("Cannot map shaped resident weight pool");

    uint64_t offset = 0;
    for (size_t i = 0; i < count; ++i) {
        ResidentWeight *entry = &g.weights[i];
        size_t words = (size_t)rows[i] * cols[i];
        uint64_t stride =
            (uint64_t)words * sizeof(float) + 2 * (uint64_t)GUARD_BYTES;

        entry->source = weights[i];
        entry->words = words;
        entry->capacity_words = words;
        entry->rows = rows[i];
        entry->cols = cols[i];
        entry->guard_base =
            g.maps[RESIDENT_MAP_SLOT].p +
            (size_t)(offset / sizeof(uint32_t));
        entry->phys = pool_begin + offset + GUARD_BYTES;

        volatile uint32_t *dw = entry->guard_base + GUARD_WORDS;

        set_guards_at(entry->guard_base, RESIDENT_MAP_SLOT, words);

        size_t mismatch = upload_table_checked(dw, entry->source, words);
        if (mismatch != words) {
            fprintf(stderr,
                    "[WEIGHTS] matrix=%zu word=%zu\n",
                    i, mismatch);
            return run_error(
                "Shaped resident weight upload/readback mismatch");
        }

        if (!guards_ok_at(entry->guard_base, RESIDENT_MAP_SLOT, words))
            return run_error(
                "Shaped resident weight guard mismatch");

        barrier();
        offset += stride;
    }

    g.weight_count = count;
    g.weights_prepared = 1;

    uint64_t elapsed = fpga_now_ns() - begin;

    fprintf(stderr,
            "[WEIGHTS] mode=resident matrices=%zu "
            "payload_bytes=%" PRIu64
            " pool_bytes=%" PRIu64
            " load_ms=%.3f initial_readback=PASS\n",
            count, total_bytes - 2u * count * GUARD_BYTES,
            total_bytes, (double)elapsed / 1000000.0);

    return 0;
}

static int prepare_rope(const float *coefficients, uint32_t positions)
{
    rope_positions = 0;
    if (!g.ready || g.failed || g.in_flight || !coefficients ||
        !positions || positions > 256 || !all_idle())
        return run_error("Invalid RoPE table upload");
    if (reg_read(0, 0x600) != 0x524f5031u)
        return run_error("ROP1 capability mismatch");
    if (write_checked(0x604, 0)) return run_error("RoPE disable failed");
    for (uint32_t i = 0; i < positions * 24; ++i) {
        if (write_checked(0x60c, i) ||
            write_checked(0x610, fp_bits(coefficients[2*i])) ||
            write_checked(0x614, fp_bits(coefficients[2*i+1])))
            return run_error("RoPE coefficient readback mismatch");
    }
    if (write_checked(0x618, positions)) return run_error("RoPE table commit failed");
    rope_positions = positions;
    return 0;
}

static int prepare_kvc(uint32_t layers, uint32_t positions)
{
    if (!g.ready || g.failed || g.in_flight || !all_idle() ||
        !layers || layers > 6 || !positions || positions > rope_positions ||
        reg_read(0, 0x640) != 0x4b564331u)
        return run_error("Invalid KVC1 configuration or capability");
    if (!g.maps[KVC_MAP_SLOT].length &&
        map_physical(KVC_MAP_SLOT, KVC_PHYS - GUARD_BYTES,
                     KVC_BYTES + 2 * GUARD_BYTES))
        return run_error("Cannot map KVC1 reserved DDR");
    if (write_checked(0x644, 0) || write_checked(0x684, 0) ||
        write_checked(0x688, 1)) return run_error("ATT1/KVC1 sequence reset failed");
    set_guards(KVC_MAP_SLOT, KVC_BYTES / 4);
    barrier();
    kvc_layers = layers;
    kvc_positions = positions;
    
    return 0;
}

static int prepare_norm(const float *att, const float *ffn,
                                   uint32_t layers, uint32_t dim)
{
    norm_layers = 0;
    if (!g.ready || g.failed || g.in_flight || !att || !ffn ||
        !layers || layers > 6 || dim != 288 || !all_idle())
        return run_error("Invalid RMS1 weight preparation");
    uint64_t fpcr;
    __asm__ volatile("mrs %0, fpcr" : "=r"(fpcr));
    if (fpcr & ((UINT64_C(3) << 22) | (UINT64_C(1) << 24)))
        return run_error("RMS1 requires FPCR round-to-nearest and gradual underflow");
    for (uint32_t index = 0; index < layers * dim; ++index) {
        if ((fp_bits(att[index]) & 0x7f800000u) == 0x7f800000u ||
            (fp_bits(ffn[index]) & 0x7f800000u) == 0x7f800000u)
            return run_error("RMS1 weights must be finite");
    }
    if (reg_read(0, R_RMS_CAP) != 0x524d534eu ||
        reg_read(0, R_RMS_REV) != 0x00010001u || write_checked(R_RMS_ENABLE, 0))
        return run_error("RMS1 capability/revision mismatch");
    for (uint32_t bank = 0; bank < 2u * layers; ++bank) {
        const float *source = (bank & 1u ? ffn : att) + (bank / 2u) * dim;
        if (write_checked(R_RMS_WEIGHT_INDEX, bank * dim))
            return run_error("RMS1 weight index mismatch");
        for (uint32_t index = 0; index < dim; ++index)
            reg_write(R_RMS_WEIGHT_DATA, fp_bits(source[index]));
        barrier();
        if (reg_read(0, R_RMS_WEIGHT_INDEX) != (bank + 1u) * dim)
            return run_error("RMS1 incomplete weight upload");
        reg_write(R_RMS_WEIGHT_COMMIT, bank);
        barrier();
        if (!(reg_read(0, R_RMS_WEIGHT_VALID) & (1u << bank)))
            return run_error("RMS1 weight commit failed");
        for (uint32_t index = 0; index < dim; ++index) {
            if (write_checked(R_RMS_WEIGHT_INDEX, bank * dim + index) ||
                reg_read(0, R_RMS_WEIGHT_DATA) != fp_bits(source[index]))
                return run_error("RMS1 weight readback mismatch");
        }
    }
    norm_layers = layers;
    return 0;
}

static int prepare_final_norm(const float *weight, uint32_t dim)
{
    final_norm_prepared = 0;
    if (!g.ready || g.failed || g.in_flight || !weight || dim != 288 || !all_idle())
        return run_error("FN1 invalid weight preparation");
    uint64_t fpcr;
    __asm__ volatile("mrs %0, fpcr" : "=r"(fpcr));
    if (fpcr & ((UINT64_C(3) << 22) | (UINT64_C(1) << 24)))
        return run_error("FN1 requires RNE and gradual underflow");
    for (uint32_t i = 0; i < dim; ++i)
        if ((fp_bits(weight[i]) & 0x7f800000u) == 0x7f800000u)
            return run_error("FN1 weights must be finite");
    if (reg_read(0, R_RMS_CAP) != 0x524d534eu ||
        reg_read(0, R_RMS_REV) != 0x00010001u ||
        write_checked(R_RMS_ENABLE, 0) || write_checked(R_RMS_WEIGHT_INDEX, 3456))
        return run_error("FN1 capability or weight index mismatch");
    for (uint32_t i = 0; i < dim; ++i)
        reg_write(R_RMS_WEIGHT_DATA, fp_bits(weight[i]));
    barrier();
    if (reg_read(0, R_RMS_WEIGHT_INDEX) != 3744)
        return run_error("FN1 incomplete weight upload");
    reg_write(R_RMS_WEIGHT_COMMIT, 12);
    barrier();
    if (!(reg_read(0, R_RMS_WEIGHT_VALID) & (1u << 12)))
        return run_error("FN1 weight commit failed");
    for (uint32_t i = 0; i < dim; ++i)
        if (write_checked(R_RMS_WEIGHT_INDEX, 3456 + i) ||
            reg_read(0, R_RMS_WEIGHT_DATA) != fp_bits(weight[i]))
            return run_error("FN1 weight readback mismatch");
    final_norm_prepared = 1;
    return 0;
}

static int embedding_ranges_overlap(uintptr_t a, size_t an, uintptr_t b, size_t bn)
{
    return a <= b ? b - a < an : a - b < bn;
}

static int prepare_embedding(const float *table, uint32_t vocab, uint32_t dim)
{
    if (!g.ready || g.failed || g.in_flight ||
        g.embedding_prepared || !table || vocab != 32000 || dim != 288 ||
        (uintptr_t)table > UINTPTR_MAX - (EMB_BYTES - 1u) || !all_idle())
        return run_error("EMB1 invalid table or unavailable");
    if (W_PHYS + (uint64_t)g.max_rows * g.max_cols * 4u + GUARD_BYTES > EMB_PHYS - GUARD_BYTES)
        return run_error("EMB1 staging overlap");
    for (size_t i = 0; i < g.weight_count; ++i)
        if (g.weights[i].phys + (uint64_t)g.weights[i].capacity_words * 4u + GUARD_BYTES > EMB_PHYS - GUARD_BYTES)
            return run_error("EMB1 resident weight overlap");
    for (unsigned i = 0; i < 11; ++i)
        if (g.maps[i].length && embedding_ranges_overlap((uintptr_t)table, EMB_BYTES,
                (uintptr_t)g.maps[i].base, g.maps[i].length))
            return run_error("EMB1 source aliases device memory");
    if (map_physical(EMB_MAP_SLOT, EMB_PHYS - GUARD_BYTES, EMB_BYTES + 2u * GUARD_BYTES))
        return run_error("EMB1 table mmap failure");
    volatile uint32_t *destination = data(EMB_MAP_SLOT);
    set_guards(EMB_MAP_SLOT, EMB_WORDS);
    size_t mismatch = upload_table_checked(destination, table, EMB_WORDS);
    if (mismatch != EMB_WORDS) {
        fprintf(stderr, "[EMB1] word=%zu\n", mismatch);
        return run_error("EMB1 full table readback mismatch");
    }
    if (!guards_ok(EMB_MAP_SLOT, EMB_WORDS)) return run_error("EMB1 table guard mismatch");
    g.embedding_source = table;
    g.embedding_prepared = 1;
    return 0;
}

#define SMP_MAP_SLOT 10
#define SMP_BASE UINT64_C(0xBF000000)
#define SMP_MAP_BYTES 0xC1000u
enum {
    R_SMP_CAP=0x880, R_SMP_TEMP=0x884, R_SMP_TOPP=0x888,
    R_SMP_LO=0x88c, R_SMP_HI=0x890, R_SMP_TOKEN=0x894,
    R_SMP_ERROR=0x898, R_SMP_COUNT=0x89c, R_SMP_TRUNC=0x8a0,
    R_SMP_COIN=0x8a4, R_SMP_SUM=0x8a8, R_SMP_SORTED=0x8ac,
    R_SMP_PC=0x8b0, R_SMP_VALID=0x8b4, R_SMP_FAILURES=0x8b8
};
static const uint32_t smp_offsets[5]={0x40,0x20040,0x40040,0x80040,0xc0040};
static const uint32_t smp_words[5]={32000,32000,64000,64000,16};

static volatile uint32_t *smp_area(unsigned area)
{
    return g.maps[SMP_MAP_SLOT].p+smp_offsets[area]/4u;
}

static uint32_t smp_guard(unsigned area,unsigned side,unsigned index)
{
    return 0x5a91c600u ^ (area<<20) ^ (side<<16) ^ index;
}

static int smp_guards(int initialize)
{
    for(unsigned area=0;area<5;++area) {
        volatile uint32_t *front=smp_area(area)-GUARD_WORDS;
        volatile uint32_t *tail=smp_area(area)+smp_words[area];
        for(unsigned i=0;i<GUARD_WORDS;++i) {
            if(initialize) { front[i]=smp_guard(area,0,i);tail[i]=smp_guard(area,1,i); }
            else if(front[i]!=smp_guard(area,0,i) || tail[i]!=smp_guard(area,1,i)) return 0;
        }
    }
    barrier();return 1;
}

static int prepare_sampler(float temperature,float topp,uint64_t seed)
{
    uint64_t fpcr;
    __asm__ volatile("mrs %0, fpcr":"=r"(fpcr));
    uint32_t t=fp_bits(temperature),p=fp_bits(topp);
    if(!g.ready || g.failed || g.in_flight || !all_idle() ||
       fpcr!=0 || (t&0x7f800000u)==0x7f800000u || (p&0x7f800000u)==0x7f800000u ||
       ((t&0x80000000u) && (t&0x7fffffffu)))
        return run_error("SMP1 invalid parameters, FPCR or unavailable");
    if(reg_read(0,R_SMP_CAP)!=0x534d5001u) return run_error("SMP1 capability mismatch");
    if(!g.sampler_prepared) {
        if(map_physical(SMP_MAP_SLOT,SMP_BASE,SMP_MAP_BYTES))
            return run_error("SMP1 scratch mmap failure");
        smp_guards(1);
        if(!smp_guards(0)) return run_error("SMP1 scratch guard initialization failed");
        g.sampler_prepared=1;
    } else if(!smp_guards(0)) return run_error("SMP1 reset guard mismatch");
    if(write_checked(R_SMP_TEMP,t) || write_checked(R_SMP_TOPP,p) ||
       write_checked(R_SMP_LO,(uint32_t)seed) || write_checked(R_SMP_HI,(uint32_t)(seed>>32)))
        return run_error("SMP1 parameter/reset readback mismatch");

    return 0;
}

#include <sys/ioctl.h>

static uint64_t ctrl_generation;
static volatile uint32_t *ctrl_words(uint32_t address)
{
    return data(4)+(address-(uint32_t)W_PHYS)/4;
}
static void ctrl_store(uint32_t address,const uint32_t *words,size_t count)
{
    volatile uint32_t *p=ctrl_words(address);
    for(size_t i=0;i<count;i++) p[i]=words[i];
}
static int ctrl_readback(uint32_t address,const uint32_t *words,size_t count)
{
    volatile uint32_t *p=ctrl_words(address);
    for(size_t i=0;i<count;i++) if(p[i]!=words[i]) return -1;
    return 0;
}
int fpga_request(int classifier_fd,const uint32_t *tokens,uint32_t count,
    uint32_t limit,int generation,int32_t stop_token,float temperature,float top_p,
    uint64_t seed,FpgaOutput output,void *context,FpgaTiming *timing)
{
    const uint32_t rows[4]={864,288,1536,288},cols[4]={288,288,288,768};
    const uint32_t offsets[4]={0x40,0xf30c0,0x144140,0x2f41c0};
    const uint32_t scratch[][2]={{0xba400080,512},{0xba400440,192},{0xba400840,1024},
        {0xba401040,1024},{0xba401840,256},{0xba402040,1152},{0xba404040,6144},
        {0xba406040,3072},{0xba408040,3072},{0xba410040,128000},{0xba430040,256}};
    uint32_t descriptor[128]={0},table[48]={0},metadata[64],*logits=NULL;
    struct c64_claim claim={0};
    uint64_t begin=fpga_now_ns(),mark,deadline;
    uint32_t slot=0,status;
    int result=-1;
    if(!timing) return run_error("CTRL1 missing timing result");
    memset(timing,0,sizeof(*timing));
    if(!g.ready || g.failed || g.in_flight || ctrl_claimed || classifier_fd<0 ||
       !tokens || !output || !count || count>256 || !limit || limit>256 ||
       (generation!=0 && generation!=1) || (!generation && count!=limit) ||
       (stop_token < -1 || stop_token>=32000) ||
       g.max_rows!=1536 || g.max_cols!=768 || g.weight_count!=24 ||
       !g.resident_weights || !g.weights_prepared || !g.embedding_prepared || !g.sampler_prepared ||
       rope_positions!=256 || kvc_layers!=6 || kvc_positions!=256 || norm_layers!=6 ||
       !final_norm_prepared || !all_idle() || reg_read(0,0x900)!=0x43545231 ||
       reg_read(0,0x904)!=1 || reg_read(0,0x930)) return run_error("CTRL1 unavailable/model shape/ownership mismatch");
    for(uint32_t i=0;i<count;i++) if(tokens[i]>=32000) return run_error("CTRL1 token out of range");
    uint32_t tb=fp_bits(temperature),pb=fp_bits(top_p);
    if((tb&0x7f800000)==0x7f800000 || ((tb>>31) && (tb&0x7fffffff)) ||
       (pb&0x7f800000)==0x7f800000) return run_error("CTRL1 invalid sampling parameters");
    for(unsigned l=0;l<6;l++) {
        for(unsigned j=0;j<4;j++) {
            const ResidentWeight *w=&g.weights[l*4+j];
            uint32_t address=0xba880080+l*0x3cc200+offsets[j];
            if(w->phys!=address || w->rows!=rows[j] || w->cols!=cols[j] ||
               !guards_ok_at(w->guard_base,RESIDENT_MAP_SLOT,w->words))
                return run_error("CTRL1 exact resident layout/guard mismatch");
            table[l*8+j]=address;
        }
        table[l*8+4]=l;table[l*8+5]=288;table[l*8+6]=768;
    }
    logits=malloc(32000*4);if(!logits) return run_error("CTRL1 output allocation failed");
    set_guards(5,768);set_guards(6,1536);
    
    for(unsigned k=0;k<sizeof(scratch)/sizeof(scratch[0]);k++) {
        volatile uint32_t *p=ctrl_words(scratch[k][0]-64);
        for(unsigned i=0;i<16;i++) p[i]=0xa5a5a5a5;
        p=ctrl_words(scratch[k][0]+scratch[k][1]);
        for(unsigned i=0;i<16;i++) p[i]=0xa5a5a5a5;
    }
    ctrl_store(0xba400440,table,48);ctrl_store(0xba400840,tokens,count);barrier();
    if(ctrl_readback(0xba400440,table,48) || ctrl_readback(0xba400840,tokens,count)) {
        run_error("CTRL1 descriptor input readback failed");goto out;
    }
    uint32_t previous=reg_read(0,0x910);
    if(previous==UINT32_MAX || ctrl_generation>=UINT32_MAX) { run_error("CTRL1 identity exhausted");goto out; }
    claim.version=C64_ABI;claim.bytes=sizeof(claim);claim.request_id=previous+1;
    claim.max_forwards=limit;claim.generation=++ctrl_generation;
    mark=fpga_now_ns();
    if(ioctl(classifier_fd,C64_CLAIM,&claim)) { run_error("CTRL1 classifier CLAIM failed");goto out; }
    timing->claim_ns=fpga_now_ns()-mark;timing->request_id=claim.request_id;
    ctrl_claimed=1;g.in_flight=1;
    descriptor[0]=0x43545231;descriptor[1]=1;descriptor[2]=512;descriptor[3]=claim.request_id;
    descriptor[4]=generation;descriptor[5]=count;descriptor[6]=limit;descriptor[7]=(uint32_t)stop_token;
    descriptor[8]=tb;descriptor[9]=pb;descriptor[10]=(uint32_t)seed;descriptor[11]=(uint32_t)(seed>>32);
    descriptor[12]=claim.model_tag;descriptor[13]=6;descriptor[14]=288;descriptor[15]=768;
    descriptor[16]=6;descriptor[17]=6;descriptor[18]=32000;descriptor[19]=256;
    descriptor[20]=0xba400440;descriptor[21]=0xba400840;descriptor[22]=0xba410040;
    descriptor[23]=0xba430040;descriptor[24]=0xba401840;descriptor[25]=claim.base_sequence;
    descriptor[26]=(uint32_t)claim.w_min;descriptor[27]=(uint32_t)claim.w_max;
    descriptor[28]=claim.request_id;descriptor[29]=claim.allzero_w;
    ctrl_store(0xba400080,descriptor,128);barrier();
    if(ctrl_readback(0xba400080,descriptor,128)) { run_error("CTRL1 request readback failed after CLAIM");goto out; }

    deadline=fpga_now_ns()+(uint64_t)limit*UINT64_C(120000000000);
    reg_write(0x908,1);barrier();
    for(;;) {
        mark=fpga_now_ns();status=reg_read(0,0x90c);
        timing->poll_ns+=fpga_now_ns()-mark;
        if(status&8) {
            uint32_t observed=reg_read(0,0x914);
            if(observed!=slot+1 || observed>limit) { run_error("CTRL1 output credit sequence mismatch");goto out; }
            mark=fpga_now_ns();barrier();
            volatile uint32_t *m=ctrl_words(0xba430040),*y=ctrl_words(0xba410040);
            for(unsigned i=0;i<64;i++) metadata[i]=m[i];
            for(unsigned i=0;i<32000;i++) logits[i]=y[i];
            barrier();timing->copy_ns+=fpga_now_ns()-mark;
            if(metadata[0]!=0x43544f31 || metadata[1]!=1 || metadata[2]!=claim.request_id ||
               metadata[3]!=observed || metadata[4]!=slot || reg_read(0,0x914)!=observed ||
               !(reg_read(0,0x90c)&8)) { run_error("CTRL1 torn output slot");goto out; }
            mark=fpga_now_ns();
            if(output(context,metadata,logits) || g.failed) { run_error("CTRL1 output consumer failed");goto out; }
            timing->consumer_ns+=fpga_now_ns()-mark;
            reg_write(0x918,claim.request_id);reg_write(0x91c,observed);barrier();slot=observed;
        } else if(!(status&1)) {
            if((status&0x44)!=0 && (status&0x44)!=0x44) {
                fprintf(stderr,"[CTRL1-FATAL] status=%08x error=%u stage=%u location=%08x pc=%u\n",
                    status,reg_read(0,0x928),reg_read(0,0x920),reg_read(0,0x924),reg_read(0,0x92c));
                run_error("CTRL1 hardware fatal");goto out;
            }
            if(status&0x46) break;
        }
        if(fpga_now_ns()>=deadline) { run_error("CTRL1 request timeout; ownership retained");goto out; }
        struct timespec pause={.tv_sec=0,.tv_nsec=100000};
        if(nanosleep(&pause,NULL) && errno!=EINTR) { run_error("CTRL1 poll sleep failed");goto out; }
    }
    if ((status & 0x46u)==2u) {
        const char *matrix_names[4]={"QKV","Wo","gateup","W2"};
        volatile uint32_t *replay=ctrl_words(0xba4018c0);
        barrier();
        for (unsigned matrix=0;matrix<4;matrix++) {
            uint32_t requests=replay[matrix*4],rows=replay[matrix*4+1];
            uint64_t cycles=(uint64_t)replay[matrix*4+2] | ((uint64_t)replay[matrix*4+3]<<32);
            fprintf(stderr,"[PERF1-REPLAY] matrix=%s requests=%" PRIu32 " row_segments=%" PRIu32
                " cycles=%" PRIu64 "\n",matrix_names[matrix],requests,rows,cycles);
        }
    }
    mark=fpga_now_ns();
    if(ioctl(classifier_fd,C64_RECONCILE,&claim)) { run_error("CTRL1 RECONCILE failed; ownership retained");goto out; }
    timing->reconcile_ns=fpga_now_ns()-mark;
    ctrl_claimed=0;g.in_flight=0;timing->forwards=claim.forwards;timing->samples=claim.samples;
    timing->rejected=!!(claim.flags&C64_CLAIM_REJECTED);
    if(timing->rejected) { errno=EINVAL;result=-1; } else result=0;
out:
    timing->wall_ns=fpga_now_ns()-begin;free(logits);return result;
}

int fpga_initialize(Model *model,float temperature,float top_p,uint64_t seed)
{
    float coefficients[256*48];
    if(open_mappings()) return -1;
    if(prepare_embedding(model->embedding,32000,288) ||
       prepare_final_norm(model->final_norm,288) ||
       prepare_norm(model->att_norm,model->ffn_norm,6,288)) return -1;
    for(unsigned position=0;position<256;position++)
        for(unsigned pair=0;pair<48;pair+=2) {
            float frequency=1.0f/powf(10000.0f,pair/48.0f);
            float angle=position*frequency;
            coefficients[position*48+pair]=cosf(angle);
            coefficients[position*48+pair+1]=sinf(angle);
        }
    if(prepare_rope(coefficients,256) || prepare_kvc(6,256) ||
       prepare_weights(model->matrices,model->rows,model->cols,24) ||
       classifier_prepare(model->classifier) ||
       prepare_sampler(temperature,top_p,seed)) return -1;
    return 0;
}
int fpga_close(void)
{
    if(classifier_close()) return -1;
    if(ctrl_claimed) return run_error("Unresolved CTRL1 lease at close");
    close_mappings();
    return 0;
}
