// probe.cpp — LLVM and lld at work inside a WebAssembly module (build-llvm.sh probe).
//
// The module takes LLVM IR as text, compiles it to a wasm64 object with the
// WebAssembly backend, links that object with lld, and leaves the result as
// /tmp/probe-out.wasm in its file system: a module the host can instantiate and call.
// It is the whole way from IR to runnable code, with no part of it on the host.
#include "lld/Common/Driver.h"
#include "llvm/AsmParser/Parser.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Module.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Support/FileSystem.h"
#include "llvm/Support/SourceMgr.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Target/TargetMachine.h"
#include "llvm/Target/TargetOptions.h"
#include <cstdint>
#include <memory>
#include <string>

LLD_HAS_DRIVER(wasm)

using namespace llvm;

// Returns 0 if /tmp/probe-out.wasm was written, else the step that failed (the reason
// is on the module's standard error).
extern "C" __attribute__((export_name("whisk_llvm_probe")))
int32_t whisk_llvm_probe(const char *ir, uint64_t length, const char *exported, int32_t level)
{
    LLVMInitializeWebAssemblyTargetInfo();
    LLVMInitializeWebAssemblyTarget();
    LLVMInitializeWebAssemblyTargetMC();
    LLVMInitializeWebAssemblyAsmPrinter();

    LLVMContext context;
    SMDiagnostic diagnostic;
    std::unique_ptr<Module> module = parseAssemblyString(StringRef(ir, length), diagnostic, context);
    if (!module) {
        diagnostic.print("probe", errs());
        return 1;
    }
    const std::string triple = "wasm64-unknown-unknown";
    module->setTargetTriple(triple);
    std::string error;
    const Target *target = TargetRegistry::lookupTarget(triple, error);
    if (!target) {
        errs() << error << "\n";
        return 2;
    }
    std::unique_ptr<TargetMachine> machine(target->createTargetMachine(
        triple, "generic", "+tail-call,+sign-ext,+bulk-memory,+mutable-globals,+nontrapping-fptoint",
        TargetOptions(), Reloc::Static, std::nullopt, static_cast<CodeGenOptLevel>(level)));
    module->setDataLayout(machine->createDataLayout());
    {
        std::error_code failure;
        raw_fd_ostream object("/tmp/probe-in.o", failure);
        if (failure) {
            errs() << "/tmp/probe-in.o: " << failure.message() << "\n";
            return 3;
        }
        legacy::PassManager passes;
        if (machine->addPassesToEmitFile(passes, object, nullptr, CodeGenFileType::ObjectFile)) {
            errs() << "the WebAssembly backend cannot write an object\n";
            return 4;
        }
        passes.run(*module);
    }
    const std::string symbol = std::string("--export=") + exported;
    const char *arguments[] = {"wasm-ld", "-mwasm64", "--no-entry", symbol.c_str(),
                               "/tmp/probe-in.o", "-o", "/tmp/probe-out.wasm"};
    if (!lld::wasm::link(arguments, outs(), errs(), false, false))
        return 5;
    return 0;
}

// LLVM's support library can load plugins. A module that is all there is has no
// libraries to load; in a module with Julia's runtime these are the runtime's
// (substrate/src/whisk_posix.c).
extern "C" {
void *dlopen(const char *, int) { return nullptr; }
void *dlsym(void *, const char *) { return nullptr; }
int dlclose(void *) { return 0; }
char *dlerror(void) { return const_cast<char *>("a WebAssembly module loads no libraries"); }
}
