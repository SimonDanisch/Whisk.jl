# The program Whisk runs in the compiling Julia process (see `emit_image`).
#
# It is juliac's own build script, followed by two steps of Whisk's:
#   - `roots.jl` adds the methods recorded in a warm-up run: as entry points of a
#     trimmed image (what the program reaches by dynamic dispatch), or as methods to
#     compile into an untrimmed one;
#   - `platform.jl` makes the adjustments that describe the wasm runtime instead of
#     the host;
#   - `bitcode.jl` lets an untrimmed image emit the bitcode of packages that are
#     precompiled against it.
# Arguments are the file of recorded dispatch signatures (empty for a program without
# warm-up), the list of symbols the wasm runtime links, and the file to list the
# program's source files in (the files it `include`s, for the caller to know when the
# image is out of date); then juliac's own (the user's source file, the output kind,
# and whether to compile `Base.@ccallable` entry points), which are all its script
# gets to see.
#
# Whisk's two files are loaded first, while the process is still an ordinary Julia:
# juliac's script ends by cutting Base down to what a trimmed image supports.
#
# A process started to produce compiler output has not located its own installation
# yet (juliac's script does that first thing), so the path of juliac's script comes
# from the parent process. juliac's script clears `ARGS` when it is done.
const WHISK_ARGUMENTS = (roots = ARGS[1], runtime_symbols = ARGS[2], sources = ARGS[3])
splice!(ARGS, 1:3)
include(joinpath(@__DIR__, "roots.jl"))
include(joinpath(@__DIR__, "platform.jl"))
include(joinpath(@__DIR__, "bitcode.jl"))
Base.JLOptions().trim == 0 || include(joinpath(@__DIR__, "limits.jl"))
let sources = String[]
    record = (_, path) -> (push!(sources, path); nothing)
    push!(Base.include_callbacks, record)
    include(ENV["WHISK_JULIAC_BUILDSCRIPT"])
    filter!(callback -> callback !== record, Base.include_callbacks)
    write(WHISK_ARGUMENTS.sources, join(unique!(sources), '\n'))
end
# juliac's script replaces `invokelatest` by a plain call, so that the compiler can follow
# it. The warm-up ran with the original one: what it dispatched to is recorded, and a call
# through the replacement would first need a method instance of the replacement itself.
if VERSION >= v"1.13-" && !isempty(WHISK_ARGUMENTS.roots) && Base.JLOptions().trim != 0
    @eval Base const invokelatest = Core.invokelatest
end
if !isempty(WHISK_ARGUMENTS.roots)
    # a trimmed image keeps what is reachable from its entry points; any other image
    # compiles what it is told to
    Base.JLOptions().trim == 0 ? WhiskRoots.add_precompiles(WHISK_ARGUMENTS.roots) :
                                 WhiskRoots.add_entrypoints(WHISK_ARGUMENTS.roots)
end
# An untrimmed image is also used as a native system image, to precompile packages
# against: it adapts itself when it starts, and it can emit their bitcode.
let untrimmed = Base.JLOptions().trim == 0
    WhiskPlatform.adapt!(WHISK_ARGUMENTS.runtime_symbols, untrimmed)
    untrimmed || include(joinpath(@__DIR__, "output.jl"))
    untrimmed && WhiskBitcode.patch!()
end
if Base.JLOptions().trim != 0 && isdefined(Base.Compiler, :_entrypoint_mis)
    include(joinpath(@__DIR__, "skipped.jl"))
    include(joinpath(@__DIR__, "foreign.jl"))
    include(joinpath(@__DIR__, "unseen.jl"))
    include(joinpath(@__DIR__, "generic.jl"))
    WhiskForeign.load_symbols!(WHISK_ARGUMENTS.runtime_symbols)
    WhiskSkipped.add_entrypoints!()
    let generic = WhiskGeneric.add_entrypoints!()
        WhiskSkipped.add_entrypoints!()
        WhiskUnseen.report(WhiskSkipped.collected(Any[Base.Compiler._entrypoint_mis...]), Main)
        WhiskGeneric.add_stubs!(generic)
    end
end
