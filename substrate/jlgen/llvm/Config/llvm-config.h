// Stand-in for <llvm/Config/llvm-config.h>: Julia's llvm-version.h derives
// JL_LLVM_VERSION from these. The wasm runtime links no LLVM; the numbers name the
// LLVM that Julia's codegen (which produced the image's code) was built with.
#ifndef WHISK_LLVM_CONFIG_H
#define WHISK_LLVM_CONFIG_H
#define LLVM_VERSION_MAJOR 18
#define LLVM_VERSION_MINOR 1
#define LLVM_VERSION_PATCH 7
#define LLVM_VERSION_STRING "18.1.7jl"
#endif
