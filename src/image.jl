# Step 1: have stock Julia compile the program to a system image in bitcode form.

"Where Julia keeps juliac's scripts, if it ships them: Julia 1.12 does."
shipped_juliac_scripts() = joinpath(Sys.BINDIR, Base.DATAROOTDIR, "julia", "juliac")

"""
The directory of juliac's scripts: the build script that runs in its compile process,
and the method patches it applies to Base and the standard libraries when it trims an
image. From Julia 1.13 on they are part of the package JuliaC.
"""
function juliac_scripts()
    shipped = shipped_juliac_scripts()
    isdir(shipped) && return shipped
    juliac = Base.locate_package(Base.identify_package(Whisk, "JuliaC"))
    return joinpath(dirname(juliac), "scripts")
end

"The build script `juliac` runs in its compile process."
juliac_buildscript() = joinpath(juliac_scripts(), "juliac-buildscript.jl")

"The method patches juliac applies to Base and the standard libraries when it trims an image."
juliac_trim_patches() = [joinpath(juliac_scripts(), name) for name in ("juliac-trim-base.jl", "juliac-trim-stdlib.jl")]

"""
The arguments with which juliac's build script compiles `userfile` as a library with
its `Base.@ccallable` functions as entry points: by position for the script Julia 1.12
ships, by name for JuliaC's.
"""
function juliac_arguments(userfile::AbstractString)
    isdir(shipped_juliac_scripts()) && return [userfile, "--output-lib", "true"]
    return ["--scripts-dir", juliac_scripts(), "--source", userfile, "--output-lib", "--compile-ccallable"]
end

# (a type can contain a symbol with line breaks, so a statement can span several lines)
const RECORDED_STATEMENT = r"^precompile\(Tuple\{.*?\}\)$\n?"ms

"""
    fill_package_caches(project)

Precompile the packages of `project`. A process that writes an image does not create a
missing package cache but loads the package from source, which also runs whatever the
package does only while it is precompiled.
"""
function fill_package_caches(project::Union{Nothing,AbstractString})
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    sysimage = unsafe_string(Base.JLOptions().image_file)
    cmd = `$julia --startup-file=no --history-file=no --sysimage=$sysimage`
    project === nothing || (cmd = `$cmd --project=$project`)
    # a package that fails here may be one the program does not use
    run(ignorestatus(`$cmd -e "Base.Precompilation.precompilepkgs()"`))
    return
end

"""
    observe_dispatch(userfile, outdir, warmup; trim = :unsafe, project = Base.active_project()) -> roots

Run the program in `userfile` on the code `warmup` and return the path of a file of
`precompile(Tuple{...})` statements, one per method the run reached by dynamic
dispatch.

The run happens in a Julia process of its own (`buildscript/observe.jl` explains how it
observes, and why not in the compiling process), with the same method patches as the
image when that is trimmed. `warmup` becomes the body of a function that is called
twice. The program must not depend on state of the warm-up: the image is compiled from
the source file alone.
"""
function observe_dispatch(userfile::AbstractString, outdir::AbstractString, warmup::AbstractString;
                          trim::Symbol = :unsafe,
                          project::Union{Nothing,AbstractString} = Base.active_project())
    # absolute: the process that runs the warm-up reads these files from another place
    outdir = mkpath(abspath(outdir))
    warmupfile = joinpath(outdir, "warmup.jl")
    trace = joinpath(outdir, "dispatch-trace.txt")
    roots = joinpath(outdir, "dispatch-roots.jl")
    write(warmupfile, warmup)
    rm(roots; force = true)
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    sysimage = unsafe_string(Base.JLOptions().image_file)
    cmd = `$julia --startup-file=no --history-file=no --optimize=0 --sysimage=$sysimage`
    project === nothing || (cmd = `$cmd --project=$project`)
    program = joinpath(@__DIR__, "buildscript", "observe.jl")
    patches = trim === :no ? String[] : [juliac_trim_patches(); joinpath(@__DIR__, "buildscript", "output.jl")]
    cmd = `$cmd $program $(abspath(userfile)) $warmupfile $patches`
    # The observer writes the trace to its standard error, between whatever the program
    # itself prints there.
    process = run(pipeline(ignorestatus(cmd); stderr = trace))
    output = read(trace, String)
    statements = String[found.match for found in eachmatch(RECORDED_STATEMENT, output)]
    print(stderr, replace(output, RECORDED_STATEMENT => ""))
    success(process) || error("the warm-up run of $userfile failed (its messages are above)")
    compilers = r"Compiler|CodeInfo|CodeInstance|MethodInstance|MethodMatch|JuliaSyntax|JuliaLowering|SSAValue|MethodLookup|InferenceResult|Core\.(PhiNode|PiNode|GotoNode|GotoIfNot|ReturnNode|Binding|Method\b|MethodTable|TypeMap)"
    filter!(statement -> !occursin(compilers, statement), unique!(statements))
    write(roots, join(statements))
    return roots
end

