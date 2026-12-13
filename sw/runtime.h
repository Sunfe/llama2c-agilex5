#ifndef FULL_FPGA_RUNTIME_H
#define FULL_FPGA_RUNTIME_H
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stddef.h>
#include <inttypes.h>
#include <string.h>
#include <errno.h>
#include <ctype.h>
#include <math.h>
#include <time.h>
#include "classifier64.h"

typedef struct {
    void *mapping;
    size_t bytes;
    int fd;
    const float *embedding, *att_norm, *ffn_norm, *final_norm, *classifier;
    float *qkv, *gateup;
    const float *matrices[24];
    uint32_t rows[24],cols[24];
} Model;
int model_open(Model *model,const char *path);
void model_close(Model *model);
typedef struct {
    char *str;
    int id;
} TokenIndex;

typedef struct {
    char** vocab;
    float* vocab_scores;
    TokenIndex *sorted_vocab;
    int vocab_size;
    unsigned int max_token_length;
    unsigned char byte_pieces[512]; 
} Tokenizer;


void build_tokenizer(Tokenizer *tokenizer,char *path,int vocab_size);
void free_tokenizer(Tokenizer *tokenizer);
void encode(Tokenizer *tokenizer,char *text,int8_t bos,int8_t eos,int *tokens,int *count);
char *decode(Tokenizer *tokenizer,int previous,int token);
void safe_printf(char *piece);

typedef struct {
    float temperature,topp;
    uint64_t rng_state;
} Sampling;
typedef struct {
    uint64_t wall_ns,claim_ns,reconcile_ns,poll_ns,copy_ns,consumer_ns;
    uint32_t request_id,forwards,samples,rejected;
} FpgaTiming;
typedef int (*FpgaOutput)(void *context,const uint32_t metadata[64],const uint32_t logits[32000]);
uint64_t fpga_now_ns(void);
int fpga_initialize(Model *model,float temperature,float top_p,uint64_t seed);
int fpga_request(int classifier_fd,const uint32_t *tokens,uint32_t count,
    uint32_t limit,int generation,int32_t stop_token,float temperature,float top_p,
    uint64_t seed,FpgaOutput output,void *context,FpgaTiming *timing);
int fpga_close(void);
int classifier_prepare(const float *weights);
int classifier_fd(void);
int classifier_close(void);
#endif
