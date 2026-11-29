// whisk_roots.cpp — what the garbage collector is told to follow is a pointer or null.
//
// A variable that is assigned on some paths only, a union's boxed part for instance,
// has no value on the others, and after LLVM's optimizations that is a `phi` with
// `undef` coming in. Julia's GC lowering roots the `phi` like any tracked pointer:
// where it is alive across a call its value is stored in the function's GC frame,
// undefined or not, and the collector follows it. Undefined means "any value" to a
// backend. A wasm local is shared by every value the backend gave the same local, and
// what it last held is as likely an address in the stack as anything; the collector
// then marks whatever it finds there. Null is one of the values `undef` may take, and
// the one a root may hold. The pass runs right before the GC lowering; Whisk does the
// same when it builds a module (`define_tracked_pointers!`, src/passes.jl).
#include "whisk_link.h"

#include <llvm/IR/Constants.h>
#include <llvm/IR/Instructions.h>

using namespace llvm;

// Whether a value of `type` is or contains a pointer the collector tracks (address space 10).
static bool holds_tracked_pointer(Type *type)
{
    if (auto *pointer = dyn_cast<PointerType>(type))
        return pointer->getAddressSpace() == 10;
    if (auto *structure = dyn_cast<StructType>(type))
        return any_of(structure->elements(), holds_tracked_pointer);
    if (auto *array = dyn_cast<ArrayType>(type))
        return holds_tracked_pointer(array->getElementType());
    if (auto *vector = dyn_cast<VectorType>(type))
        return holds_tracked_pointer(vector->getElementType());
    return false;
}

PreservedAnalyses WhiskDefineTrackedPointersPass::run(Function &F, FunctionAnalysisManager &AM)
{
    bool changed = false;
    for (BasicBlock &block : F) {
        for (PHINode &phi : block.phis()) {
            if (!holds_tracked_pointer(phi.getType()))
                continue;
            for (Use &incoming : phi.incoming_values()) {
                if (isa<UndefValue>(incoming.get())) {      // (poison is a kind of undef)
                    incoming.set(Constant::getNullValue(phi.getType()));
                    changed = true;
                }
            }
        }
    }
    return changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
}
