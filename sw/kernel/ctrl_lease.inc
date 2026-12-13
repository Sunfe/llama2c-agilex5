/* Included in the sole WB-owner module, under the original ioctl mutex. */
static struct c64_claim lease;
static u64 last_generation;
static u32 published_tag;
static pid_t owner_tgid;
static_assert(sizeof(struct c64_claim)==96);
static_assert(offsetof(struct c64_claim,generation)==16);
static_assert(offsetof(struct c64_claim,claim_ns)==48);

static u32 ctrl_rd(unsigned off) { return readl(csr[1]+off); }
static bool ctrl_word(unsigned off,u32 value)
{
    writel(value,csr[1]+off); dsb(sy); return ctrl_rd(off)==value;
}
static bool lease_idle(void)
{
    return identity() && ctrl_rd(0x900)==0x43545231 && ctrl_rd(0x904)==1 &&
        ctrl_rd(0x954)==0 && !(rd(4)&0xe9) && rd(0x94)==0 &&
        !(readl(csr[2]+4)&1) && !(readl(csr[3]+4)&1);
}
static bool claim_reserved(const struct c64_claim *c)
{
    return c->reserved0 || c->reserved1 || c->reserved[0] || c->reserved[1];
}
static int claim_request(struct c64_claim *c)
{
    u64 begin;
    unsigned i;
    const unsigned off[]={0x910,0x93c,0x940,0x944,0x948,0x94c,0x950};
    u32 values[7];
    if(phase!=PUBLISHED || task_tgid_nr(current)!=owner_tgid) return -EBUSY;
    if(c->version!=C64_ABI || c->bytes!=sizeof(*c) || !c->request_id ||
       !c->max_forwards || c->max_forwards>256 || c->generation<=last_generation ||
       c->generation>0xffffffffULL || claim_reserved(c) || c->model_tag ||
       c->base_sequence || c->w_min || c->w_max || c->allzero_w || c->claim_ns ||
       c->reconcile_ns || c->forwards || c->samples || c->flags) return -EINVAL;
    if(last_sequence>0xffffffffU-c->max_forwards) return -EOVERFLOW;
    if(c->request_id<=ctrl_rd(0x910)) return -ESTALE;
    begin_diag(C64_PRESTART,last_sequence);begin=ktime_get_ns();
    if(!safe() || !lease_idle() || rd(0x90) || ctrl_rd(0x930) ||
       rd(0x38)!=last_sequence || !guards_ok(true)) { quarantine(-EIO);return -EIO; }
    // First ownership-affecting operation. No later failure rolls back leases.
    phase=CLAIMED;
    memset(payload+C64_Y_OFF,0xff,C64_Y_ALLOC);
    maintain(C64_Y_OFF,C64_Y_ALLOC,false);
    maintain(0,4096,false);maintain(W_OFF+C64_W_BYTES,4096,false);
    maintain(C64_Y_OFF+C64_Y_ALLOC,4096,false);
    values[0]=c->request_id;values[1]=last_sequence;values[2]=(u32)w_min;
    values[3]=(u32)w_max;values[4]=published_tag;values[5]=c->max_forwards;
    values[6]=(u32)c->generation;
    for(i=0;i<7;i++) if(!ctrl_word(off[i],values[i])) { quarantine(-EIO);return -EIO; }
    if(!config_word(0x90,c->request_id) || !ctrl_word(0x930,c->request_id)) {
        quarantine(-EIO);return -EIO;
    }
    c->model_tag=published_tag;c->base_sequence=last_sequence;
    c->w_min=w_min;c->w_max=w_max;c->allzero_w=w_min>w_max;
    c->claim_ns=ktime_get_ns()-begin;
    lease=*c;last_generation=c->generation;
    return 0;
}
static int reconcile_request(struct c64_claim *c)
{
    u64 begin=ktime_get_ns();
    u32 status, count, expected;
    unsigned i;
    struct c64_run check;
    if(phase!=CLAIMED || task_tgid_nr(current)!=owner_tgid) return -EBUSY;
    if(c->version!=C64_ABI || c->bytes!=sizeof(*c) || c->request_id!=lease.request_id ||
       c->generation!=lease.generation || c->max_forwards!=lease.max_forwards ||
       c->model_tag!=lease.model_tag || c->base_sequence!=lease.base_sequence ||
       c->w_min!=lease.w_min || c->w_max!=lease.w_max || c->allzero_w!=lease.allzero_w ||
       c->claim_ns!=lease.claim_ns || c->reconcile_ns || c->forwards || c->samples ||
       c->flags || claim_reserved(c)) return -ESTALE;
    status=ctrl_rd(0x90c);count=ctrl_rd(0x938);
    if(status&0x19) return -EBUSY; // Running or unconsumed slot: ownership stays put.
    if(!lease_idle() || ctrl_rd(0x930)!=lease.request_id || rd(0x90)!=lease.request_id ||
       count>lease.max_forwards || ctrl_rd(0x934)!=count ||
       lease.base_sequence>0xffffffffU-count) { quarantine(-EIO);return -EIO; }
    expected=lease.base_sequence+count;
    if(count) {
        if((status&0x67)!=0x22 || ctrl_rd(0x928) || ctrl_rd(0x914)!=count) {
            quarantine(-EIO);return -EIO;
        }
        memset(&check,0,sizeof(check));check.sequence=expected;
        if(!collect_and_check(&check,0)) { quarantine(-EIO);return -EIO; }
    } else {
        // Explicit no-START or preflight REJECT only. Never validate stale Y.
        if((status!=0x20 && status!=0x64) || ctrl_rd(0x914) || ctrl_rd(0x958) ||
           rd(0x38)!=expected || (ran && rd(0x3c)!=expected)) {
            quarantine(-EIO);return -EIO;
        }
    }
    maintain(C64_Y_OFF,C64_Y_ALLOC,true);
    if(count) {
        for(i=0;i<32000;i++) if((((u32 *)(payload+C64_Y_OFF))[i]&0x7f800000)==0x7f800000) {
            quarantine(-EIO);return -EIO;
        }
        for(i=32000;i<C64_Y_ALLOC/4;i++) if(((u32 *)(payload+C64_Y_OFF))[i]!=0xffffffff) {
            quarantine(-EIO);return -EIO;
        }
    }
    if(!guards_ok(true) || !lease_idle()) { quarantine(-EIO);return -EIO; }
    // Control has no in-flight CSR transaction (including its CDC response),
    // no DMA, and no output credit. Only this boundary permits WB consumption.
    writel(lease.request_id,csr[1]+0x95c);dsb(sy);
    {
        u64 deadline=ktime_get_ns()+1000000000ULL;
        while(ctrl_rd(0x95c)!=1) {
            if(ktime_get_ns()>=deadline || (ctrl_rd(0x90c)&4 && !(status&0x40))) {
                quarantine(-EIO);return -EIO;
            }
            cpu_relax();
        }
    }
    if(!lease_idle() || !ctrl_word(0x930,0) || !config_word(0x90,0) || !safe()) {
        quarantine(-EIO);return -EIO;
    }
    last_sequence=expected;ran=ran || count!=0;phase=PUBLISHED;
    c->forwards=count;c->samples=ctrl_rd(0x958);
    c->flags=(status&0x40) ? C64_CLAIM_REJECTED : 0;
    c->reconcile_ns=ktime_get_ns()-begin;
    return 0;
}
