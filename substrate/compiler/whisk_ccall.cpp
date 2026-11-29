// whisk_ccall.cpp — foreign calls of code that is compiled in the module.
//
// A `ccall` states the C types by hand, and the JIT turns the name into the address of
// the function, which is then called with the stated type. A wasm call must agree
// exactly with the type of its callee, where native calling conventions forgive an
// `int` result declared as `Int`, a result that is ignored, or an argument too many.
// The module's symbol table records the type of every C function (src/whisk_symbols.h),
// so each call of a known address is checked against it, and the differences that are
// harmless natively are converted at the call site:
//
//   * an integer of the wrong width is truncated or extended, sign-extending unless
//     the argument is marked unsigned;
//   * surplus arguments are dropped, missing ones are zero;
//   * a result the function has and the call does not want is dropped, one the call
//     wants and the function does not have is zero;
//   * a variadic function is called as one, whatever the declaration says.
//
// This is what Whisk does when it builds a module (`adapt_call!`, src/ccall.jl) and what
// the interpreter does for its own foreign calls (src/whisk_ffi.c). Structs need
// nothing here: the code generator passes them as the C ABI of wasm says (abi_wasm.cpp
// in the patch of Julia). A call that confuses integers and floating point is left as
// it is, and traps when it runs.
#include "whisk_link.h"

#include <llvm/IR/Constants.h>
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/Instructions.h>

extern "C" {
#include "whisk_symbols.h"
}

using namespace llvm;

// The letter of the wasm value type that a value of type `type` is passed as (as in a
// symbol's signature), or 0 if it is not passed as one value.
static char letter_of(Type *type)
{
    if (type->isPointerTy())
        return 'j';
    if (type->isFloatTy())
        return 'f';
    if (type->isDoubleTy())
        return 'd';
    if (type->isIntegerTy())
        return type->getIntegerBitWidth() <= 32 ? 'i' : type->getIntegerBitWidth() <= 64 ? 'j' : 0;
    return 0;
}

static Type *type_of(char letter, LLVMContext &context)
{
    switch (letter) {
    case 'i': return Type::getInt32Ty(context);
    case 'j': return Type::getInt64Ty(context);
    case 'f': return Type::getFloatTy(context);
    default:  return Type::getDoubleTy(context);
    }
}

static bool is_integer(char letter) { return letter == 'i' || letter == 'j'; }

// An integer or pointer `value` as the integer or pointer type `wanted`.
static Value *converted(IRBuilder<> &builder, Value *value, Type *wanted, bool is_signed)
{
    Type *have = value->getType();
    if (have == wanted)
        return value;
    if (have->isPointerTy())
        return converted(builder, builder.CreatePtrToInt(value, builder.getInt64Ty()), wanted, is_signed);
    if (wanted->isPointerTy())
        return builder.CreateIntToPtr(converted(builder, value, builder.getInt64Ty(), is_signed), wanted);
    return builder.CreateIntCast(value, wanted, is_signed);
}

// The address a call goes to, if it is a constant: what the JIT makes of a `ccall` by name.
static void *constant_callee(const CallBase &call)
{
    auto *expression = dyn_cast<ConstantExpr>(call.getCalledOperand());
    if (expression == nullptr || expression->getOpcode() != Instruction::IntToPtr)
        return nullptr;
    auto *address = dyn_cast<ConstantInt>(expression->getOperand(0));
    return address == nullptr ? nullptr : (void*)(uintptr_t)address->getZExtValue();
}

static void fit_call(CallInst &call, const whisk_symbol_t &symbol)
{
    LLVMContext &context = call.getContext();
    FunctionType *type = call.getFunctionType();
    StringRef signature(symbol.signature);
    bool variadic = signature.ends_with(".");
    char result = signature[0];
    StringRef parameters = signature.substr(1, signature.size() - 1 - variadic);
    size_t fixed = parameters.size(), passed = call.arg_size();

    Type *declared = type->getReturnType();
    bool wants_result = !declared->isVoidTy();
    if (wants_result && letter_of(declared) == 0)
        return;
    if (wants_result && result != 'v' && letter_of(declared) != result && !(is_integer(letter_of(declared)) && is_integer(result)))
        return;
    if (variadic && passed < fixed)
        return;
    SmallVector<Type*, 8> wanted;
    for (size_t i = 0; i < fixed; i++) {
        if (i >= passed) {
            wanted.push_back(type_of(parameters[i], context));
            continue;
        }
        Type *argument = call.getArgOperand(i)->getType();
        char letter = letter_of(argument);
        if (letter == 0 || (letter != parameters[i] && !(is_integer(letter) && is_integer(parameters[i]))))
            return;
        wanted.push_back(letter == parameters[i] ? argument : type_of(parameters[i], context));
    }
    for (size_t i = fixed; i < passed; i++) {
        if (letter_of(call.getArgOperand(i)->getType()) == 0)
            return;
    }
    Type *wanted_result = result == 'v' ? Type::getVoidTy(context) :
                          wants_result && letter_of(declared) == result ? declared : type_of(result, context);
    FunctionType *fitted_type = FunctionType::get(wanted_result, wanted, variadic);
    if (fitted_type == type && (variadic || passed == fixed))
        return;

    IRBuilder<> builder(&call);
    SmallVector<Value*, 8> arguments;
    for (size_t i = 0; i < fixed; i++)
        arguments.push_back(i < passed ? converted(builder, call.getArgOperand(i), wanted[i], !call.paramHasAttr(i, Attribute::ZExt))
                                       : Constant::getNullValue(wanted[i]));
    if (variadic)
        arguments.append(call.arg_begin() + fixed, call.arg_end());
    SmallVector<OperandBundleDef, 1> bundles;
    call.getOperandBundlesAsDefs(bundles);
    CallInst *fitted = builder.CreateCall(fitted_type, call.getCalledOperand(), arguments, bundles);
    fitted->setCallingConv(call.getCallingConv());
    fitted->setDebugLoc(call.getDebugLoc());
    if (wants_result)
        call.replaceAllUsesWith(result == 'v' ? Constant::getNullValue(declared) : converted(builder, fitted, declared, true));
    call.eraseFromParent();
}

void whisk_fit_foreign_calls(Module &M)
{
    for (Function &F : M) {
        for (BasicBlock &block : F) {
            for (Instruction &instruction : make_early_inc_range(block)) {
                auto *call = dyn_cast<CallInst>(&instruction);
                if (call == nullptr)
                    continue;
                void *address = constant_callee(*call);
                if (address == nullptr)
                    continue;
                // (only functions are found by address; one that Julia compiled is not in the table)
                const whisk_symbol_t *symbol = whisk_symbol_at(address);
                if (symbol != nullptr)
                    fit_call(*call, *symbol);
            }
        }
    }
}
