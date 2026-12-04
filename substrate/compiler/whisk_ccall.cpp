// whisk_ccall.cpp — foreign calls of code that is compiled in the module.
//
// A `ccall` states the C types by hand, and the JIT turns the name into the address of
// the function, which is then called with the stated type; code for a package image
// calls the function by its name (the patch of ccall.cpp). A wasm call must agree
// exactly with the type of its callee, where native calling conventions forgive an
// `int` result declared as `Int`, a result that is ignored, or an argument too many.
// The module's symbol table records the type of every C function (src/whisk_symbols.h),
// so each call of a known address or name is checked against it, and the differences
// that are harmless natively are converted at the call site:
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

// The C function a declaration of `M` names, if the module has it: how code for an
// image calls one (the patch of ccall.cpp), and Julia's code generator calls the runtime.
// The symbol table also has the functions Julia compiled into the module's images, by
// the names compiled code calls them (`jlsys_*`). Those that take the task as
// `swiftself` are not C functions: the backend gives them parameters of its own, which
// their signatures show. Their calls (not always their declarations) say `swiftcc`, and
// they are called as declared.
static bool c_calls_only(const Function &F)
{
    for (const User *user : F.users()) {
        auto *call = dyn_cast<CallBase>(user);
        if (call != nullptr && call->getCallingConv() != CallingConv::C)
            return false;
    }
    return F.getCallingConv() == CallingConv::C;
}

static const whisk_symbol_t *named_function(const Function &F)
{
    if (!F.isDeclaration() || F.isIntrinsic() || !c_calls_only(F))
        return nullptr;
    const whisk_symbol_t *symbol = whisk_find_symbol(F.getName().str().c_str());
    return symbol != nullptr && symbol->signature != nullptr ? symbol : nullptr;
}

// The type of a C function as its signature in the symbol table gives it.
static FunctionType *declared_type(const whisk_symbol_t &symbol, LLVMContext &context)
{
    StringRef signature(symbol.signature);
    bool variadic = signature.ends_with(".");
    StringRef parameters = signature.substr(1, signature.size() - 1 - variadic);
    SmallVector<Type*, 8> types;
    for (char letter : parameters)
        types.push_back(type_of(letter, context));
    Type *result = signature[0] == 'v' ? Type::getVoidTy(context) : type_of(signature[0], context);
    return FunctionType::get(result, types, variadic);
}

// The wasm type a function type lowers to, as the letters of a signature.
static std::string letters_of(FunctionType *type)
{
    std::string letters(1, type->getReturnType()->isVoidTy() ? 'v' : letter_of(type->getReturnType()));
    for (Type *parameter : type->params())
        letters += letter_of(parameter);
    if (type->isVarArg())
        letters += '.';
    return letters;
}

void whisk_fit_foreign_calls(Module &M)
{
    for (Function &F : M) {
        for (BasicBlock &block : F) {
            for (Instruction &instruction : make_early_inc_range(block)) {
                auto *call = dyn_cast<CallInst>(&instruction);
                if (call == nullptr)
                    continue;
                if (auto *callee = dyn_cast<Function>(call->getCalledOperand())) {
                    if (const whisk_symbol_t *symbol = named_function(*callee))
                        fit_call(*call, *symbol);
                    continue;
                }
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
    // A declaration becomes an import of the function's own type: one declared as
    // something else (by a `ccall`, which states its types by hand) is declared again.
    // The calls fitted above now agree with it; the backend adapts any that differ only
    // in pointers that are integers.
    for (Function &F : make_early_inc_range(M)) {
        const whisk_symbol_t *symbol = named_function(F);
        if (symbol == nullptr)
            continue;
        std::string letters = letters_of(F.getFunctionType());
        // (a declaration with a type that is not one wasm value, a struct, is left as it is)
        if (letters == symbol->signature || letters.find('\0') != std::string::npos)
            continue;
        Function *declaration = Function::Create(declared_type(*symbol, M.getContext()), F.getLinkage(), "", M);
        declaration->setCallingConv(F.getCallingConv());
        declaration->takeName(&F);
        F.replaceAllUsesWith(declaration);
        F.eraseFromParent();
    }
}
