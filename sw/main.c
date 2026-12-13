#include "runtime.h"
#include <sys/resource.h>

static Model active_model={.fd=-1};
static Tokenizer active_tokenizer;
static int tokenizer_ready,hardware_open;
static void cleanup(void)
{
    if(hardware_open && fpga_close()) perror("FPGA retirement retained");
    if(tokenizer_ready) free_tokenizer(&active_tokenizer);
    model_close(&active_model);
}

typedef struct {
    Tokenizer *tokenizer;
    Sampling *sampler;
    FILE *logits, *slots, *tokens;
    int generation;
} CtrlOutput;
static int ctrl_output(void *opaque,const uint32_t m[64],const uint32_t y[32000])
{
    CtrlOutput *c=opaque;
    if(c->logits) {
        uint32_t record[2]={m[4],m[5]};
        if(fwrite(record,sizeof(record),1,c->logits)!=1 || fwrite(y,4,32000,c->logits)!=32000) return -1;
    }
    if(c->slots && fwrite(m,4,64,c->slots)!=64) return -1;
    if(c->tokens && fprintf(c->tokens,"%u\n",m[5])<0) return -1;
    c->sampler->rng_state=(uint64_t)m[9]|((uint64_t)m[10]<<32);
    fprintf(stderr,"[CTRL1-SLOT] request=%u slot=%u pos=%u consumed=%u next=%u flags=%u reason=%u rng=%016" PRIx64
        " forwards=%u classifier=%u samples=%u counts=",
        m[2],m[3],m[4],m[5],m[6],m[7],m[8],(uint64_t)c->sampler->rng_state,m[11],m[12],m[13]);
    for(unsigned i=16;i<33;i++) fprintf(stderr,"%s%u",i==16 ? "" : ",",m[i]);
    fputc('\n',stderr);
    if(c->generation && (m[7]&1) && m[8]!=1) {
        char *piece=decode(c->tokenizer,(int)m[5],(int)m[6]);safe_printf(piece);
        if(fflush(stdout)) return -1;
    }
    return ferror(stderr) ? -1 : 0;
}
static uint32_t ctrl_parse_tokens(const char *path,uint32_t tokens[256],uint32_t expected)
{
    FILE *in=fopen(path,"r");uint32_t count=0;long value;int r;
    if(!in) {perror(path);exit(EXIT_FAILURE);}
    while((r=fscanf(in,"%ld",&value))==1) {
        if(count==256 || value<0 || value>=32000) {fprintf(stderr,"CTRL1 invalid token IDs\n");exit(EXIT_FAILURE);}
        tokens[count++]=(uint32_t)value;
    }
    if(r!=EOF || ferror(in) || fclose(in) || !count || (expected && count!=expected)) {
        fprintf(stderr,"CTRL1 token ID count/parse mismatch\n");exit(EXIT_FAILURE);
    }
    return count;
}
static void ctrl_request_application(Tokenizer *tokenizer,Sampling *sampler,char *prompt,
    uint32_t limit,const char *replay,const char *trace_path,const char *slots_path,const char *tokens_path,uint64_t seed)
{
    uint32_t ids[256],count;
    int generation=replay==NULL;
    int32_t stop=1;
    const char *stop_env=getenv("LLAMA_CTRL_STOP_TOKEN");
    if(stop_env) {
        char *end;errno=0;long value=strtol(stop_env,&end,10);
        if(errno || !*stop_env || *end || value < -1 || value>=32000) {
            fprintf(stderr,"CTRL1 stop token must be -1 or 0..31999\n");exit(EXIT_FAILURE);
        }
        stop=(int32_t)value;
    }
    uint64_t begin=fpga_now_ns();
    if(replay) count=ctrl_parse_tokens(replay,ids,limit);
    else if(getenv("LLAMA_CTRL_INPUT")) count=ctrl_parse_tokens(getenv("LLAMA_CTRL_INPUT"),ids,0);
    else {
        const char *text=prompt ? prompt : "";int n=0;
        int *encoded=malloc((strlen(text)+3)*sizeof(int));
        if(!encoded) {perror("CTRL1 tokenizer allocation");exit(EXIT_FAILURE);}
        encode(tokenizer,(char *)text,1,0,encoded,&n);
        if(n<1 || n>256) {fprintf(stderr,"CTRL1 prompt requires 1..256 token IDs\n");exit(EXIT_FAILURE);}
        count=(uint32_t)n;for(unsigned i=0;i<count;i++) ids[i]=(uint32_t)encoded[i];free(encoded);
    }
    uint64_t parse_ns=fpga_now_ns()-begin;
    CtrlOutput output={.tokenizer=tokenizer,.sampler=sampler,.generation=generation};
    if(trace_path) {
        output.logits=fopen(trace_path,"wb");if(!output.logits) {perror(trace_path);exit(EXIT_FAILURE);}
        uint32_t header[4]={0x314c3143,32000,0,limit};
        if(fwrite(header,sizeof(header),1,output.logits)!=1) {perror("CTRL1 trace header");exit(EXIT_FAILURE);}
    }
    if(slots_path) {output.slots=fopen(slots_path,"wb");if(!output.slots) {perror(slots_path);exit(EXIT_FAILURE);}}
    if(tokens_path) {output.tokens=fopen(tokens_path,"w");if(!output.tokens) {perror(tokens_path);exit(EXIT_FAILURE);}}
    FpgaTiming timing;
    struct rusage before,after;
    if(getrusage(RUSAGE_SELF,&before)) {perror("CTRL1 rusage");exit(EXIT_FAILURE);}
    int rc=fpga_request(classifier_fd(),ids,count,limit,generation,stop,sampler->temperature,
        sampler->topp,seed,ctrl_output,&output,&timing);
    if(getrusage(RUSAGE_SELF,&after)) {perror("CTRL1 rusage");exit(EXIT_FAILURE);}
    int io_error=0;
    if(output.logits) {
        if(fseek(output.logits,12,SEEK_SET) ||
           fwrite(&timing.forwards,sizeof(timing.forwards),1,output.logits)!=1) io_error=1;
        io_error|=fclose(output.logits)!=0;
    }
    if(output.slots) io_error|=fclose(output.slots)!=0;
    if(output.tokens) io_error|=fclose(output.tokens)!=0;
    if(generation) {putchar('\n');io_error|=fflush(stdout)!=0;}
    fprintf(stderr,"[CTRL1-REQUEST] request=%u result=%d rejected=%u inputs=%u limit=%u forwards=%u samples=%u "
        "parse_ms=%.6f driver_wall_ms=%.6f claim_ms=%.6f reconcile_ms=%.6f poll_reads_ms=%.6f "
        "output_copy_ms=%.6f consumer_ms=%.6f full_request_ms=%.6f process_user_ms=%.6f process_system_ms=%.6f "
        "cpu_forward=%" PRIu64 " cpu_numeric_attempts=%" PRIu64 " cpu_layer_schedule=0 cpu_operator_schedule=0\n",
        timing.request_id,rc,timing.rejected,count,limit,timing.forwards,timing.samples,
        parse_ns/1e6,timing.wall_ns/1e6,timing.claim_ns/1e6,timing.reconcile_ns/1e6,timing.poll_ns/1e6,
        timing.copy_ns/1e6,timing.consumer_ns/1e6,(fpga_now_ns()-begin)/1e6,
        (after.ru_utime.tv_sec-before.ru_utime.tv_sec)*1000.0+(after.ru_utime.tv_usec-before.ru_utime.tv_usec)/1000.0,
        (after.ru_stime.tv_sec-before.ru_stime.tv_sec)*1000.0+(after.ru_stime.tv_usec-before.ru_stime.tv_usec)/1000.0,
        UINT64_C(0),UINT64_C(0));
    if(rc || io_error) {fprintf(stderr,"CTRL1 request failed; no fallback/restart\n");exit(EXIT_FAILURE);}
}
static void ctrl_dispatch(Tokenizer *tokenizer,Sampling *sampler,char *prompt,int steps,
    const char *manifest_path,const char *replay_path,const char *record_path)
{
    const uint64_t seed=sampler->rng_state;
    if(!manifest_path) {
        ctrl_request_application(tokenizer,sampler,prompt,(uint32_t)steps,replay_path,
            getenv("LLAMA_LOGITS_OUT"),getenv("LLAMA_CTRL_SLOTS"),record_path,seed);
        return;
    }
    FILE *manifest=fopen(manifest_path,"r");char line[16384],input[4096],output[4096],extra;
    unsigned requests=0;uint64_t begin=fpga_now_ns();
    if(!manifest) {perror(manifest_path);exit(EXIT_FAILURE);}
    while(fgets(line,sizeof(line),manifest)) {
        unsigned limit;char limit_text[32],*end;char *first=line;while(isspace((unsigned char)*first)) ++first;
        if(!*first || *first=='#') continue;
        if((!strchr(line,'\n') && !feof(manifest)) ||
           sscanf(first,"%31s %4095s %4095s %c",limit_text,input,output,&extra)!=3) {
            fprintf(stderr,"CTRL1 manifest requires: limit replay_path_or_@generate output_path_or_dash\n");exit(EXIT_FAILURE);
        }
        errno=0;unsigned long parsed_limit=strtoul(limit_text,&end,10);
        if(errno || !isdigit((unsigned char)limit_text[0]) || *end || !parsed_limit || parsed_limit>256) {
            fprintf(stderr,"CTRL1 manifest limit must be 1..256\n");exit(EXIT_FAILURE);
        }
        limit=(unsigned)parsed_limit;
        int gen=!strcmp(input,"@generate"),trace=strcmp(output,"-")!=0;
        char slot_path[4112],logits_path[4112];
        snprintf(slot_path,sizeof(slot_path),"%s.slots",output);
        snprintf(logits_path,sizeof(logits_path),"%s.logits",output);
        ctrl_request_application(tokenizer,sampler,prompt,limit,gen ? NULL : input,
            trace ? (gen ? logits_path : output) : NULL,trace ? slot_path : NULL,
            trace && gen ? output : NULL,seed);
        ++requests;
    }
    if(ferror(manifest) || fclose(manifest) || !requests) {fprintf(stderr,"CTRL1 empty/invalid manifest\n");exit(EXIT_FAILURE);}
    fprintf(stderr,"[CTRL1-SESSION] requests=%u wall_ms=%.6f weights_retained=1 request_scoped_claim=1\n",
        requests,(fpga_now_ns()-begin)/1e6);
}

