// Stand-in for <llvm-c/Types.h>: opaque handle types named in julia_internal.h
// prototypes (jl_create_native & co). The wasm runtime never calls into LLVM.
#ifndef WHISK_LLVM_C_TYPES_H
#define WHISK_LLVM_C_TYPES_H
typedef struct LLVMOpaqueValue *LLVMValueRef;
typedef struct LLVMOpaqueModule *LLVMModuleRef;
typedef struct LLVMOpaqueContext *LLVMContextRef;
typedef struct LLVMOpaqueType *LLVMTypeRef;
typedef struct LLVMOpaqueMemoryBuffer *LLVMMemoryBufferRef;
typedef int LLVMBool;
#endif
