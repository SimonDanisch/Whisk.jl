# `Float16` for a backend that cannot freeze one.
#
# WebAssembly has no 16-bit floating point type. LLVM's backend computes `half` values
# as `float` and rounds the result, which is what Julia expects of a `Float16`. One
# operation is missing from that scheme up to LLVM 20: `freeze`. An IR `freeze` of a
# `half` stops the compiler ("Do not know how to promote this operator's result"), and
# from LLVM 19 on the backend also makes up freezes of its own and moves them towards
# the operands: `select i1 %a, i1 false, i1 %b` becomes `and %a, freeze(%b)`, and for
# `%b = fcmp half %x, %y` the freeze ends up on `%x`. Any function that compares a
# `Float16` and combines the result with another condition can hit that.
#
# So before the backend sees a module, its `half` computations are written the way the
# backend would do them, with the conversions as calls of small functions that are not
# inlined (`whisk.f16.*`). A freeze stops at the result of a call, which is a `float` or
# an integer, and a `half` value is then only ever moved: loaded, stored, selected,
# passed and returned.

"Whether a value of `type` holds a `half`: itself, as a vector element, or in an aggregate."
holds_half(type::LLVM.LLVMType) = type == LLVM.HalfType()
holds_half(type::LLVM.VectorType) = holds_half(eltype(type))
holds_half(type::LLVM.ArrayType) = holds_half(eltype(type))
holds_half(type::LLVM.StructType) = any(holds_half, LLVM.elements(type))

"""
The function `name` of `mod` that turns its one argument into a value of type
`result`, as `convert!(builder, argument)` says. It is never inlined, which is the
point of it (see the top of this file), and has no effects, so that equal calls are
still merged.
"""
function conversion!(convert!, mod::LLVM.Module, name::String, result::LLVM.LLVMType, parameter::LLVM.LLVMType)
    haskey(functions(mod), name) && return functions(mod)[name]
    f = LLVM.Function(mod, name, LLVM.FunctionType(result, [parameter]))
    linkage!(f, LLVM.API.LLVMInternalLinkage)
    for attribute in ("noinline", "nounwind", "willreturn", "memory")       # memory(none)
        push!(function_attributes(f), EnumAttribute(attribute, 0))
    end
    @dispose builder = IRBuilder() begin
        position!(builder, BasicBlock(f, "entry"))
        ret!(builder, convert!(builder, only(parameters(f))))
    end
    return f
end

function converted!(convert!, builder::IRBuilder, name::String, result::LLVM.LLVMType, value::LLVM.Value)
    f = conversion!(convert!, LLVM.parent(LLVM.parent(position(builder))), name, result, value_type(value))
    return call!(builder, function_type(f), f, [value])
end

"The `half` `value` as the `float` of the same value."
function widened!(builder::IRBuilder, value::LLVM.Value)
    # a constant is folded
    value isa LLVM.Constant && return fpext!(builder, value, LLVM.FloatType())
    return converted!((b, x) -> fpext!(b, x, LLVM.FloatType()), builder, "whisk.f16.float", LLVM.FloatType(), value)
end

"`value`, a `float` or a `double`, rounded to a `half`."
function rounded!(builder::IRBuilder, value::LLVM.Value)
    name = value_type(value) == LLVM.FloatType() ? "whisk.f16.round" : "whisk.f16.round64"
    return converted!((b, x) -> fptrunc!(b, x, LLVM.HalfType()), builder, name, LLVM.HalfType(), value)
end

"The bits of the `half` `value`."
bits!(builder::IRBuilder, value::LLVM.Value) =
    converted!((b, x) -> bitcast!(b, x, LLVM.Int16Type()), builder, "whisk.f16.bits", LLVM.Int16Type(), value)

"The `half` that has the bits `value`."
from_bits!(builder::IRBuilder, value::LLVM.Value) =
    converted!((b, x) -> bitcast!(b, x, LLVM.HalfType()), builder, "whisk.f16.frombits", LLVM.HalfType(), value)

"""
    soften_float16!(mod) -> count

Rewrite every computation of `mod` on a `half` so that it happens on a `float` or on
the bits, with the conversions made by calls (see the top of this file). The results
are the ones the backend's own lowering gives: an operation is carried out in `float`
and rounded once. A vector of `half` is computed one element after the other.
"""
function soften_float16!(mod::LLVM.Module)
    count = 0
    for f in collect(functions(mod))
        startswith(name(f), "whisk.f16.") && continue
        for block in blocks(f), instruction in collect(instructions(block))
            replacement = @dispose builder = IRBuilder() begin
                position!(builder, instruction)
                softened!(builder, instruction)
            end
            replacement === nothing && continue
            replace_uses!(instruction, replacement)
            erase!(instruction)
            count += 1
        end
    end
    return count
end

"The type of one element of a vector type; any other type itself."
lane_type(type::LLVM.LLVMType) = type
lane_type(type::LLVM.VectorType) = eltype(type)

