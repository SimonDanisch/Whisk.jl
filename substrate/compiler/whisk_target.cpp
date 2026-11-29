// whisk_target.cpp — the C++ half of the "processor" interface (natively processor.cpp):
// the target Julia's code generator hands to LLVM. The C half is src/whisk_processor.c.
#include <llvm/ADT/SmallVector.h>
#include <llvm/ADT/StringExtras.h>
#include "julia.h"
#include "julia_internal.h"
#include "processor.h"
#include "whisk_cpu.h"

bool jl_processor_print_help = false;

extern "C" JL_DLLEXPORT std::pair<std::string, llvm::SmallVector<std::string, 0>>
jl_get_llvm_target(const char *cpu_target, bool imaging, uint32_t &flags)
{
    (void)cpu_target; (void)imaging;
    flags = 0;
    llvm::SmallVector<std::string, 0> features;
    for (llvm::StringRef feature : llvm::split(WHISK_CPU_FEATURES, ','))
        features.push_back(feature.str());
    return std::make_pair(std::string(WHISK_CPU_NAME), std::move(features));
}

extern "C" JL_DLLEXPORT const std::pair<std::string, std::string> &jl_get_llvm_disasm_target(void)
{
    static const std::pair<std::string, std::string> target{WHISK_CPU_NAME, WHISK_CPU_FEATURES};
    return target;
}

// One target and no clones of any function for another.
extern "C" JL_DLLEXPORT llvm::SmallVector<jl_target_spec_t, 0> jl_get_llvm_clone_targets(const char *cpu_target)
{
    (void)cpu_target;
    llvm::SmallVector<jl_target_spec_t, 0> targets;
    jl_target_spec_t target;
    target.cpu_name = WHISK_CPU_NAME;
    target.cpu_features = WHISK_CPU_FEATURES;
    target.flags = 0;
    target.base = 0;
    targets.push_back(std::move(target));
    return targets;
}
