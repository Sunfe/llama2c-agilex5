"""Build the immutable SMP1 sampler program. No host-loadable instructions.

All floating operations are single FP32 requests to the existing precise service.
Scratch metadata retains normalization sum, next RNG and coin across sorting.
"""
from pathlib import Path

OPS = {n:i for i,n in enumerate('HALT LI ADD SUB AND OR XOR SHL SHR MULLO MULHI LD ST BEQ BNE BLTU BGEU BFGT FADD FMUL FDIV EXP CFG OUT FAIL FINITE'.split())}
OPS['ITERATE']=42
code=[]; labels={}; fix=[]; listing=[]
profile_tags=[]; profile_phase=0
def mark(n):
    assert n not in labels
    labels[n]=len(code)
def emit(op,d=0,a=0,b=0,imm=0):
    if isinstance(imm,str): fix.append((len(code),imm)); imm=0
    code.append((OPS[op]<<56)|(d<<51)|(a<<46)|(b<<41)|(imm&0xffffffff))
    listing.append((op,d,a,b,imm))
    profile_tags.append(profile_phase)
def li(d,v): emit('LI',d,imm=v)
def mov(d,a): emit('ADD',d,a)
def jump(label): emit('BEQ',imm=label)
def br(op,a,b,label): emit(op,a=a,b=b,imm=label)
def add(d,a,b): emit('ADD',d,a,b)
def sub(d,a,b): emit('SUB',d,a,b)
def ld(d,a,off=0): emit('LD',d,a,imm=off)
def st(a,b,off=0): emit('ST',a=a,b=b,imm=off)
def out(sel,a): emit('OUT',a=a,imm=sel)
def fp(op,d,a,b=0): emit(op,d,a,b)
def finite(a): emit('FINITE',a=a)
def ptr(d,base,index,shift):
    # The shifted index overwrites d before ADD consumes the preserved base.
    assert d != base, 'pointer destination must preserve the base register'
    emit('SHL',d,index,imm=shift); add(d,base,d)
def multiply(d,a,b,high,tag):
    # Only RNG calls this helper, before merge initializes r20..r31.
    # Exact unsigned 32x32 -> 64 shift/add; r20 low, r21 high accumulator.
    # r22/r23 shifted multiplicand, r24 multiplier, r25 count, r26/r27 temp.
    assert max(d,a,b)<20
    li(20,0);li(21,0);mov(22,a);li(23,0);mov(24,b);li(25,32)
    mark(tag+'_loop');emit('AND',26,24,1);br('BEQ',26,0,tag+'_shift')
    mov(27,20);add(20,20,22);add(21,21,23)
    br('BLTU',20,27,tag+'_carry');jump(tag+'_shift')
    mark(tag+'_carry');add(21,21,1)
    mark(tag+'_shift');emit('SHR',26,22,imm=31);emit('SHL',23,23,imm=1)
    emit('OR',23,23,26);emit('SHL',22,22,imm=1);emit('SHR',24,24,imm=1)
    sub(25,25,1);br('BNE',25,0,tag+'_loop');mov(d,21 if high else 20)