"""
    lanewise!(compute!, builder, type, values...)

The value of type `type` that `compute!(parts...)` gives for `values`: for scalars
directly, for vectors element by element, where a scalar among `values` is the same
for every element.
"""
function lanewise!(compute!, builder::IRBuilder, type::LLVM.LLVMType, values::LLVM.Value...)
    type isa LLVM.VectorType || return compute!(values...)
    index(lane) = ConstantInt(LLVM.Int32Type(), lane)
    result = LLVM.PoisonValue(type)
    for lane in 0:length(type)-1
        parts = [value_type(value) isa LLVM.VectorType ? extract_element!(builder, value, index(lane)) : value
                 for value in values]
        result = insert_element!(builder, result, compute!(parts...), index(lane))
    end
    return result
end

"What replaces `instruction`, built at its place, or `nothing` if it can stay as it is."
softened!(::IRBuilder, ::LLVM.Instruction) = nothing

function softened!(builder::IRBuilder, instruction::Union{LLVM.FAddInst,LLVM.FSubInst,LLVM.FMulInst,LLVM.FDivInst,LLVM.FRemInst})
    type = value_type(instruction)
    holds_half(type) || return nothing
    return lanewise!(builder, type, operands(instruction)...) do left, right
        rounded!(builder, binop!(builder, LLVM.opcode(instruction), widened!(builder, left), widened!(builder, right)))
    end
end

function softened!(builder::IRBuilder, instruction::LLVM.FNegInst)
    type = value_type(instruction)
    holds_half(type) || return nothing
    return lanewise!(builder, type, operands(instruction)[1]) do value
        rounded!(builder, fneg!(builder, widened!(builder, value)))
    end
end

function softened!(builder::IRBuilder, instruction::LLVM.FCmpInst)
    left, right = operands(instruction)
    holds_half(value_type(left)) || return nothing
    return lanewise!(builder, value_type(instruction), left, right) do a, b
        fcmp!(builder, LLVM.predicate(instruction), widened!(builder, a), widened!(builder, b))
    end
end

function softened!(builder::IRBuilder, instruction::LLVM.FPExtInst)
    value = operands(instruction)[1]
    holds_half(value_type(value)) || return nothing
    type = value_type(instruction)
    return lanewise!(builder, type, value) do part
        wide = widened!(builder, part)
        lane_type(type) == LLVM.FloatType() ? wide : fpext!(builder, wide, lane_type(type))
    end
end

function softened!(builder::IRBuilder, instruction::LLVM.FPTruncInst)
    type = value_type(instruction)
    holds_half(type) || return nothing
    return lanewise!(part -> rounded!(builder, part), builder, type, operands(instruction)[1])
end

# An integer goes through `double`, which holds every integer that is not too large
# for a `Float16` anyway, so the result is rounded once.
function softened!(builder::IRBuilder, instruction::Union{LLVM.SIToFPInst,LLVM.UIToFPInst})
    type = value_type(instruction)
    holds_half(type) || return nothing
    return lanewise!(builder, type, operands(instruction)[1]) do part
        rounded!(builder, cast!(builder, LLVM.opcode(instruction), part, LLVM.DoubleType()))
    end
end

function softened!(builder::IRBuilder, instruction::Union{LLVM.FPToSIInst,LLVM.FPToUIInst})
    value = operands(instruction)[1]
    holds_half(value_type(value)) || return nothing
    type = value_type(instruction)
    return lanewise!(builder, type, value) do part
        cast!(builder, LLVM.opcode(instruction), widened!(builder, part), lane_type(type))
    end
end

# A `half` is its 16 bits, element for element; between those and any other type the
# bits are reinterpreted as before (`<32 x half>` as `<8 x i64>`, for instance).
function softened!(builder::IRBuilder, instruction::LLVM.BitCastInst)
    value = operands(instruction)[1]
    from, to = value_type(value), value_type(instruction)
    holds_half(from) || holds_half(to) || return nothing
    as_bits(type) = type isa LLVM.VectorType ? LLVM.VectorType(LLVM.Int16Type(), length(type)) : LLVM.Int16Type()
    holds_half(from) && (value = lanewise!(part -> bits!(builder, part), builder, as_bits(from), value))
    holds_half(to) || return value_type(value) == to ? value : bitcast!(builder, value, to)
    value_type(value) == as_bits(to) || (value = bitcast!(builder, value, as_bits(to)))
    return lanewise!(part -> from_bits!(builder, part), builder, to, value)
end

