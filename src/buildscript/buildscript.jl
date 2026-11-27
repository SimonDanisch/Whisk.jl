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
# Arguments are juliac's (the user's source file, the output kind, and whether to
# compile `Base.@ccallable` entry points), followed by the file of recorded dispatch
# signatures (empty for a program without warm-up) and the list of symbols the wasm
# runtime links.
#
# Whisk's two files are loaded first, while the process is still an ordinary Julia:
# juliac's script ends by cutting Base down to what a trimmed image supports.
#
# A process started to produce compiler output has not located its own installation
# yet (juliac's script does that first thing), so the path of juliac's script comes
# from the parent process. juliac's script clears `ARGS` when it is done.
const WHISK_ARGUMENTS = (roots = ARGS[4], runtime_symbols = ARGS[5])
include(joinpath(@__DIR__, "roots.jl"))
include(joinpath(@__DIR__, "platform.jl"))
include(joinpath(@__DIR__, "bitcode.jl"))
include(ENV["WHISK_JULIAC_BUILDSCRIPT"])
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
    untrimmed && WhiskBitcode.patch!()
end
