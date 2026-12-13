"""Appended to the immutable sampler assembler namespace; never host loaded.

The two-deep CALL stack and SAMPLE return PC are hardware protected. Registers
20..29 carry request state; helpers use 6..19. No numerical operation is elided.
"""
def append_ctrl1():
    OPS.update({n:i for i,n in enumerate('CFGW GEMV XREAD CSRR CSRW SAMPLE RESULT MARK PUBLISH INFO REJECT CALL RET BCOPY BFILL BCHECK'.split(),26)})
    while len(code)<512: emit('FAIL',imm=255)
    def call(n): emit('CALL',imm=n)
    def ret(): emit('RET')
    def cfg(off,v=None,r=None):
        if r is None: li(19,v);r=19
        emit('CFGW',a=r,imm=off)
    def info(d,off): emit('INFO',d,imm=off)
    def eqimm(r,v,fail='c_bad_count'):
        li(18,v);br('BNE',r,18,fail)
    def checkcsr(off,v): info(17,off);eqimm(17,v)
    def block_shape(address,words): return address%16==0 and 0<words<=65532 and words%4==0
    def fill(lo,hi,value):
        li(6,lo);li(7,hi);li(8,value)
        if hi%4==0 and block_shape(lo,(hi-lo)//4): emit('BFILL',a=6,b=8,imm=(hi-lo)//4)
        else: call('c_fill')
    def copy(src,dst,count):
        li(6,src);li(7,dst);li(8,count)
        if block_shape(src,count) and dst%16==0 and (src==dst or src+count*4<=dst or dst+count*4<=src):
            emit('BCOPY',a=6,b=7,imm=count)
        else: call('c_copy')
    def check(lo,hi,value=0xa5a5a5a5):
        li(6,lo);li(7,hi);li(8,value)
        if hi%4==0 and block_shape(lo,(hi-lo)//4): emit('BCHECK',a=6,b=8,imm=(hi-lo)//4)
        else: call('c_check')
    def pattern(addr,slot,after):
        li(6,addr);li(8,0x13579bdf^(slot<<24)^(0xffff0000 if after else 0))
        if block_shape(addr,16): emit('BCHECK',a=6,b=8,imm=(1<<16)|16)
        else: call('c_pattern')
    def count(index): ld(16,5,index*4);add(16,16,1);st(5,16,index*4)
    def stage(n): li(19,n);emit('MARK',a=19,imm=0)
    def wrequests(base,rows,cols,strict):
        result=0
        tile=4 if strict else 32
        for row in range(0,rows,tile):
            spans=([(base+((row+r)*cols+c)*4,min(cols-c,512)//4)
                    for c in range(0,cols,512) for r in range(min(tile,rows-row))]
                   if strict or cols>512 else [(base+row*cols*4,min(tile,rows-row)*cols//4)])
            for addr,remaining in spans:
                while remaining:
                    n=min(remaining,128,(4096-(addr&4095))//16)
                    result+=1;remaining-=n;addr+=16*n
        return result
    def matrix_profile(mode,rows,cols):
        slot={(288,288):1,(288,768):3,(1536,288):2}[(rows,cols)]
        offset=[0x40,0xf30c0,0x144140,0x2f41c0][slot]
        expected=[wrequests(0xba880080+l*0x3cc200+offset,rows,cols,mode==1) for l in range(6)]
        # Model geometry is immutable. Keep per-layer constants if page phases differ.
        li(12,expected[0])
        if len(set(expected))!=1:
            tag='c_wrequests_'+str(len(code))
            for l in range(1,6):
                li(18,l);br('BNE',21,18,tag+str(l));li(12,expected[l]);mark(tag+str(l))
        info(17,0x148);br('BNE',17,12,'c_bad_count')
        for i,v in [(0,cols//4),(1,cols//4),(3,rows*cols//4),
                    (4,rows//(4 if mode==1 else 32)),(5,rows//4),
                    (6,rows//(4 if mode==1 else 32))]:checkcsr(0x140+i*4,v)
        info(16,0x854)
        if mode==1: eqimm(16,0)
        else:
            li(18,rows*cols*2);br('BLTU',18,16,'c_bad_count')
            li(18,1);emit('AND',17,16,18);br('BNE',17,0,'c_bad_count')
        emit('SHR',16,16,imm=1);li(18,rows*cols);add(16,16,18)
        for i in (7,8):info(17,0x140+i*4);br('BNE',17,16,'c_bad_count')
        # Preserve old W wait decomposition and prefetch accounting hard checks.
        li(6,0xcc);li(7,0xe0);li(8,rows*cols//4);call('c_sum_info')
        info(10,0xb4);br('BNE',8,10,'c_bad_count')
        info(17,0xd8);br('BNE',17,12,'c_bad_count')
        overlap=mode==0 and cols<=512
        prefetch=rows//32-1 if overlap else 0
        checkcsr(0xb0,int(overlap));checkcsr(0xc4,prefetch);checkcsr(0xc8,prefetch)
        info(11,0xb8);info(12,0xbc);info(13,0xc0)
        br('BLTU',10,12,'c_bad_count');br('BLTU',11,12,'c_bad_count')
        info(17,0x114);br('BNE',13,17,'c_bad_count')
        sub(10,10,12);mov(14,10);add(10,10,11);br('BLTU',10,14,'c_bad_count')
        info(17,0x20);br('BLTU',17,10,'c_bad_count')
        if prefetch: br('BEQ',12,0,'c_bad_count')
        else:
            br('BNE',12,0,'c_bad_count');eqimm(13,(rows//4)*((cols+511)//512) if mode==1 else 0)
    def command(mode,rows,cols,w=None,wr=None,x=0xbff00000,xr=None,rms=0,rtype=0,att=False):
        if mode!=4: copy(0xbff00000,0xba408040,cols)
        if mode==3:
            li(6,0xbff00000);li(7,256);li(10,0);li(11,0xc2b17218)
            mark('c_swg_saturation');ld(9,6);finite(9);br('BLTU',9,11,'c_swg_not_saturated');add(10,10,1)
            mark('c_swg_not_saturated');add(6,6,2);sub(7,7,1);br('BNE',7,0,'c_swg_saturation');st(4,10,140)
        cfg(0,4)
        for off,val in [(0x840,mode),(0x800,rms),(0x808,rtype),(0x604,int(att)),
                        (0x644,int(att)),(0x684,int(att)),(12,0),(20,0),(28,0),
                        (24,0xbff10000),(44,rows),(48,cols)]: cfg(off,val)
        cfg(0x804,r=21 if rms and rtype!=2 else 0)
        cfg(0x648,r=21 if att else 0);cfg(0x608,r=20 if att else 0)
        if wr is not None: ld(wr,4,128)
        cfg(8,w,r=wr);cfg(16,x,r=xr)
        emit('GEMV')
        checkcsr(4,2);info(17,0x20);br('BEQ',17,0,'c_bad_count')
        li(18,0xffffffff);br('BEQ',17,18,'c_bad_count')
        if mode==0 and rtype!=2:
            profile_slot={(864,288):0,(288,288):1,(1536,288):2,(288,768):3}[(rows,cols)]
            profile_base=128+profile_slot*16
            for counter,offset in [(0x854,0),(0x858,4)]:
                info(16,counter);ld(17,5,profile_base+offset);add(17,17,16);st(5,17,profile_base+offset)
            info(16,0x138);ld(17,5,profile_base+8);add(17,17,16);st(5,17,profile_base+8)
            li(18,0);carry_done='c_replay_carry_'+str(len(code));br('BGEU',17,16,carry_done)
            li(18,1);mark(carry_done);ld(16,5,profile_base+12);add(16,16,18);st(5,16,profile_base+12)
        if rms:
            checkcsr(0x80c,2);checkcsr(0x82c,0);checkcsr(0x838,1155)
            info(17,0x828);br('BEQ',17,0,'c_bad_count');li(18,0xffffffff);br('BEQ',17,18,'c_bad_count')
        # Final RMS exits ST_RMS without matrix-feed progress: current_col
        # retains the zero established at START. Other modes retire at their
        # last consumed column. Keep an exact mode-specific check for both.
        checkcsr(0x40,0 if rtype==2 else cols-1 if mode not in (2,3) else cols//2-1)
        if mode==4: info(17,0x3c);br('BNE',17,22,'c_bad_count')
        else: checkcsr(0x3c,0 if mode in (2,3) or rtype==2 else rows-4)
        if not att:
            checkcsr(0x84,0);li(6,0x100);li(7,0x140);li(8,0);call('c_sum_info')
            info(17,0x20);br('BNE',8,17,'c_bad_count')
        if mode in (0,1) and not att and rtype!=2:matrix_profile(mode,rows,cols)
        if mode==1:checkcsr(0x848,rows*cols*2)
        if mode==2:checkcsr(0x848,288)
        if mode in (2,4) or rtype==2:
            for i in range(9):checkcsr(0x140+4*i,cols//4 if i<2 else 288 if mode==2 and i==8 else 0)
        if mode==3:
            for i in range(8):checkcsr(0x140+4*i,128 if i<2 else 512 if i==7 else 0)
            ld(10,4,140);li(11,256);sub(10,11,10);info(17,0x160);br('BNE',17,10,'c_bad_count')
            li(11,512);add(10,10,11);info(17,0x848);br('BNE',17,10,'c_bad_count')
            checkcsr(0x84c,256)
        if att:
            info(17,0x850);add(18,20,1);br('BNE',17,18,'c_bad_count')
            info(17,0x700);br('BEQ',17,0,'c_bad_count');li(18,0xffffffff);br('BEQ',17,18,'c_bad_count')
            call('c_att_profile')
        # True-length tail checks, including the complete Y for XRAM-only ops.
        check(0xbff00000+cols*4 if mode!=4 else 0xbff00000,0xbff00c00,0xffffffff)
        outwords=288 if att else rows if mode in (0,1) and rtype!=2 else 0
        check(0xbff10000+outwords*4,0xbff11800,0xffffffff)
        call('c_xy_guards')
        if mode!=4:
            li(6,0xbff00000);li(7,0xba408040);li(8,cols)
            if block_shape(0xbff00000,cols): emit('BCHECK',a=6,b=7,imm=(2<<16)|cols)
            else: call('c_equal')
        call('c_staging_guards')
    def xcopy(dst,n=288): li(6,dst);li(8,n);call('c_xcopy')
    def weightguard(off,words):
        ld(6,27,off);li(7,64);sub(6,6,7);li(8,0x13579bdf^(7<<24));emit('BCHECK',a=6,b=8,imm=(1<<16)|16)
        ld(6,27,off);li(7,words*4);add(6,6,7);li(8,0x13579bdf^(7<<24)^0xffff0000);emit('BCHECK',a=6,b=8,imm=(1<<16)|16)

    mark('ctrl_entry')
    li(1,1);li(2,4);li(3,0xba400080);li(4,0xba401040);li(5,0xba401840)
    # Validate the whole request and all tokens before RNG/KV/numerical mutation.
    for idx,value in {0:0x43545231,1:1,2:512,13:6,14:288,15:768,16:6,17:6,18:32000,19:256,
                      20:0xba400440,21:0xba400840,22:0xba410040,23:0xba430040,24:0xba401840}.items():
        ld(17,3,idx*4);eqimm(17,value,'c_reject')
    for idx,off in [(3,0x910),(12,0x948),(25,0x93c),(26,0x940),(27,0x944),(28,0x930)]:
        ld(17,3,idx*4);info(18,off);br('BNE',17,18,'c_reject')
    ld(29,3,12);ld(28,3,100)
    ld(17,3,116);li(18,128);ld(16,3,104);li(15,0)
    br('BNE',16,18,'c_nonzero_w');li(15,1)
    mark('c_nonzero_w');br('BNE',17,15,'c_reject')
    li(6,0xba4000f8);li(7,0xba400100);li(8,0);call('c_precheck')
    li(6,0xba400100);emit('BCHECK',a=6,b=8,imm=(1<<18)|96)
    ld(23,3,16);li(18,2);br('BGEU',23,18,'c_reject')
    ld(24,3,20);ld(25,3,24);ld(26,3,28)
    br('BEQ',24,0,'c_reject');br('BEQ',25,0,'c_reject')
    li(18,257);br('BGEU',24,18,'c_reject');br('BGEU',25,18,'c_reject')
    info(18,0x94c);br('BNE',25,18,'c_reject')
    br('BNE',23,0,'c_generate_shape');br('BNE',24,25,'c_reject')
    mark('c_generate_shape');li(18,0xffffffff);br('BEQ',26,18,'c_stop_ok')
    li(18,32000);br('BGEU',26,18,'c_reject')
    mark('c_stop_ok');ld(16,3,32);ld(17,3,36)
    li(18,0x7f800000);emit('AND',15,16,18);br('BEQ',15,18,'c_reject')
    emit('AND',15,17,18);br('BEQ',15,18,'c_reject')
    li(18,0x80000000);br('BGEU',16,18,'c_temperature_sign');jump('c_temperature_ok')
    mark('c_temperature_sign');br('BNE',16,18,'c_reject')
    mark('c_temperature_ok');li(6,0xba400840);mov(7,24);li(18,32000)
    mark('c_validate_tokens');ld(17,6);br('BGEU',17,18,'c_reject');add(6,6,2);sub(7,7,1);br('BNE',7,0,'c_validate_tokens')
    li(6,0xba400440);li(7,0xba880080);li(10,0)
    mark('c_validate_layers')
    for i,delta in enumerate([0x40,0xf30c0,0x144140,0x2f41c0]):
        li(18,delta);add(18,7,18);ld(17,6,i*4);br('BNE',17,18,'c_reject')
    ld(17,6,16);br('BNE',17,10,'c_reject')
    for i,value in [(5,288),(6,768),(7,0)]: ld(17,6,i*4);eqimm(17,value,'c_reject')
    li(18,32);add(6,6,18);li(18,0x3cc200);add(7,7,18);add(10,10,1);li(18,6);br('BLTU',10,18,'c_validate_layers')
    checkcsr(0x820,8191);checkcsr(0x618,256);call('c_staging_guards')
    fill(0xba401840,0xba401940,0);fill(0xba430040,0xba430140,0)
    for idx,off in [(8,0x884),(9,0x888),(10,0x88c),(11,0x890)]: ld(19,3,idx*4);cfg(off,r=19)
    cfg(0x688,1);li(20,0);li(21,0);ld(22,3,0) # overwritten by first token below
    li(6,0xba400840);ld(22,6)
    mark('c_token')
    emit('MARK',a=20,imm=1);stage(1);call('c_poison_xy')
    pattern(0xbc000000,9,0);pattern(0xbe328040,9,1)
    command(4,4,288,w=0xbc000040,xr=22)
    pattern(0xbc000000,9,0);pattern(0xbe328040,9,1)
    count(0);xcopy(0xba402040);li(21,0);li(27,0xba400440)
    mark('c_layer')
    emit('SHL',19,21,imm=8);emit('OR',19,19,20);emit('MARK',a=19,imm=1)
    stage(2);call('c_poison_xy');copy(0xba402040,0xbff00000,288)
    weightguard(0,864*288);ld(19,27);st(4,19,128)
    ld(19,4,128);command(0,864,288,wr=19,rms=1,att=True)
    weightguard(0,864*288)
    for idx in range(1,6): count(idx)
    # Preserve ATT output while poisoning the complete Y for strict Wo.
    copy(0xbff10000,0xba406040,288);call('c_poison_xy');copy(0xba406040,0xbff00000,288)
    stage(3);weightguard(4,288*288);ld(19,27,4);st(4,19,128)
    ld(19,4,128);command(0,288,288,wr=19);weightguard(4,288*288);count(6)
    copy(0xbff10000,0xba406040,288);call('c_poison_xy')
    copy(0xba402040,0xbff00000,288);copy(0xba406040,0xbff00480,288)
    stage(4);command(2,4,576,w=0xba400040);count(7);xcopy(0xba402040)
    stage(5);call('c_poison_xy');copy(0xba402040,0xbff00000,288)
    weightguard(8,1536*288);ld(19,27,8);st(4,19,128)
    ld(19,4,128);command(0,1536,288,wr=19,rms=1,rtype=1);weightguard(8,1536*288);count(8);count(9)
    copy(0xbff10000,0xba404040,1536)
    # Three exact 256-element SwiGLU chunks, joined into 768 words.
    li(30,0)
    mark('c_swg_chunk');st(4,30,132);stage(6);call('c_poison_xy')
    ld(30,4,132);li(6,0xba404040);emit('SHL',19,30,imm=10);add(6,6,19);li(7,0xbff00000);li(8,256);emit('BCOPY',a=6,b=7,imm=256)
    ld(30,4,132);li(6,0xba404c40);emit('SHL',19,30,imm=10);add(6,6,19);li(7,0xbff00400);li(8,256);emit('BCOPY',a=6,b=7,imm=256)
    command(3,4,512,w=0xba400040);count(10)
    ld(30,4,132);li(6,0xba406040);emit('SHL',19,30,imm=10);add(6,6,19);li(8,256);call('c_xcopy')
    ld(30,4,132);add(30,30,1);li(18,3);br('BLTU',30,18,'c_swg_chunk');count(11)
    stage(7);call('c_poison_xy');copy(0xba406040,0xbff00000,768)
    weightguard(12,288*768);ld(19,27,12);st(4,19,128)
    ld(19,4,128);command(0,288,768,wr=19);weightguard(12,288*768);count(12)
    copy(0xbff10000,0xba406040,288);call('c_poison_xy')
    copy(0xba402040,0xbff00000,288);copy(0xba406040,0xbff00480,288)
    stage(8);command(2,4,576,w=0xba400040);count(13);xcopy(0xba402040)
    add(21,21,1);li(18,32);add(27,27,18);li(18,6);br('BLTU',21,18,'c_layer')
    stage(9);call('c_poison_xy');copy(0xba402040,0xbff00000,288)
    command(0,4,288,w=0xba400040,rms=1,rtype=2);count(14);xcopy(0xba402040)
    # Classifier input domain is normal-or-zero; exponent sums retain R3 limits.
    li(6,0xba402040);li(7,288);li(10,255);li(11,0)
    mark('c_domain');ld(9,6);li(18,0x7fffffff);emit('AND',9,9,18);br('BEQ',9,0,'c_domain_next')
    emit('SHR',9,9,imm=23);br('BEQ',9,0,'c_bad_domain');li(18,255);br('BEQ',9,18,'c_bad_domain')
    br('BGEU',9,10,'c_domain_max');mov(10,9)
    mark('c_domain_max');br('BGEU',11,9,'c_domain_next');mov(11,9)
    mark('c_domain_next');add(6,6,2);sub(7,7,1);br('BNE',7,0,'c_domain')
    br('BEQ',11,0,'c_domain_ok');ld(17,3,116);br('BNE',17,0,'c_domain_ok')
    # Store biased positive exponent sums, avoiding signed comparisons.
    info(17,0x940);li(18,127);add(17,17,18);add(17,17,10);li(18,151);br('BLTU',17,18,'c_bad_domain')
    info(17,0x944);li(18,127);add(17,17,18);add(17,17,11);li(18,365);br('BGEU',17,18,'c_bad_domain')
    mark('c_domain_ok');stage(10)
    fill(0xba32a000,0xba34a000,0xffffffff);call('c_classifier_guards')
    for off,value in [(0,2),(8,0xb8001000),(12,0xba32a000),(0x88,0)]: li(19,value);emit('CSRW',a=19,imm=off)
    li(6,0xba402040);li(7,288)
    mark('c_upload_x');ld(19,6);emit('CSRW',a=19,imm=0x8c);add(6,6,2);sub(7,7,1);br('BNE',7,0,'c_upload_x')
    emit('CSRR',17,imm=0x6c);eqimm(17,288)
    add(28,28,1);li(19,1);emit('CSRW',a=19,imm=0)
    mark('c_classifier_wait');emit('CSRR',17,imm=4);li(18,0x1c);emit('AND',18,17,18);br('BNE',18,0,'c_bad_classifier')
    li(18,2);br('BNE',17,18,'c_classifier_wait')
    for off,value in [(0x38,None),(0x3c,None),(0x40,0),(0x48,9000),(0x4c,1152000),
                      (0x50,32000),(0x54,500),(0x58,4000),(0x5c,500),(0x64,0),(0x68,0),
                      (0x6c,0),(0x70,9216000),(0x74,9216000)]:
        emit('CSRR',17,imm=off)
        if value is None: br('BNE',17,28,'c_bad_classifier')
        else: eqimm(17,value,'c_bad_classifier')
    emit('CSRR',17,imm=0x44);li(18,1152000);br('BLTU',17,18,'c_bad_classifier')
    emit('CSRR',17,imm=0x60);br('BEQ',17,0,'c_bad_classifier');li(18,5);br('BGEU',17,18,'c_bad_classifier')
    for off in [4,0x38,0x3c]:
        emit('CSRR',17,imm=off)
        if off==4: eqimm(17,2,'c_bad_classifier')
        else: br('BNE',17,28,'c_bad_classifier')
    copy(0xba32a000,0xba410040,32000);check(0xba349400,0xba34a000,0xffffffff);call('c_classifier_guards')
    count(15);emit('MARK',imm=2)
    # r30 next token, r31 flags, context[34] reason. Metadata is written before valid.
    li(30,0xffffffff);li(31,0);st(4,0,136)
    add(17,20,1);br('BEQ',23,0,'c_replay_next');br('BLTU',17,24,'c_forced_next')
    copy(0xba410040,0xbf000040,32000)
    for reg in range(20,30): st(4,reg,reg*4)
    stage(11);emit('SAMPLE')
    li(4,0xba401040)
    for reg in range(20,30): ld(reg,4,reg*4)
    li(1,1);li(2,4);li(3,0xba400080);li(5,0xba401840)
    emit('RESULT',30,imm=0);li(31,3);count(16);jump('c_have_next')
    mark('c_forced_next');li(6,0xba400840);ptr(7,6,17,2);ld(30,7);li(31,1);jump('c_have_next')
    mark('c_replay_next');br('BGEU',17,24,'c_replay_end');li(6,0xba400840);ptr(7,6,17,2);ld(30,7);li(31,1);jump('c_length_check')
    mark('c_replay_end');li(19,3);st(4,19,136);li(31,4);jump('c_slot')
    mark('c_have_next');br('BNE',30,26,'c_length_check');li(19,1);st(4,19,136);li(19,4);emit('OR',31,31,19);jump('c_slot')
    mark('c_length_check');add(17,20,1);br('BLTU',17,25,'c_slot');li(19,2);st(4,19,136);li(19,4);emit('OR',31,31,19)
    mark('c_slot');stage(12);li(6,0xba430040)
    for off,value in [(0,0x43544f31),(4,1)]: li(19,value);st(6,19,off)
    st(6,29,8);add(19,20,1);st(6,19,12);st(6,20,16);st(6,22,20);st(6,30,24);st(6,31,28)
    ld(19,4,136);st(6,19,32)
    emit('RESULT',19,imm=6);st(6,19,36);emit('RESULT',19,imm=7);st(6,19,40)
    info(19,0x934);st(6,19,44);st(6,19,48);info(19,0x958);st(6,19,52);li(19,12);st(6,19,56)
    copy(0xba401840,0xba430080,17)
    pattern(0xbf9fffc0,8,0);pattern(0xbfd60000,8,1)
    call('c_staging_guards')
    emit('PUBLISH');ld(19,4,136);br('BNE',19,0,'c_done')
    mov(22,30);add(20,20,1);jump('c_token')
    mark('c_done');emit('HALT')

    # Helpers clobber 6..19 only. Maximum call depth is two.
    mark('c_fill');br('BGEU',6,7,'c_fill_done');st(6,8);add(6,6,2);jump('c_fill')
    mark('c_fill_done');ret()
    mark('c_copy');br('BEQ',8,0,'c_copy_done');ld(9,6);finite(9);st(7,9);add(6,6,2);add(7,7,2);sub(8,8,1);jump('c_copy')
    mark('c_copy_done');ret()
    # Counter and metadata words are not FP32: separate raw copy entry.
    mark('c_check');br('BGEU',6,7,'c_check_done');ld(9,6);br('BNE',9,8,'c_bad_guard');add(6,6,2);jump('c_check')
    mark('c_check_done');ret()
    mark('c_precheck');br('BGEU',6,7,'c_precheck_done');ld(9,6);br('BNE',9,8,'c_reject');add(6,6,2);jump('c_precheck')
    mark('c_precheck_done');ret()
    mark('c_poison_xy');fill(0xbff00000,0xbff00c00,0xffffffff);fill(0xbff10000,0xbff11800,0xffffffff);ret()
    mark('c_xcopy');li(7,0)
    mark('c_xcopy_loop');emit('XREAD',9,a=7);finite(9);st(6,9);add(6,6,2);add(7,7,1);br('BLTU',7,8,'c_xcopy_loop');ret()
    mark('c_xy_guards')
    for addr,slot,after in [(0xbfefffc0,5,0),(0xbff00c00,5,1),(0xbff0ffc0,6,0),(0xbff11800,6,1)]:pattern(addr,slot,after)
    ret()
    mark('c_pattern');li(7,16);li(10,0);li(11,0x9e3779b9)
    mark('c_pattern_loop');ld(9,6);emit('XOR',12,8,10);br('BNE',9,12,'c_bad_guard')
    add(10,10,11);add(6,6,2);sub(7,7,1);br('BNE',7,0,'c_pattern_loop');ret()
    mark('c_equal');ld(9,6);ld(10,7);br('BNE',9,10,'c_bad_guard')
    add(6,6,2);add(7,7,2);sub(8,8,1);br('BNE',8,0,'c_equal');ret()
    mark('c_classifier_guards')
    for lo,hi in [(0xb8000000,0xb8001000),(0xba329000,0xba32a000),(0xba34a000,0xba34b000)]:check(lo,hi)
    ret()
    mark('c_sum_info')
    emit('INFO',9,a=6,imm=0xffffffff);mov(11,8);add(8,8,9);br('BLTU',8,11,'c_bad_count')
    add(6,6,2);br('BLTU',6,7,'c_sum_info');ret()
    mark('c_att_profile');li(6,0x704);li(7,0x770);li(8,0);li(10,0)
    mark('c_att_sum');emit('INFO',9,a=6,imm=0xffffffff);mov(11,8);add(8,8,9)
    br('BGEU',8,11,'c_att_nocarry');add(10,10,1)
    mark('c_att_nocarry');add(6,6,2);br('BLTU',6,7,'c_att_sum')
    info(12,0x700);br('BNE',10,0,'c_att_positive');br('BGEU',8,12,'c_att_positive')
    sub(8,12,8);jump('c_att_delta')
    mark('c_att_positive');mov(11,8);sub(8,8,12);br('BGEU',11,12,'c_att_no_borrow');sub(10,10,1)
    mark('c_att_no_borrow');br('BNE',10,0,'c_bad_count')
    # delta*100 <= cycle*5 iff delta <= floor(cycle/20), exact unsigned division.
    mark('c_att_delta');li(13,32);li(14,0);li(15,0);li(18,20)
    mark('c_att_divide');emit('SHR',16,12,imm=31);emit('SHL',12,12,imm=1)
    emit('SHL',15,15,imm=1);emit('OR',15,15,16);emit('SHL',14,14,imm=1)
    br('BLTU',15,18,'c_att_divide_next');sub(15,15,18);emit('OR',14,14,1)
    mark('c_att_divide_next');sub(13,13,1);br('BNE',13,0,'c_att_divide')
    br('BLTU',14,8,'c_bad_count');ret()
    mark('c_staging_guards')
    for addr,size in [(0xba400080,512),(0xba400440,192),(0xba400840,1024),
                      (0xba401040,1024),(0xba401840,256),(0xba402040,1152),
                      (0xba404040,6144),(0xba406040,3072),(0xba408040,3072),
                      (0xba410040,128000),(0xba430040,256)]:
        check(addr-64,addr);check(addr+size,addr+size+64)
    ret()
    for label,err in [('c_reject',64),('c_bad_count',65),('c_bad_guard',66),('c_bad_domain',67),('c_bad_classifier',68)]:
        mark(label);emit('REJECT' if label=='c_reject' else 'FAIL',imm=err)

append_ctrl1()