"""
    observe_compilation(userfile, outdir, warmup; project = Base.active_project()) -> roots

Run the program in `userfile` on the code `warmup` and return the path of a file of
`precompile(Tuple{...})` statements, one per method instance Julia compiled for it.

This is the warm-up of an untrimmed image. Such a module can run any code, but only
what was compiled into the image runs as compiled code; the rest is interpreted. The
run happens in a Julia process of its own (`buildscript/compiled.jl`).
"""
function observe_compilation(userfile::AbstractString, outdir::AbstractString, warmup::AbstractString;
                             project::Union{Nothing,AbstractString} = Base.active_project())
    # absolute: the process that runs the warm-up reads these files from another place
    outdir = mkpath(abspath(outdir))
    warmupfile = joinpath(outdir, "warmup.jl")
    roots = joinpath(outdir, "compiled-roots.jl")
    write(warmupfile, warmup)
    rm(roots; force = true)
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    sysimage = unsafe_string(Base.JLOptions().image_file)
    cmd = `$julia --startup-file=no --history-file=no --sysimage=$sysimage --trace-compile=$roots`
    project === nothing || (cmd = `$cmd --project=$project`)
    program = joinpath(@__DIR__, "buildscript", "compiled.jl")
    success(run(ignorestatus(`$cmd $program $(abspath(userfile)) $warmupfile`))) && isfile(roots) ||
        error("the warm-up run of $userfile failed (its messages are above)")
    return roots
end

"Where `emit_image` writes the image's native object files, if asked for them."
native_objects(outdir::AbstractString) = joinpath(outdir, "image.o.a")

"Where `emit_image` lists the source files of the image: the program and what it includes, one path per line."
image_sources(outdir::AbstractString) = joinpath(outdir, "image-sources")

"""
    emit_image(userfile, outdir, runtime; trim = :unsafe, roots = "", fallback = false, native = false,
               project = Base.active_project()) -> archive

Compile `userfile` ahead of time with the running Julia binary and return the path of
the resulting bitcode archive.

This is the compile step of `juliac --output-lib --compile-ccallable`: the program's
`Base.@ccallable` functions are the entry points, and with `trim` everything not
reachable from them is left out of the image. The only difference to `juliac` is the
output kind: unoptimized LLVM bitcode, which is still target-independent enough to be
compiled for wasm. `runtime` tells the compile process which native libraries will
be present (see `buildscript/platform.jl`).

`roots` is a file of `precompile(Tuple{...})` statements naming further methods to
compile. For a trimmed image they are the targets of dynamic calls, which the compiler
cannot find from the entry points ([`observe_dispatch`](@ref)); for an untrimmed one,
whatever should run as compiled code ([`observe_compilation`](@ref)).

With `fallback`, a trimmed image also holds a version for arguments of any type of every
method it uses (`buildscript/generic.jl`), see [`build`](@ref).

With `native` the image is also written as native object files
([`native_objects`](@ref)), to be linked into a system image for the host
([`link_sysimage`](@ref)).

`trim` is `:safe` (reject code with unresolved dynamic calls), `:unsafe` (keep going;
such a call fails at run time unless its target was compiled anyway) or `:no`: the
whole system image, with all method tables and the methods' source.
"""
function emit_image(userfile::AbstractString, outdir::AbstractString, runtime::Runtime;
                    trim::Symbol = :unsafe, roots::AbstractString = "", fallback::Bool = false, native::Bool = false,
                    project::Union{Nothing,AbstractString} = Base.active_project())
    trim in (:safe, :unsafe, :no) || throw(ArgumentError("trim must be :safe, :unsafe or :no, got $(repr(trim))"))
    fallback && trim === :no &&
        throw(ArgumentError("`fallback` is for a trimmed image: one with `trim = :no` interprets what it has no code for"))
    outdir = mkpath(abspath(outdir))
    archive = joinpath(outdir, "image.bc.a")
    rm(archive; force = true)
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    sysimage = unsafe_string(Base.JLOptions().image_file)
    cmd = `$julia --startup-file=no --history-file=no --sysimage=$sysimage
           --output-unopt-bc $archive --output-incremental=no`
    # the same image as native code, written by the same compile so that both forms
    # describe the same serialized heap
    native && (cmd = `$cmd --output-o $(native_objects(outdir))`)
    # A trimmed image is closed: nothing can be compiled or interpreted in it later, so
    # the methods' source and metadata are left out. An untrimmed one keeps them.
    trim === :no || (cmd = `$cmd --strip-ir --strip-metadata --experimental --trim=$trim`)
    project === nothing || (cmd = `$cmd --project=$project`)
    # Whisk's build program wraps juliac's (buildscript/buildscript.jl). It takes the
    # roots, which native symbols the runtime provides, where to list the source
    # files, and whether to add the versions for arguments of any type; then juliac's
    # arguments (source file, output kind, compile ccallables)
    program = joinpath(@__DIR__, "buildscript", "buildscript.jl")
    cmd = `$cmd $program $roots $(joinpath(runtime.dir, "symbols.txt")) $(image_sources(outdir)) $fallback $(juliac_arguments(abspath(userfile)))`
    cmd = addenv(cmd, "WHISK_JULIAC_BUILDSCRIPT" => juliac_buildscript())
    # the compiling process reports its own errors; a thrown ProcessFailedException
    # would only add the command line and environment
    success(run(ignorestatus(cmd))) && isfile(archive) ||
        error("Julia could not compile $userfile to an image (its messages are above)")
    return archive
end
