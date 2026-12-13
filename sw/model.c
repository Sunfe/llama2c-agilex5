#define _FILE_OFFSET_BITS 64
#include "runtime.h"
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>

void model_close(Model *model)
{
    if(model->mapping && model->mapping!=MAP_FAILED) munmap(model->mapping,model->bytes);
    if(model->fd>=0) close(model->fd);
    free(model->qkv);
    free(model->gateup);
    *model=(Model){.fd=-1};
}

int model_open(Model *model,const char *path)
{
    int32_t shape[7];
    const int32_t expected[7]={288,768,6,6,6,32000,256};
    struct stat status;
    *model=(Model){.fd=-1};
    model->fd=open(path,O_RDONLY|O_CLOEXEC);
    if(model->fd<0) return -1;
    if(fstat(model->fd,&status) || !S_ISREG(status.st_mode) ||
       status.st_size<(off_t)sizeof(shape) ||
       pread(model->fd,shape,sizeof(shape),0)!=(ssize_t)sizeof(shape)) goto invalid;
    for(unsigned field=0;field<7;field++)
        if(shape[field]!=expected[field]) goto invalid;
    const size_t square=288u*288u,wide=768u*288u,layers=6;
    const size_t words=32000u*288u+layers*288u+4*layers*square+
        layers*288u+3*layers*wide+288u+256u*48u;
    const size_t required=sizeof(shape)+words*sizeof(float);
    if((uint64_t)status.st_size!=required) goto invalid;
    model->bytes=required;
    model->mapping=mmap(NULL,required,PROT_READ,MAP_PRIVATE,model->fd,0);
    if(model->mapping==MAP_FAILED) goto failed;
    const float *cursor=(const float *)((const unsigned char *)model->mapping+sizeof(shape));
    model->embedding=cursor;cursor+=32000u*288u;
    model->att_norm=cursor;cursor+=layers*288u;
    const float *query=cursor;cursor+=layers*square;
    const float *key=cursor;cursor+=layers*square;
    const float *value=cursor;cursor+=layers*square;
    const float *output=cursor;cursor+=layers*square;
    model->ffn_norm=cursor;cursor+=layers*288u;
    const float *gate=cursor;cursor+=layers*wide;
    const float *down=cursor;cursor+=layers*wide;
    const float *up=cursor;cursor+=layers*wide;
    model->final_norm=cursor;
    model->classifier=model->embedding;
    model->qkv=malloc(layers*3*square*sizeof(float));
    model->gateup=malloc(layers*2*wide*sizeof(float));
    if(!model->qkv || !model->gateup) goto failed;
    for(unsigned layer=0;layer<layers;layer++) {
        float *packed_qkv=model->qkv+layer*3*square;
        float *packed_gateup=model->gateup+layer*2*wide;
        memcpy(packed_qkv,query+layer*square,square*sizeof(float));
        memcpy(packed_qkv+square,key+layer*square,square*sizeof(float));
        memcpy(packed_qkv+2*square,value+layer*square,square*sizeof(float));
        memcpy(packed_gateup,gate+layer*wide,wide*sizeof(float));
        memcpy(packed_gateup+wide,up+layer*wide,wide*sizeof(float));
        const unsigned entry=layer*4;
        model->matrices[entry]=packed_qkv;model->rows[entry]=864;model->cols[entry]=288;
        model->matrices[entry+1]=output+layer*square;model->rows[entry+1]=288;model->cols[entry+1]=288;
        model->matrices[entry+2]=packed_gateup;model->rows[entry+2]=1536;model->cols[entry+2]=288;
        model->matrices[entry+3]=down+layer*wide;model->rows[entry+3]=288;model->cols[entry+3]=768;
    }
    return 0;
invalid:
    errno=EINVAL;
    fprintf(stderr,"Model requires exact stories15M shape 288/768/6/6/6/32000/256 and complete checkpoint\n");
failed:
    {
        int saved=errno;
        model_close(model);
        errno=saved;
    }
    return -1;
}
