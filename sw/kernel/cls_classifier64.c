// The kernel is the sole WB owner of the fixed, reserved classifier payload.
#include <linux/capability.h>
#include <linux/fs.h>
#include <linux/io.h>
#include <linux/ioport.h>
#include <linux/ktime.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/sched/signal.h>
#include <linux/uaccess.h>
#include <asm/barrier.h>
#include <asm/cpufeature.h>
#include <asm/sysreg.h>
#include "../classifier64.h"
#include "../build_id.h"

#define W_OFF 4096UL
enum c64_phase { NEW, PREPARING, PUBLISHED, RUNNING, CLAIMED, SESSION_FAILED, QUARANTINED, RETIRED };
static DEFINE_MUTEX(gate);
static enum c64_phase phase;
static bool opened, reserved, pinned, ran;
static void *payload;
static void __iomem *csr[4];
static const resource_size_t addresses[]={0x20021000,0x20023000,0x20020000,0x20022000};
static const u32 expected_build[4]=BP_BUILD_WORDS;
static unsigned long granule, written, read_back;
static u32 last_sequence;
static int w_min, w_max;
static u32 input_words[288];
static struct c64_diag active, failure;
static struct c64_ctrl_diag ctrl_failure;
static_assert(sizeof(struct c64_ctrl_diag)==144);

static_assert(sizeof(struct c64_config)==32);
static_assert(sizeof(struct c64_run)==192);
static_assert(sizeof(struct c64_diag)==208);
static_assert(offsetof(struct c64_run,csr_words)==88);
static_assert(offsetof(struct c64_run,reserved)==160);