"`value` with every part of it frozen; a `half` through its bits."
function frozen!(builder::IRBuilder, value::LLVM.Value)
    type = value_type(value)
    freeze!(part) = LLVM.Instruction(LLVM.API.LLVMBuildFreeze(builder, part, ""))
    type == LLVM.HalfType() && return from_bits!(builder, freeze!(bits!(builder, value)))
    holds_half(type) || return freeze!(value)
    type isa LLVM.VectorType && return lanewise!(part -> frozen!(builder, part), builder, type, value)
    parts = type isa LLVM.StructType ? length(LLVM.elements(type)) : length(type)
    result = LLVM.PoisonValue(type)
    for index in 0:parts-1
        result = insert_value!(builder, result, frozen!(builder, extract_value!(builder, value, index)), index)
    end
    return result
end

function softened!(builder::IRBuilder, instruction::LLVM.FreezeInst)
    holds_half(value_type(instruction)) || return nothing
    return frozen!(builder, operands(instruction)[1])
end

"""
The intrinsics on a `half` whose result is the rounded result of the same intrinsic
on the `float`: those that are exact, or rounded correctly, in the wider type.
"""
const WIDENED_INTRINSICS = ("llvm.fabs", "llvm.copysign", "llvm.sqrt", "llvm.fma", "llvm.fmuladd", "llvm.floor",
                            "llvm.ceil", "llvm.trunc", "llvm.rint", "llvm.nearbyint", "llvm.round", "llvm.roundeven",
                            "llvm.minnum", "llvm.maxnum", "llvm.minimum", "llvm.maximum", "llvm.powi")

function softened!(builder::IRBuilder, instruction::LLVM.CallInst)
    callee = LLVM.called_operand(instruction)
    callee isa LLVM.Function && LLVM.isintrinsic(callee) || return nothing
    arguments = collect(LLVM.arguments(instruction))
    # an intrinsic on a `half` takes one as its first argument
    isempty(arguments) && return nothing
    holds_half(value_type(first(arguments))) && !(value_type(first(arguments)) isa LLVM.StructType) || return nothing
    intrinsic = replace(name(callee), r"\.(v\d+)?f16(\.i\d+)?$" => "")
    intrinsic == "llvm.is.fpclass" || intrinsic in WIDENED_INTRINSICS ||
        error("Whisk has no way yet to compile the intrinsic $(name(callee)) on a Float16 for WebAssembly")
    mod = LLVM.parent(LLVM.parent(LLVM.parent(instruction)))
    return lanewise!(builder, value_type(instruction), arguments...) do parts...
        intrinsic == "llvm.is.fpclass" && return float16_class!(builder, parts[1], parts[2])
        float = LLVM.FloatType()
        # overloaded on the floating point type and, for powi, on the exponent's
        overloads = intrinsic == "llvm.powi" ? [float, value_type(parts[2])] : [float]
        widened = LLVM.Function(mod, LLVM.Intrinsic(intrinsic), overloads)
        wide = [value_type(part) == LLVM.HalfType() ? widened!(builder, part) : part for part in parts]
        rounded!(builder, call!(builder, function_type(widened), widened, wide))
    end
end

"""
`llvm.is.fpclass` for the `half` `value`, read from its bits: as a `float` a
subnormal `Float16` is a normal number, and a signaling NaN may have become quiet.
`mask` selects the classes as the intrinsic defines them, from bit 0 on: signaling
NaN, quiet NaN, then -Inf, negative normal, negative subnormal, -0, +0, positive
subnormal, positive normal, +Inf.
"""
function float16_class!(builder::IRBuilder, value::LLVM.Value, mask::LLVM.Value)
    i16, i32 = LLVM.Int16Type(), LLVM.Int32Type()
    constant(number) = ConstantInt(i16, number)
    bits = bits!(builder, value)
    exponent = and!(builder, lshr!(builder, bits, constant(10)), constant(0x1f))
    fraction = and!(builder, bits, constant(0x03ff))
    negative = icmp!(builder, LLVM.API.LLVMIntNE, and!(builder, bits, constant(0x8000)), constant(0))
    largest = icmp!(builder, LLVM.API.LLVMIntEQ, exponent, constant(0x1f))
    smallest = icmp!(builder, LLVM.API.LLVMIntEQ, exponent, constant(0))
    no_fraction = icmp!(builder, LLVM.API.LLVMIntEQ, fraction, constant(0))
    quiet = icmp!(builder, LLVM.API.LLVMIntNE, and!(builder, bits, constant(0x0200)), constant(0))
    class(number) = ConstantInt(i32, number)
    # the class of a number with the sign `negative`: its bit when negative, when positive
    signed(when_negative, when_positive) = select!(builder, negative, class(when_negative), class(when_positive))
    finite = select!(builder, smallest,
                     select!(builder, no_fraction, signed(1 << 5, 1 << 6), signed(1 << 4, 1 << 7)),
                     signed(1 << 3, 1 << 8))
    special = select!(builder, no_fraction, signed(1 << 2, 1 << 9),
                      select!(builder, quiet, class(1 << 1), class(1 << 0)))
    found = select!(builder, largest, special, finite)
    return icmp!(builder, LLVM.API.LLVMIntNE, and!(builder, found, mask), class(0))
end
