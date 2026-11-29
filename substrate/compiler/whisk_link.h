// whisk_link.h — code that is compiled in the module: from LLVM's object to functions
// that can be called (whisk_link.cpp). Included by Julia's jitlayers.h on wasm.
#ifndef WHISK_LINK_H
#define WHISK_LINK_H

#include <llvm/ExecutionEngine/Orc/Core.h>
#include <llvm/ExecutionEngine/Orc/Layer.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/PassManager.h>
#include <llvm/Support/MemoryBuffer.h>

// The last layer of Julia's JIT: where natively RuntimeDyld or JITLink copy the code of
// an object into executable memory and fix its addresses up, this one makes a wasm
// module of the object and has the host instantiate it next to the running one, with
// which it shares memory, function table and stack.
class WhiskLinkLayer : public llvm::orc::ObjectLayer {
public:
    WhiskLinkLayer(llvm::orc::ExecutionSession &ES) : llvm::orc::ObjectLayer(ES) {}
    using llvm::orc::ObjectLayer::add;
    // (replaces the list of the object's symbols that LLVM made, see there)
    llvm::Error add(llvm::orc::ResourceTrackerSP RT, std::unique_ptr<llvm::MemoryBuffer> O,
                    llvm::orc::MaterializationUnit::Interface I) override;
    void emit(std::unique_ptr<llvm::orc::MaterializationResponsibility> R,
              std::unique_ptr<llvm::MemoryBuffer> O) override;
    // the size of all modules loaded so far, with their data
    size_t totalBytes() const { return bytes; }

private:
    size_t bytes = 0;
};

// The addresses of `symbols`, as soon as they are in `state`: the lookup the layer
// makes for what an object refers to. Julia's JIT defines it (the patch of
// jitlayers.cpp), because how one waits for an answer is its business: its tasks run
// where they are dispatched in one release and from a queue in the next.
llvm::Expected<llvm::orc::SymbolMap> whisk_lookup(llvm::orc::ExecutionSession &ES,
                                                  const llvm::orc::JITDylibSearchOrder &order,
                                                  llvm::orc::SymbolLookupSet symbols, llvm::orc::SymbolState state);

// What code generation for wasm needs of a module of Julia code before the backend
// sees it; the JIT calls this last.
void whisk_prepare_module(llvm::Module &M);
// Make the foreign calls of `M` agree with the types of the C functions they call
// (whisk_ccall.cpp).
void whisk_fit_foreign_calls(llvm::Module &M);

// Makes null of the undefined values that flow into pointers the garbage collector
// tracks; runs right before Julia's GC lowering (whisk_roots.cpp).
struct WhiskDefineTrackedPointersPass : llvm::PassInfoMixin<WhiskDefineTrackedPointersPass> {
    llvm::PreservedAnalyses run(llvm::Function &F, llvm::FunctionAnalysisManager &AM);
    static bool isRequired() { return true; }
};

#endif