static void usage(void)
{
    fprintf(stderr,"Usage: run_fpga model.bin [-z tokenizer.bin] [-i prompt] [-n 1..256] [-t temperature] [-p top_p] [-s seed] [-m generate]\n");
    exit(EXIT_FAILURE);
}
int main(int argc,char **argv)
{
    uint64_t startup=fpga_now_ns(),seed=0;
    int seed_supplied=0;
    uint32_t limit=256;
    char *tokenizer_path="tokenizer.bin",*prompt="";
    float temperature=1.0f,top_p=0.9f;
    if(argc<2) usage();
    for(int argument=2;argument<argc;argument+=2) {
        if(argument+1>=argc || strlen(argv[argument])!=2 || argv[argument][0]!='-') usage();
        char option=argv[argument][1],*value=argv[argument+1],*end=NULL;
        errno=0;
        if(option=='t' || option=='p') {
            float parsed=strtof(value,&end);
            if(errno || !*value || *end || !isfinite(parsed) || (option=='t' && parsed<0)) usage();
            if(option=='t') temperature=parsed;else top_p=parsed;
        } else if(option=='s') {
            seed=strtoull(value,&end,10);
            if(errno || !isdigit((unsigned char)*value) || *end) usage();
            seed_supplied=1;
        } else if(option=='n') {
            unsigned long parsed=strtoul(value,&end,10);
            if(errno || !isdigit((unsigned char)*value) || *end || parsed>256) usage();
            limit=parsed ? (uint32_t)parsed : 256;
        } else if(option=='i') prompt=value;
        else if(option=='z') tokenizer_path=value;
        else if(option=='m') { if(strcmp(value,"generate")) usage(); }
        else usage();
    }
    if(!seed_supplied) seed=(uint64_t)time(NULL);
    const char *backend=getenv("LLAMA_BACKEND"),*ctrl=getenv("LLAMA_CTRL_FPGA");
    if((backend && strcmp(backend,"fpga_deploy")) || (ctrl && strcmp(ctrl,"1"))) {
        fprintf(stderr,"This entry requires the complete FPGA backend\n");return EXIT_FAILURE;
    }
    const char *replay=getenv("LLAMA_REPLAY"),*record=getenv("LLAMA_RECORD_TOKENS");
    const char *requests=getenv("LLAMA_RESIDENT_REQUESTS");
    if((requests && (replay || record || getenv("LLAMA_LOGITS_OUT") || getenv("LLAMA_CTRL_SLOTS"))) ||
       (replay && record)) usage();
    if(atexit(cleanup)) return EXIT_FAILURE;
    if(model_open(&active_model,argv[1])) { perror("model");return EXIT_FAILURE; }
    build_tokenizer(&active_tokenizer,tokenizer_path,32000);
    tokenizer_ready=1;
    hardware_open=1;
    if(fpga_initialize(&active_model,temperature,top_p,seed)) { perror("FPGA initialization");return EXIT_FAILURE; }
    Sampling sampling={.temperature=temperature,.topp=top_p,.rng_state=seed};
    uint64_t initialized=fpga_now_ns();
    fprintf(stderr,"[INIT] startup_ms=%.6f forward_excluded=1 replay_parse_and_prompt_encode_excluded=1\n",
        (initialized-startup)/1e6);
    ctrl_dispatch(&active_tokenizer,&sampling,prompt,(int)limit,requests,replay,record);
    uint64_t completed=fpga_now_ns();
    if(fpga_close()) { perror("FPGA retirement");return EXIT_FAILURE; }
    hardware_open=0;
    free_tokenizer(&active_tokenizer);tokenizer_ready=0;
    model_close(&active_model);
    fprintf(stderr,"[DRV1-SESSION] initialization_ms=%.6f requests_ms=%.6f retirement_ms=%.6f full_session_ms=%.6f\n",
        (initialized-startup)/1e6,(completed-initialized)/1e6,(fpga_now_ns()-completed)/1e6,(fpga_now_ns()-startup)/1e6);
    return EXIT_SUCCESS;
}
