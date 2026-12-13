#ifndef CLS_CLASSIFIER64_H
#define CLS_CLASSIFIER64_H
#include <linux/types.h>
#include <linux/ioctl.h>
#define C64_ABI 1U
#define C64_BASE 0xb8000000ULL
#define C64_RESERVE 0x02400000ULL
#define C64_W_BYTES 36864000U
#define C64_X_BYTES 1152U
#define C64_Y_BYTES 128000U
#define C64_Y_OFF 0x0232a000U
#define C64_Y_ALLOC 131072U
#define C64_MAP_BYTES 0x0234b000U
struct c64_config {
    __u32 version, w_bytes, reserved0, reserved1;
    __u64 reserved[2];
};
struct c64_run {
    __u32 version, timeout_ms, x_bytes, y_bytes;
    __u64 sequence, x_user, y_user;
    __u64 wall_ns, input_ns, sync_ns, config_ns, wait_ns, output_ns;
    /* Offsets 0x38..0x7c in ascending order, read individually as u32. */
    __u32 csr_words[18];
    __u64 reserved[4];
};
enum c64_stage { C64_OPEN=1, C64_CONFIG, C64_WRITE, C64_READ, C64_PUBLISH,
                 C64_INPUT, C64_SYNC, C64_PRESTART, C64_WAIT, C64_RESULT, C64_RETIRING };
struct c64_diag {
    __u32 stage;
    __s32 error;
    __u64 valid_mask;
    struct c64_run run;
};
#define C64_CONFIGURE _IOW('C',0xb0,struct c64_config)
#define C64_PUBLISH_WEIGHTS _IO('C',0xb1)
#define C64_RUN _IOWR('C',0xb2,struct c64_run)
#define C64_DIAG _IOR('C',0xb3,struct c64_diag)
#define C64_RETIRE_WEIGHTS _IO('C',0xb4)
/* Request-scoped extension; all original command numbers/layouts stay intact. */
struct c64_claim {
    __u32 version, bytes, request_id, max_forwards;
    __u64 generation;
    __u32 model_tag, reserved0;
    __u32 base_sequence;
    __s32 w_min, w_max;
    __u32 allzero_w;
    __u64 claim_ns, reconcile_ns;
    __u32 forwards, samples, flags, reserved1;
    __u64 reserved[2];
};
#define C64_CLAIM _IOWR('C',0xb5,struct c64_claim)
#define C64_RECONCILE _IOWR('C',0xb6,struct c64_claim)
#define C64_CLAIM_REJECTED 1U
struct c64_ctrl_diag {
    __u32 version, bytes, valid;
    __s32 error;
    /* CTRL 0x900..0x95c, then classifier 4/38/3c/40/90/94/64/68. */
    __u32 ctrl[24], classifier[8];
};
#define C64_CTRL_DIAG _IOR('C',0xb7,struct c64_ctrl_diag)
#endif