static u32 rd(unsigned int offset) { return readl(csr[0]+offset); }
static void begin_diag(unsigned int stage,u64 seq)
{
    memset(&active,0,sizeof(active)); active.stage=stage;
    active.run.version=C64_ABI; active.run.sequence=seq;
}
static void quarantine(int error)
{
    if(phase!=QUARANTINED) {
        unsigned i;
        static const unsigned offsets[8]={4,0x38,0x3c,0x40,0x90,0x94,0x64,0x68};
        failure=active; failure.error=error;
        if(phase==CLAIMED || readl(csr[1]+0x930)) {
            ctrl_failure.version=C64_ABI;ctrl_failure.bytes=sizeof(ctrl_failure);
            ctrl_failure.error=error;ctrl_failure.valid=1;
            for(i=0;i<24;i++) ctrl_failure.ctrl[i]=readl(csr[1]+0x900+4*i);
            for(i=0;i<8;i++) ctrl_failure.classifier[i]=rd(offsets[i]);
            for(i=0;i<24;i++) pr_err("cls_ctrl_first_fault: ctrl[%03x]=%08x\n",0x900+4*i,ctrl_failure.ctrl[i]);
            for(i=0;i<8;i++) pr_err("cls_ctrl_first_fault: classifier[%03x]=%08x\n",offsets[i],ctrl_failure.classifier[i]);
        }
    }
    phase=QUARANTINED;
    if(!pinned) { __module_get(THIS_MODULE); pinned=true; }
    pr_err("cls_classifier64: quarantine stage=%u error=%d seq=%llu valid=%llx; retained ownership\n",
           failure.stage,failure.error,(unsigned long long)failure.run.sequence,
           (unsigned long long)failure.valid_mask);
}
static int copy_failed(void)
{
    if(phase==RUNNING || phase==CLAIMED) quarantine(-EFAULT);
    else if(phase!=QUARANTINED && phase!=SESSION_FAILED) {
        failure=active; failure.error=-EFAULT; phase=SESSION_FAILED;
    }
    return -EFAULT;
}
static bool user_range(u64 address,u64 bytes)
{
    // Explicitly reject ARM64 top-byte tags and wrapping ranges before uaccess.
    return address && !(address>>56) && bytes && address<=((1ULL<<56)-bytes) &&
           access_ok(u64_to_user_ptr(address),bytes);
}
static bool identity(void)
{
    unsigned int i;
    if(rd(0x1c)!=0x434c5333 || rd(0x20)!=1 || rd(0x24)!=31 ||
       rd(0x10)!=C64_W_BYTES || rd(0x14)!=32000 || rd(0x18)!=200000000) return false;
    if(readl(csr[1]+0x24)!=0x47564d32 || readl(csr[1]+0x80)!=0x47565031) return false;
    for(i=0;i<4;i++)
        if(rd(0x28+4*i)!=expected_build[i] || readl(csr[1]+0x4c+4*i)!=expected_build[i]) return false;
    return true;
}
static bool idle(void)
{
    unsigned int i;
    for(i=0;i<4;i++) if(readl(csr[i]+4)&1) return false;
    return !(rd(4)&0xe8); // fatal, pending AR, outstanding reads or writer.
}
static bool safe(void)
{
    if(!identity() || !idle()) { quarantine(-EIO); return false; }
    return true;
}
static void maintain(unsigned long offset,unsigned long bytes,bool discard)
{
    unsigned long p=(unsigned long)payload+offset, end=p+bytes;
    dsb(sy);
    for(;p<end;p+=granule) {
        if(discard) asm volatile("dc ivac, %0"::"r"(p):"memory");
        else asm volatile("dc civac, %0"::"r"(p):"memory");
    }
    dsb(sy);
}
static bool guards_ok(bool fresh)
{
    unsigned long i;
    const u8 *p=payload;
    if(!payload) return true;
    if(fresh) {
        maintain(0,4096,true); maintain(W_OFF+C64_W_BYTES,4096,true);
        maintain(C64_Y_OFF+C64_Y_ALLOC,4096,true);
    }
    for(i=0;i<4096;i++)
        if(p[i]!=0xa5 || p[W_OFF+C64_W_BYTES+i]!=0xa5 ||
           p[C64_Y_OFF+C64_Y_ALLOC+i]!=0xa5) return false;
    return true;
}
static int exponents(const u32 *words,unsigned long count,int *minimum,int *maximum)
{
    unsigned long i;
    *minimum=128; *maximum=-127;
    for(i=0;i<count;i++) {
        u32 mag=words[i]&0x7fffffff;
        unsigned int e=(mag>>23)&255;
        if(!mag) continue;
        if(!e || e==255) return -ERANGE;
        *minimum=min(*minimum,(int)e-127); *maximum=max(*maximum,(int)e-127);
    }
    return 0;
}
static bool config_word(unsigned int off,u32 value)
{
    writel(value,csr[0]+off);
    return rd(off)==value;
}
static bool collect_and_check(struct c64_run *r,u32 expected_x_written)
{
    unsigned int i;
    u32 *w=r->csr_words;
    if(rd(4)!=2) return false;
    for(i=0;i<18;i++) {
        w[i]=rd(0x38+4*i);
        active.run.csr_words[i]=w[i]; active.valid_mask|=1ULL<<i;
    }
    if(rd(4)!=2 || rd(0x38)!=w[0] || rd(0x3c)!=w[1]) return false;
    return w[0]==r->sequence && w[1]==r->sequence && !w[2] && w[3]>=1152000 &&
        w[4]==9000 && w[5]==1152000 && w[6]==32000 && w[7]==500 &&
        w[8]==4000 && w[9]==500 && w[10]>=1 && w[10]<=4 &&
        !w[11] && !w[12] && w[13]==expected_x_written && w[14]==9216000 && w[15]==9216000;
}
static bool user_overlap(u64 a,u64 na,u64 b,u64 nb)
{
    if(a>U64_MAX-na || b>U64_MAX-nb) return true;
    return a<b+nb && b<a+na;
}
static int run_command(struct c64_run *r,unsigned long argument)
{
    u64 begin, t, deadline;
    int x_min,x_max;
    u32 status;
    unsigned int i;
    if(r->version!=C64_ABI || !r->timeout_ms || r->timeout_ms>60000 ||
       r->x_bytes!=C64_X_BYTES || r->y_bytes!=C64_Y_BYTES ||
       r->wall_ns || r->input_ns || r->sync_ns || r->config_ns || r->wait_ns || r->output_ns)
        return -EINVAL;
    for(i=0;i<18;i++) if(r->csr_words[i]) return -EINVAL;
    for(i=0;i<4;i++) if(r->reserved[i]) return -EINVAL;
    if(!r->x_user || !r->y_user ||
       user_overlap(r->x_user,C64_X_BYTES,r->y_user,C64_Y_BYTES) ||
       user_overlap(r->x_user,C64_X_BYTES,argument,sizeof(*r)) ||
       user_overlap(r->y_user,C64_Y_BYTES,argument,sizeof(*r))) return -EINVAL;
    if(!user_range(r->x_user,C64_X_BYTES) || !user_range(r->y_user,C64_Y_BYTES)) return -EFAULT;
    if(phase!=PUBLISHED) return -EBUSY;
    if(last_sequence==0xffffffff || r->sequence!=(u64)last_sequence+1) return -EINVAL;
    begin_diag(C64_INPUT,r->sequence); active.run.timeout_ms=r->timeout_ms;
    begin=ktime_get_ns();
    if(copy_from_user(input_words,u64_to_user_ptr(r->x_user),C64_X_BYTES)) return copy_failed();
    if(exponents(input_words,288,&x_min,&x_max) ||
       (x_min<=x_max && w_min<=w_max && (x_min+w_min < -103 || x_max+w_max > 110)))
        return -ERANGE; // No command or sequence mutation on numeric fallback.
    r->input_ns=ktime_get_ns()-begin; active.run.input_ns=r->input_ns;
    active.stage=C64_SYNC; t=ktime_get_ns();
    if(!safe()) return -EIO;
    if(!guards_ok(true) || rd(0x38)!=last_sequence) { quarantine(-EIO); return -EIO; }
    // Immutable W is not maintained here. Only the output allocation changes owner.
    memset(payload+C64_Y_OFF,0xff,C64_Y_ALLOC);
    maintain(C64_Y_OFF,C64_Y_ALLOC,false);
    r->sync_ns=ktime_get_ns()-t; active.run.sync_ns=r->sync_ns;
    active.stage=C64_PRESTART; t=ktime_get_ns();
    if(!config_word(8,(u32)(C64_BASE+W_OFF)) ||
       !config_word(12,(u32)(C64_BASE+C64_Y_OFF)) || !config_word(0x88,0)) {
        quarantine(-EIO); return -EIO;
    }
    for(i=0;i<288;i++) writel(input_words[i],csr[0]+0x8c);
    dsb(sy);
    if(rd(0x6c)!=288) { quarantine(-EIO); return -EIO; }
    if(fatal_signal_pending(current)) {
        failure=active; failure.error=-EINTR; phase=SESSION_FAILED; return -EINTR;
    }
    phase=RUNNING; ran=true; writel(1,csr[0]); dsb(sy);
    r->config_ns=ktime_get_ns()-t; active.run.config_ns=r->config_ns;
    active.stage=C64_WAIT; t=ktime_get_ns(); deadline=t+(u64)r->timeout_ms*1000000;
    for(;;) {
        status=rd(4);
        if(status&0x1c) { quarantine(-EIO); return -EIO; }
        if(fatal_signal_pending(current)) { quarantine(-EINTR); return -EINTR; }
        if((status&3)==2) break;
        if(ktime_get_ns()>=deadline) { quarantine(-ETIMEDOUT); return -ETIMEDOUT; }
        cpu_relax();
    }
    r->wait_ns=ktime_get_ns()-t; active.run.wait_ns=r->wait_ns;
    active.stage=C64_RESULT; t=ktime_get_ns();
    if(!collect_and_check(r,0) || !safe()) { quarantine(-EIO); return -EIO; }
    maintain(C64_Y_OFF,C64_Y_ALLOC,true);
    for(i=0;i<32000;i++) if((((u32 *)(payload+C64_Y_OFF))[i]&0x7f800000)==0x7f800000) {
        quarantine(-EIO); return -EIO;
    }
    for(i=32000;i<C64_Y_ALLOC/4;i++) if(((u32 *)(payload+C64_Y_OFF))[i]!=0xffffffff) {
        quarantine(-EIO); return -EIO;
    }
    if(!guards_ok(true)) { quarantine(-EIO); return -EIO; }
    if(copy_to_user(u64_to_user_ptr(r->y_user),payload+C64_Y_OFF,C64_Y_BYTES)) {
        quarantine(-EFAULT); return -EFAULT;
    }
    r->output_ns=ktime_get_ns()-t; r->wall_ns=ktime_get_ns()-begin;
    last_sequence=(u32)r->sequence; active.run=*r; phase=PUBLISHED;
    return 0;
}
#include "ctrl_lease.inc"

