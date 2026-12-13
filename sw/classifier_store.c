#define _POSIX_C_SOURCE 200809L
#include "runtime.h"
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

_Static_assert(sizeof(struct c64_config)==32,"CONFIG ABI");
_Static_assert(sizeof(struct c64_run)==192,"RUN ABI");
_Static_assert(sizeof(struct c64_diag)==208,"DIAG ABI");
_Static_assert(offsetof(struct c64_run,csr_words)==88,"CSR offset");

struct c64_client { int fd; uint64_t next_sequence,prepare_ns,retire_ns; };
static struct c64_client store={.fd=-1};
static uint64_t now_ns(void)
{
    struct timespec t;
    if(clock_gettime(CLOCK_MONOTONIC_RAW,&t)) abort();
    return (uint64_t)t.tv_sec*1000000000+(uint64_t)t.tv_nsec;
}
static int overlap(const void *a,size_t na,const void *b,size_t nb)
{
    uintptr_t pa=(uintptr_t)a,pb=(uintptr_t)b;
    if(pa>UINTPTR_MAX-na || pb>UINTPTR_MAX-nb) return 1;
    return pa<pb+nb && pb<pa+na;
}
static int c64_client_prepare(struct c64_client *client,const float *authoritative)
{
    uint64_t begin;
    unsigned int tile,col,row;
    uint32_t *buffer;
    struct c64_config config={.version=C64_ABI,.w_bytes=C64_W_BYTES};
    struct c64_diag diag;
    int saved;
    const size_t tile_bytes=64U*288U*4U;
    if(!client || !authoritative || overlap(client,sizeof(*client),authoritative,C64_W_BYTES)) {
        errno=EINVAL; return -1;
    }
    if(client->fd>=0) { errno=EBUSY; return -1; }
#if defined(__aarch64__)
    {
        uint64_t fpcr;
        __asm__ volatile("mrs %0, fpcr" : "=r"(fpcr));
        if(fpcr & ((UINT64_C(3)<<22)|(UINT64_C(1)<<24))) {
            errno=ENOTSUP; return -1;
        }
    }
#else
    errno=ENOTSUP; return -1;
#endif
    begin=now_ns(); buffer=malloc(tile_bytes);
    if(!buffer) return -1;
    client->fd=open("/dev/cls_classifier64",O_RDWR|O_CLOEXEC);
    if(client->fd<0) { free(buffer); return -1; }
    if(ioctl(client->fd,C64_CONFIGURE,&config)) goto fail;
    for(tile=0;tile<500;tile++) {
        for(col=0;col<288;col++) for(row=0;row<64;row++) {
            uint32_t word,mag;
            memcpy(&word,authoritative+(size_t)(tile*64+row)*288+col,4);
            mag=word&0x7fffffffU;
            if(mag && (mag<0x00800000U || mag>=0x7f800000U)) { errno=ERANGE; goto fail; }
            buffer[col*64+row]=word;
        }
        ssize_t n=write(client->fd,buffer,tile_bytes);
        if(n!=(ssize_t)tile_bytes) {
            if(n>=0) errno=EIO;
            goto fail;
        }
    }
    
    for(tile=0;tile<500;tile++) {
        ssize_t n=read(client->fd,buffer,tile_bytes);
        if(n!=(ssize_t)tile_bytes) { if(n>=0) errno=EIO; goto fail; }
        for(col=0;col<288;col++) for(row=0;row<64;row++) {
            uint32_t word;
            memcpy(&word,authoritative+(size_t)(tile*64+row)*288+col,4);
            if(buffer[col*64+row]!=word) { errno=EILSEQ; goto fail; }
        }
    }
    if(ioctl(client->fd,C64_PUBLISH_WEIGHTS,0UL)) goto fail;
    memset(&diag,0,sizeof(diag));
    if(ioctl(client->fd,C64_DIAG,&diag)) goto fail;
    if(diag.error || diag.stage!=C64_PUBLISH || diag.run.sequence>=UINT32_MAX) {
        errno=EIO; goto fail;
    }
    client->next_sequence=diag.run.sequence+1;
    client->prepare_ns=now_ns()-begin;
    free(buffer); return 0;
fail:
    saved=errno; free(buffer);
    
    if(!ioctl(client->fd,C64_RETIRE_WEIGHTS,0UL)) { close(client->fd); client->fd=-1; }
    errno=saved; return -1;
}
static int c64_client_retire(struct c64_client *client)
{
    uint64_t begin;
    int rc;
    if(!client || client->fd<0) { errno=EINVAL; return -1; }
    begin=now_ns();
    rc=ioctl(client->fd,C64_RETIRE_WEIGHTS,0UL);
    if(rc) return rc;
    rc=close(client->fd); client->fd=-1;
    client->retire_ns=now_ns()-begin;
    return rc;
}

int classifier_prepare(const float *weights)
{
    int result=c64_client_prepare(&store,weights);
    if(!result) fprintf(stderr,"[CLASSIFIER64-PREPARE] upload_readback_qualify_publish_ms=%.6f full_original_W_comparison=1\n",store.prepare_ns/1e6);
    return result;
}
int classifier_fd(void) { return store.fd; }
int classifier_close(void)
{
    if(store.fd<0) return 0;
    if(c64_client_retire(&store)) {
        struct c64_ctrl_diag diagnostic={.version=C64_ABI,.bytes=sizeof(diagnostic)};
        int saved=errno;
        if(!ioctl(store.fd,C64_CTRL_DIAG,&diagnostic))
            fprintf(stderr,"[CTRL1-RETAINED] valid=%u error=%d status=%08x stage=%u\n",
                diagnostic.valid,diagnostic.error,diagnostic.ctrl[3],diagnostic.ctrl[8]);
        errno=saved;
        return -1;
    }
    fprintf(stderr,"[CLASSIFIER64-RETIRE] retire_ms=%.6f\n",store.retire_ns/1e6);
    return 0;
}
