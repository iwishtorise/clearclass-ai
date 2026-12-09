#import "ClearClassLlamaBridge.h"
#include "../llama.cpp/include/llama.h"
#include <atomic>
#include <vector>

static NSError * LlamaError(NSString *message) { return [NSError errorWithDomain:@"ClearClassLlama" code:1 userInfo:@{NSLocalizedDescriptionKey: message}]; }

@interface ClearClassLlamaBridge () { struct llama_model *_model; struct llama_context *_ctx; struct llama_sampler *_sampler; std::atomic_bool _cancelled; }
@end

@implementation ClearClassLlamaBridge
- (instancetype)init { if ((self=[super init])) { llama_backend_init(); _cancelled=false; } return self; }
- (BOOL)metalSupported { return llama_supports_gpu_offload(); }
- (BOOL)loadModelAtPath:(NSString *)path error:(NSError **)error {
    [self unload];
    struct llama_model_params mp = llama_model_default_params(); mp.n_gpu_layers = 999;
    _model = llama_model_load_from_file(path.fileSystemRepresentation, mp);
    if (!_model) { if (error) *error=LlamaError(@"Não foi possível carregar o GGUF."); return NO; }
    struct llama_context_params cp = llama_context_default_params(); cp.n_ctx = 4096; cp.n_batch = 512;
    _ctx = llama_init_from_model(_model, cp);
    if (!_ctx) { [self unload]; if (error) *error=LlamaError(@"Não foi possível criar o contexto."); return NO; }
    auto sp = llama_sampler_chain_default_params(); _sampler = llama_sampler_chain_init(sp);
    llama_sampler_chain_add(_sampler, llama_sampler_init_temp(0.2f)); llama_sampler_chain_add(_sampler, llama_sampler_init_greedy());
    return YES;
}
- (void)unload { if (_sampler) { llama_sampler_free(_sampler); _sampler=nullptr; } if (_ctx) { llama_free(_ctx); _ctx=nullptr; } if (_model) { llama_model_free(_model); _model=nullptr; } }
- (void)cancel { _cancelled=true; }
- (NSString *)generate:(NSString *)prompt maxTokens:(NSInteger)maxTokens error:(NSError **)error {
    if (!_model || !_ctx) { if (error) *error=LlamaError(@"Modelo não instalado."); return nil; }
    _cancelled=false; const llama_vocab *vocab=llama_model_get_vocab(_model);
    NSString *chat = [NSString stringWithFormat:@"<|im_start|>system\nYou are a concise assistant.\n<|im_end|>\n<|im_start|>user\n%@\n<|im_end|>\n<|im_start|>assistant\n", prompt];
    NSData *data=[chat dataUsingEncoding:NSUTF8StringEncoding];
    int32_t n=llama_tokenize(vocab,(const char *)data.bytes,(int32_t)data.length,nullptr,0,true,true); if (n<0) n = -n; NSLog(@"LLAMA_TEST PROMPT_TOKENS %d", n); if (n<=0) { if (error) *error=LlamaError(@"Falha a tokenizar prompt."); return nil; }
    std::vector<llama_token> toks((size_t)n); if (llama_tokenize(vocab,(const char *)data.bytes,(int32_t)data.length,toks.data(),n,true,true)<0) { if(error)*error=LlamaError(@"Falha a tokenizar prompt."); return nil; }
    llama_batch batch=llama_batch_init(n+1,0,1); for(int i=0;i<n;i++){ batch.token[i]=toks[i]; batch.pos[i]=i; batch.n_seq_id[i]=1; batch.seq_id[i][0]=0; batch.logits[i]=i==n-1; } batch.n_tokens=n;
    int decodeRC = llama_decode(_ctx,batch); NSLog(@"LLAMA_TEST DECODE_RC %d LOGITS_INDEX %d", decodeRC, n-1); if(decodeRC!=0){ llama_batch_free(batch); if(error)*error=LlamaError(@"Falha no decode inicial."); return nil; }
    NSMutableString *out=[NSMutableString string]; int pos=n;
    for(NSInteger i=0;i<maxTokens && !_cancelled;i++,pos++){ llama_token id=llama_sampler_sample(_sampler,_ctx,-1); bool eog=llama_vocab_is_eog(vocab,id); char buf[256]; int m=llama_token_to_piece(vocab,id,buf,sizeof(buf),0,true); NSString *piece=m>0 ? ([[NSString alloc] initWithBytes:buf length:m encoding:NSUTF8StringEncoding] ?: @"") : @""; NSLog(@"LLAMA_TEST SAMPLED_TOKEN_ID %d IS_EOG %d TOKEN_PIECE %@", id, eog, piece); if(eog) break; llama_sampler_accept(_sampler,id); [out appendString:piece]; batch.token[0]=id; batch.pos[0]=pos; batch.n_seq_id[0]=1; batch.seq_id[0][0]=0; batch.logits[0]=1; batch.n_tokens=1; if(llama_decode(_ctx,batch)!=0) break; }
    llama_batch_free(batch); if(_cancelled){if(error)*error=LlamaError(@"Inferência cancelada."); return nil;} return out;
}
- (void)dealloc { [self unload]; llama_backend_free(); }
@end