static int retire(void)
{
    struct c64_run check;
    bool prepared_abort=phase==SESSION_FAILED && failure.stage==C64_PRESTART;
    if(phase==CLAIMED) return -EBUSY;
    if(phase==RETIRED) return 0;
    if(phase==QUARANTINED || phase==RUNNING) return -EIO;
    begin_diag(C64_RETIRING,last_sequence);
    if(!safe()) return -EIO;
    if(ran) {
        memset(&check,0,sizeof(check)); check.sequence=last_sequence;
        if(!collect_and_check(&check,prepared_abort ? 288 : 0)) { quarantine(-EIO); return -EIO; }
    } else if(rd(0x38)!=last_sequence) { quarantine(-EIO); return -EIO; }
    if(!guards_ok(phase==PUBLISHED)) { quarantine(-EIO); return -EIO; }
    if(payload) {
        maintain(0,C64_MAP_BYTES,false);
        if(!safe()) return -EIO;
        memunmap(payload); payload=NULL;
    }
    if(reserved) { release_mem_region(C64_BASE,C64_RESERVE); reserved=false; }
    phase=RETIRED;
    return 0;
}
static int c64_open(struct inode *inode,struct file *file)
{
    int ret=0;
    if(!capable(CAP_SYS_RAWIO)) return -EPERM;
    mutex_lock(&gate);
    if(opened || phase==QUARANTINED) { ret=-EBUSY; goto out; }
    if(region_intersects(C64_BASE,C64_RESERVE,IORESOURCE_SYSTEM_RAM,IORES_DESC_NONE)!=REGION_DISJOINT ||
       !request_mem_region(C64_BASE,C64_RESERVE,"cls_classifier64")) { ret=-EBUSY; goto out; }
    reserved=true;
    if(!identity() || !idle()) {
        release_mem_region(C64_BASE,C64_RESERVE); reserved=false; ret=-ENODEV; goto out;
    }
    phase=NEW; opened=true; ran=false;owner_tgid=task_tgid_nr(current);
    last_generation=0;published_tag=0; written=0; read_back=0;
    last_sequence=rd(0x38); memset(&failure,0,sizeof(failure));memset(&ctrl_failure,0,sizeof(ctrl_failure));
    begin_diag(C64_OPEN,last_sequence); ret=nonseekable_open(inode,file);
out:
    mutex_unlock(&gate); return ret;
}
static int c64_release(struct inode *inode,struct file *file)
{
    mutex_lock(&gate);
    if(phase==CLAIMED) quarantine(-EOWNERDEAD);
    if(phase!=QUARANTINED) retire();
    opened=false;
    mutex_unlock(&gate); return 0;
}
static ssize_t c64_write(struct file *file,const char __user *buf,size_t bytes,loff_t *pos)
{
    ssize_t ret;
    mutex_lock(&gate);
    if(phase!=PREPARING) { ret=-EBUSY; goto out; }
    begin_diag(C64_WRITE,last_sequence);
    if(!bytes || bytes%4 || bytes>C64_W_BYTES-written) { ret=-EINVAL; goto out; }
    read_back=0;
    if(!user_range((u64)(unsigned long)buf,bytes)) { ret=-EFAULT; goto out; }
    if(copy_from_user(payload+W_OFF+written,buf,bytes)) { ret=copy_failed(); goto out; }
    written+=bytes; ret=bytes;
out:
    if(phase==PREPARING) active.error=ret<0 ? ret : 0;
    mutex_unlock(&gate); return ret;
}
static ssize_t c64_read(struct file *file,char __user *buf,size_t bytes,loff_t *pos)
{
    ssize_t ret;
    mutex_lock(&gate);
    if(phase!=PREPARING || written!=C64_W_BYTES) { ret=-EBUSY; goto out; }
    begin_diag(C64_READ,last_sequence);
    if(!bytes || bytes%4 || bytes>C64_W_BYTES-read_back) { ret=-EINVAL; goto out; }
    if(!user_range((u64)(unsigned long)buf,bytes)) { ret=-EFAULT; goto out; }
    if(copy_to_user(buf,payload+W_OFF+read_back,bytes)) { ret=copy_failed(); goto out; }
    read_back+=bytes; ret=bytes;
out:
    if(phase==PREPARING) active.error=ret<0 ? ret : 0;
    mutex_unlock(&gate); return ret;
}
static long c64_ioctl(struct file *file,unsigned int cmd,unsigned long arg)
{
    struct c64_config c;
    struct c64_run r;
    struct c64_diag d;
    struct c64_claim claim;
    unsigned long wi;
    int ret=0;
    mutex_lock(&gate);
    if(cmd==C64_CTRL_DIAG) {
        if(!user_range(arg,sizeof(ctrl_failure))) { ret=-EFAULT;goto out; }
        ret=copy_to_user((void __user *)arg,&ctrl_failure,sizeof(ctrl_failure)) ? -EFAULT : 0;
        goto out;
    }
    if(cmd==C64_DIAG) {
        if(!user_range(arg,sizeof(d))) { ret=-EFAULT; goto out; }
        d=(phase==QUARANTINED || phase==SESSION_FAILED) ? failure : active;
        ret=copy_to_user((void __user *)arg,&d,sizeof(d)) ? copy_failed() : 0; goto out;
    }
    if(cmd!=C64_CONFIGURE && cmd!=C64_PUBLISH_WEIGHTS && cmd!=C64_RUN && cmd!=C64_RETIRE_WEIGHTS &&
       cmd!=C64_CLAIM && cmd!=C64_RECONCILE) {
        ret=-ENOTTY; goto out;
    }
    if(phase==QUARANTINED) { ret=-EIO; goto out; }
    if(phase==SESSION_FAILED && cmd!=C64_RETIRE_WEIGHTS) { ret=-EIO; goto out; }
    if(phase==CLAIMED && cmd!=C64_RECONCILE) { ret=-EBUSY;goto out; }
    if(phase!=CLAIMED) begin_diag(cmd==C64_CONFIGURE ? C64_CONFIG : cmd==C64_PUBLISH_WEIGHTS ? C64_PUBLISH :
               cmd==C64_RUN ? C64_INPUT : C64_RETIRING,
               cmd==C64_RUN ? (u64)last_sequence+1 : last_sequence);
    switch(cmd) {
    case C64_CLAIM:
    case C64_RECONCILE:
        if(!user_range(arg,sizeof(claim))) { ret=-EFAULT;break; }
        if(copy_from_user(&claim,(void __user *)arg,sizeof(claim))) { ret=-EFAULT;break; }
        ret=cmd==C64_CLAIM ? claim_request(&claim) : reconcile_request(&claim);
        if(!ret && copy_to_user((void __user *)arg,&claim,sizeof(claim))) {
            quarantine(-EFAULT);ret=-EFAULT;
        }
        break;
    case C64_CONFIGURE:
        if(!user_range(arg,sizeof(c))) { ret=-EFAULT; break; }
        if(copy_from_user(&c,(void __user *)arg,sizeof(c))) { ret=copy_failed(); break; }
        if(phase!=NEW) { ret=-EBUSY; break; }
        if(c.version!=C64_ABI || c.w_bytes!=C64_W_BYTES || c.reserved0 || c.reserved1 ||
           c.reserved[0] || c.reserved[1]) { ret=-EINVAL; break; }
        if(!safe()) { ret=-EIO; break; }
        payload=memremap(C64_BASE,C64_MAP_BYTES,MEMREMAP_WB);
        if(!payload) { ret=-ENOMEM; break; }
        memset(payload,0xa5,4096); memset(payload+W_OFF+C64_W_BYTES,0xa5,4096);
        memset(payload+C64_Y_OFF+C64_Y_ALLOC,0xa5,4096);
        written=0; read_back=0; phase=PREPARING; break;
    case C64_PUBLISH_WEIGHTS:
        if(arg) { ret=-EINVAL; break; }
        if(phase!=PREPARING || written!=C64_W_BYTES || read_back!=C64_W_BYTES) { ret=-EINVAL; break; }
        ret=exponents(payload+W_OFF,C64_W_BYTES/4,&w_min,&w_max); if(ret) break;
        if(!guards_ok(false) || !safe()) { quarantine(-EIO); ret=-EIO; break; }
        maintain(0,C64_MAP_BYTES,false);
        if(!safe()) { ret=-EIO; break; }
        published_tag=2166136261U;
        for(wi=0;wi<C64_W_BYTES/4;wi++) published_tag=(published_tag^((u32 *)(payload+W_OFF))[wi])*16777619U;
        if(!published_tag) published_tag=1;
        phase=PUBLISHED; break;
    case C64_RUN:
        if(!user_range(arg,sizeof(r))) { ret=-EFAULT; break; }
        if(copy_from_user(&r,(void __user *)arg,sizeof(r))) { ret=copy_failed(); break; }
        ret=run_command(&r,arg);
        if(!ret && copy_to_user((void __user *)arg,&r,sizeof(r))) {
            quarantine(-EFAULT); ret=-EFAULT;
        }
        break;
    case C64_RETIRE_WEIGHTS:
        if(arg) { ret=-EINVAL; break; }
        ret=retire(); break;
    }
out:
    if(cmd!=C64_DIAG && cmd!=C64_CTRL_DIAG && phase!=QUARANTINED && phase!=CLAIMED) active.error=ret;
    mutex_unlock(&gate); return ret;
}
static const struct file_operations operations={
    .owner=THIS_MODULE,.open=c64_open,.release=c64_release,
    .read=c64_read,.write=c64_write,.unlocked_ioctl=c64_ioctl,
};
static struct miscdevice device={
    .minor=MISC_DYNAMIC_MINOR,.name="cls_classifier64",.fops=&operations,.mode=0600,
};
static int __init c64_init(void)
{
    unsigned int i;
    int ret;
    u64 ctr;
    if(!(expected_build[0]|expected_build[1]|expected_build[2]|expected_build[3])) return -ENODEV;
    if(!IS_ENABLED(CONFIG_ARM64) || PAGE_SIZE!=4096 || lpa2_is_enabled() ||
       !of_machine_is_compatible("intel,socfpga-agilex5")) return -ENODEV;
    ctr=read_sanitised_ftr_reg(SYS_CTR_EL0); granule=4UL<<((ctr>>16)&15);
    if(granule>4096 || 4096%granule) return -ENODEV;
    for(i=0;i<4;i++) {
        csr[i]=ioremap(addresses[i],4096);
        if(!csr[i]) { ret=-ENOMEM; goto fail; }
    }
    if(!identity() || !idle()) { ret=-ENODEV; goto fail; }
    ret=misc_register(&device);
    if(!ret) { pr_info("cls_classifier64: granule=%lu strict 32000x288\n",granule); return 0; }
fail:
    for(i=0;i<4;i++) if(csr[i]) iounmap(csr[i]);
    return ret;
}
static void __exit c64_exit(void)
{
    unsigned int i;
    misc_deregister(&device);
    for(i=0;i<4;i++) iounmap(csr[i]);
}
module_init(c64_init); module_exit(c64_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("CLS1-R3 full strict classifier with immutable WB weights");