# Register initialization. All registers used are initialized before use.
# Initialize the complete inactive result bank, including greedy defaults.
# CFG reads the currently committed seed; only successful HALT swaps banks.
for selector in range(6): out(selector,0)
emit('CFG',10,imm=2);emit('CFG',11,imm=3);out(6,10);out(7,11)
li(1,1); li(2,32000); li(3,0xbf000040); li(4,0xbf020040)
li(5,0xbf040040); li(6,0xbf080040)
emit('CFG',7,imm=0); emit('CFG',8,imm=1)
finite(7); finite(8)
li(19,0x7fffffff); emit('AND',10,7,19)
br('BEQ',10,0,'greedy')
li(19,0x80000000); emit('AND',10,7,19); br('BNE',10,0,'badparam')
# Divide first, find max of scaled logits, preserve strict comparison ordering.
profile_phase=1
emit('ITERATE',12,7,imm=0)
# exp in token order, then serial sum. -Inf subtraction maps to exp(-Inf)=0.
profile_phase=2
li(19,0x80000000); emit('XOR',12,12,19)
emit('ITERATE',13,12,imm=1); finite(13)
br('BEQ',13,0,'badmath'); li(19,0xbf0c0040); st(19,13,0)
profile_phase=3
emit('ITERATE',a=13,imm=2)
# xorshift64*, low half r10, high half r11. State commit is atomic at HALT.
profile_phase=0
emit('CFG',10,imm=2); emit('CFG',11,imm=3)
emit('SHR',12,10,imm=12); emit('SHL',13,11,imm=20); emit('OR',12,12,13)
emit('SHR',13,11,imm=12); emit('XOR',10,10,12); emit('XOR',11,11,13)
emit('SHL',12,11,imm=25); emit('SHR',13,10,imm=7); emit('OR',12,12,13)
emit('SHL',13,10,imm=25); emit('XOR',11,11,12); emit('XOR',10,10,13)
emit('SHR',12,10,imm=27); emit('SHL',13,11,imm=5); emit('OR',12,12,13)
emit('SHR',13,11,imm=27); emit('XOR',10,10,12); emit('XOR',11,11,13)
li(19,0xbf0c0040); st(19,10,4); st(19,11,8)
out(6,10); out(7,11)
li(12,0x4f6cdd1d); li(13,0x2545f491)
multiply(14,10,12,True,'rng_mulhi');multiply(15,11,12,False,'rng_mullo1');add(14,14,15)
multiply(15,10,13,False,'rng_mullo2');add(14,14,15);emit('SHR',16,14,imm=8)
# uint24 / 2^24 is exact. Normalize integer using shifts, no conversion rounding.
br('BEQ',16,0,'coinready'); li(17,126); li(18,0x00800000)
mark('coinshift'); br('BGEU',16,18,'coinpack'); emit('SHL',16,16,imm=1)
sub(17,17,1); jump('coinshift')
mark('coinpack'); sub(16,16,18); emit('SHL',17,17,imm=23); emit('OR',16,16,17)
mark('coinready'); out(3,16); st(19,16,12)
# Full multinomial for top_p <=0 or >=1 (including signed zero).
br('BFGT',8,0,'positivep'); jump('multinomial')
mark('positivep'); li(17,0x3f800000); br('BFGT',17,8,'topp'); jump('multinomial')
profile_phase=6
mark('multinomial'); li(9,0); li(13,0); out(1,2); out(2,2); out(5,0)
mark('multiscan'); ptr(10,4,9,2); ld(11,10); fp('FADD',13,13,11)
br('BFGT',13,16,'multidone'); add(9,9,1); br('BLTU',9,2,'multiscan'); sub(9,2,1)
mark('multidone'); out(4,13); out(0,9); emit('HALT')
# Candidate filtering: (1 - p) / FP32(31999).
profile_phase=4
mark('topp'); li(18,0x80000000); emit('XOR',18,8,18)
fp('FADD',14,17,18); li(18,0x46f9fe00); fp('FDIV',14,14,18)
li(19,0xbf0c0040); st(19,14,20)
emit('ITERATE',15,14,imm=3)
br('BEQ',15,0,'empty'); out(1,15)
# Stable bottom-up merge: inputs A/B alternate, tuples {prob,token}.
profile_phase=5
li(20,1)
mark('mergepass'); br('BGEU',20,15,'sorted'); li(21,0)
mark('segment'); add(22,21,20); br('BLTU',22,15,'midok'); mov(22,15)
mark('midok'); add(23,22,20); br('BLTU',23,15,'endok'); mov(23,15)
mark('endok'); mov(24,21); mov(25,22); mov(26,21)
mark('merge'); br('BGEU',24,22,'right'); br('BGEU',25,23,'left')
ptr(29,5,24,3); ld(27,29); ptr(30,5,25,3); ld(28,30)
br('BGEU',27,28,'left'); jump('right')
mark('left'); ptr(29,5,24,3); add(24,24,1); jump('copy')
mark('right'); br('BGEU',25,23,'segmentdone'); ptr(29,5,25,3); add(25,25,1)
mark('copy'); ld(27,29); ld(28,29,4); ptr(30,6,26,3); st(30,27); st(30,28,4)
add(26,26,1); jump('merge')
mark('segmentdone'); mov(21,23); br('BLTU',21,15,'segment')
mov(31,5); mov(5,6); mov(6,31); emit('SHL',20,20,imm=1); jump('mergepass')
profile_phase=6
mark('sorted'); out(5,5); li(9,0); li(13,0)
mark('truncate'); ptr(10,5,9,3); ld(11,10); fp('FADD',13,13,11)
add(9,9,1); br('BFGT',13,8,'truncated'); br('BLTU',9,15,'truncate')
mark('truncated'); out(2,9); out(4,13); mov(15,9); fp('FMUL',16,16,13)
li(19,0xbf0c0040); st(19,16,16); li(9,0); li(13,0)
mark('select'); ptr(10,5,9,3); ld(11,10); fp('FADD',13,13,11)
br('BFGT',13,16,'selected'); add(9,9,1); br('BLTU',9,15,'select')
sub(9,15,1); ptr(10,5,9,3)
mark('selected'); ld(11,10,4); out(0,11); emit('HALT')
# Greedy validates every input, keeps first maximum, does not advance seed.
profile_phase=0
mark('greedy'); li(9,0); li(15,0); ld(12,3); finite(12)
mark('greedyscan'); ptr(10,3,9,2); ld(11,10); finite(11)
br('BFGT',11,12,'greedynew'); jump('greedynext')
mark('greedynew'); mov(12,11); mov(15,9)
mark('greedynext'); add(9,9,1); br('BLTU',9,2,'greedyscan')
out(0,15); emit('HALT')
mark('badparam'); emit('FAIL',imm=1)
mark('badmath'); emit('FAIL',imm=2)
mark('empty'); emit('FAIL',imm=3)
assert len(code)<=512, len(code)
exec(Path(__file__).with_name('generate_ctrl_program.py').read_text(), globals())
for i,name in fix: code[i]|=labels[name]
assert len(code)<=4096, len(code)
root=Path(__file__).resolve().parents[1]
dest=root/'hw/ghrd/ip/gemv_var_fp32/smp_rom.sv'
lines=['// Generated by tools/generate_smp_rom.py; immutable sampler program.',
       'module smp_rom(input wire clk, input wire [11:0] address, output reg [63:0] q, output reg [2:0] profile_phase);',
       '    (* ramstyle = "M20K" *) reg [63:0] rom [0:4095];', '    initial begin']
for i in range(4096):
    value=code[i] if i<len(code) else (OPS['FAIL']<<56)|0xff
    lines.append(f"        rom[{i}] = 64'h{value:016x};")
lines+=['    end','    always @(posedge clk) q <= rom[address];',
        '    always @* begin', '        profile_phase = 0;']
profile_start=0
for profile_end in range(1,len(profile_tags)+1):
    if profile_end==len(profile_tags) or profile_tags[profile_end]!=profile_tags[profile_start]:
        if profile_tags[profile_start]:
            lines.append(f"        if (address >= 12'd{profile_start} && address < 12'd{profile_end}) profile_phase = 3'd{profile_tags[profile_start]};")
        profile_start=profile_end
lines+=['    end','endmodule','']
dest.write_text('\n'.join(lines),encoding='ascii',newline='\n')
print(f'{dest}: {len(code)} instructions')
