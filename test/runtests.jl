# Every test compiles a Julia program to WebAssembly, runs it under node (Electron's,
# `Whisk.node()`) and compares
# what it computes with the same code run natively.

using Test, Whisk
using LLVM: LLVM, @dispose
using SHA: sha256
import TOML

"""
    run_exports(wasm, calls) -> Vector{String}

Call exported functions of the module `wasm` under node, one after the other in one
instance, and return what each returned. A call is written as for `test/run.mjs`:
`"name"`, `"name:1,2"`, or `"name:1,2->N"` for the `N` Float64 values at the returned
address. With `lazy` the first call starts the Julia runtime. With `async` the calls
are made through `julia.async`, which lets them switch Julia tasks and wait for events.
"""
function run_exports(wasm::AbstractString, calls::Vector{String}; lazy::Bool = false, async::Bool = false)
    node = Whisk.node()
    mode = lazy ? ["--lazy"] : async ? ["--async"] : String[]
    lines = readlines(`$node $(joinpath(@__DIR__, "run.mjs")) $mode $wasm $calls`)
    return String[split(line, '\t')[2] for line in lines]
end

"Undo JavaScript's `encodeURIComponent`."
function percent_decode(text::AbstractString)
    bytes = UInt8[]
    units = codeunits(text)
    index = 1
    while index <= length(units)
        if units[index] == UInt8('%')
            push!(bytes, parse(UInt8, String(units[index+1:index+2]); base = 16))
            index += 3
        else
            push!(bytes, units[index])
            index += 1
        end
    end
    return String(bytes)
end

"Load `file` natively, into a module of its own."
function native_module(file::AbstractString)
    mod = Core.eval(Main, :(module $(gensym(:Native)) end))
    Base.include(mod, file)
    return mod
end

native_call(mod::Module, name::AbstractString, args...) = Base.invokelatest(getglobal(mod, Symbol(name)), args...)

# A build directory is large (over a gigabyte for an untrimmed image), and Julia removes
# a temporary directory only when it exits. All builds go below one directory that is
# removed when the tests are done, so that repeated runs in one session do not add up.
# (At top level rather than in a function: the tests load code and use it right away.)
scratch = mktempdir()
try
    @testset "Whisk" begin
        @testset "wasm signatures" begin
            signature = parse(Whisk.WasmSignature, "(i64,i32,f64)->(i32)")
            @test signature == Whisk.WasmSignature([:i64, :i32, :f64], [:i32])
            @test parse(Whisk.WasmSignature, string(signature)) == signature
            @test parse(Whisk.WasmSignature, "()->()") == Whisk.WasmSignature(Symbol[], Symbol[])
            symbols = Whisk.Runtime().symbols
            # one function per C type class, and a data symbol
            @test symbols["memchr"] == Whisk.WasmSignature([:i64, :i32, :i64], [:i64])
            @test symbols["cblas_ddot64_"] == Whisk.WasmSignature(fill(:i64, 5), [:f64])
            @test symbols["jl_options"] === nothing
            @test symbols["whisk_js_function"] == Whisk.WasmSignature([:i64, :i64], [:i32])
            @test symbols["whisk_js_call"] == Whisk.WasmSignature([:i32, :i64, :i64], [:f64])
        end

        @testset "alignment of the image's constant data" begin
            image(objects_size, padding) = UInt8[reinterpret(UInt8, UInt64[objects_size]); fill(0x01, objects_size);
                                                 reinterpret(UInt8, UInt64[3]); zeros(UInt8, padding); [0x02, 0x03, 0x04]]
            @test Whisk.realign_image(image(24, 88), 128, 64) == [image(24, 24); zeros(UInt8, 64)]
            @test Whisk.realign_image(image(80, 32), 128, 64) == image(80, 32)
        end

        @testset "C callbacks of closures" begin
            object = @dispose ctx = LLVM.Context() begin
                mod = parse(LLVM.Module, """
                    declare void @llvm.init.trampoline(ptr, ptr, ptr)
                    declare ptr @llvm.adjust.trampoline(ptr)
                    declare void @llvm.clear_cache(ptr, ptr)
                    define void @callback(ptr %argument, ptr nest %closure) {
                      ret void
                    }
                    define ptr @create(ptr %memory, ptr %closure) {
                      call void @llvm.init.trampoline(ptr %memory, ptr @callback, ptr %closure)
                      call void @llvm.clear_cache(ptr %memory, ptr %memory)
                      %function = call ptr @llvm.adjust.trampoline(ptr %memory)
                      ret ptr %function
                    }""")
                @test Whisk.refuse_trampolines!(mod) == 3
                @test occursin("call void @ijl_error", string(mod.functions["create"]))
                target = Whisk.WasmTarget()
                mod.triple = target.triple
                convert(Vector{UInt8}, LLVM.emit(Whisk.machine(target), mod, LLVM.API.LLVMObjectFile))
            end
            @test object[1:4] == b"\0asm"
        end

        @testset "calling a host JavaScript function" begin
            directory = mktempdir(scratch)
            source = joinpath(directory, "host-functions.jl")
            write(source, """
                Base.@ccallable function call_javascript()::Float64
                    name = "double"
                    index = ccall(:whisk_js_function, Int32, (Cstring, Csize_t), name, sizeof(name))
                    argument = Ref(21.0)
                    return ccall(:whisk_js_call, Float64, (Int32, Ref{Float64}, Csize_t), index, argument, 1)
                end
                """)
            wasm = Whisk.build(source, directory; exports = ["call_javascript"])
            script = joinpath(@__DIR__, "host-functions.mjs")
            @test success(`$(Whisk.node()) $script $wasm`)
        end

        # The environment a module is published with names what the module can load and
    # nothing else of the project it was built in.
    @testset "the module's environment" begin
        directory = mktempdir(scratch)
        depot = mktempdir(scratch)
        Whisk.stage_environment(directory, Base.active_project(), Whisk.PackageImage[], depot)
        manifest = TOML.parsefile(joinpath(directory, "Manifest.toml"))
        entries = [entry for entries in values(manifest["deps"]) for entry in entries]
        # without package images: the standard libraries, which have no source tree
        @test haskey(manifest["deps"], "Dates")
        @test !any(entry -> haskey(entry, "path") || haskey(entry, "git-tree-sha1"), entries)
        uuids = Set(entry["uuid"] for entry in entries)
        @test all(in(uuids), values(TOML.parsefile(joinpath(directory, "Project.toml"))["deps"]))

        # A package under development is in the module where its sources are: at its
        # own path, or, if that is in a depot (`~/.julia/dev`), in the module's depot.
        project = mktempdir(scratch)
        outside = joinpath(mktempdir(scratch), "Outside")
        inside = joinpath(depot, "dev", "Inside")
        ids = Dict("Outside" => "0b0c6f6e-5d4f-4d0c-9a39-2f6a1c7b9e01", "Inside" => "5e1f0a77-6c2b-4b9d-8e44-9d3c2a1b7f02")
        write(joinpath(project, "Project.toml"), sprint(io -> TOML.print(io, Dict("deps" => ids))))
        write(joinpath(project, "Manifest.toml"), sprint(io -> TOML.print(io, Dict(
            "manifest_format" => "2.0",
            "deps" => Dict(name => [Dict("uuid" => ids[name], "path" => path, "version" => "0.1.0")]
                           for (name, path) in ("Outside" => outside, "Inside" => inside))))))
        images = [Whisk.PackageImage(Base.PkgId(Base.UUID(uuid), name), "", "") for (name, uuid) in ids]
        Whisk.stage_environment(directory, joinpath(project, "Project.toml"), images, depot)
        staged = TOML.parsefile(joinpath(directory, "Manifest.toml"))["deps"]
        @test only(staged["Outside"])["path"] == outside
        @test only(staged["Inside"])["path"] == "/.julia/dev/Inside"
        # no preferences in the project: none in the module
        @test !isfile(joinpath(directory, "LocalPreferences.toml"))

        # The preferences a project gives its packages go into the module: an image is
        # only loaded where its package has the preferences it was compiled with. Those
        # of the file next to the project are over those of the project itself, and
        # what is said about a package that is not in the module stays out.
        write(joinpath(project, "Project.toml"), sprint(io -> TOML.print(io, Dict(
            "deps" => ids, "preferences" => Dict("Outside" => Dict("workload" => true, "level" => 1))))))
        write(joinpath(project, "LocalPreferences.toml"), sprint(io -> TOML.print(io, Dict(
            "Outside" => Dict("workload" => false), "Elsewhere" => Dict("flag" => true)))))
        Whisk.stage_environment(directory, joinpath(project, "Project.toml"), images, depot)
        @test TOML.parsefile(joinpath(directory, "LocalPreferences.toml")) ==
              Dict("Outside" => Dict("workload" => false, "level" => 1))
    end

    # A file for a static host: compressed, in parts, and put together by the loader.
    @testset "files in parts" begin
        directory = mktempdir(scratch)
        original = joinpath(directory, "data.bin")
        # compressible and not: text, then noise
        write(original, [codeunits(repeat("Julia in the browser. ", 20_000)); rand(UInt8, 300_000)])
        site = mktempdir(scratch)
        list = publish(original, site; part_size = 100_000)
        names = filter(startswith("data.bin.gz."), readdir(site))
        @test length(names) > 3
        @test all(name -> filesize(joinpath(site, name)) <= 100_000, names)
        node = Whisk.node()
        fields = split(readchomp(`$node $(joinpath(@__DIR__, "parts.mjs")) $site $(basename(list))`), '\t')
        @test parse(Int, fields[1]) == filesize(original)
        @test fields[2] == bytes2hex(open(sha256, original))
        # the download reported every byte that travelled
        @test fields[3] == fields[4] == string(sum(name -> filesize(joinpath(site, name)), names))
        # a file that is published again as it is, in the same way, is not compressed
        # again; it is when one of its parts has gone, or when it is wanted in another way
        written = mtime.(joinpath.(site, names))
        @test publish(original, site; part_size = 100_000) == list
        @test mtime.(joinpath.(site, names)) == written
        @test Whisk.listed_parts(list) == [name => filesize(joinpath(site, name)) for name in names]
        rm(joinpath(site, names[1]))
        publish(original, site; part_size = 100_000)
        @test isfile(joinpath(site, names[1]))
        publish(original, site; part_size = 150_000)
        @test length(filter(startswith("data.bin.gz."), readdir(site))) < length(names)
        publish(original, site; part_size = 100_000)
        @test filter(startswith("data.bin.gz."), readdir(site)) == names
        # the list names every part with its hash, which the loader holds a download to
        hashes = [found[1] for found in eachmatch(r"\"hash\": \"([0-9a-f]{64})\"", read(list, String))]
        @test hashes == [bytes2hex(open(sha256, joinpath(site, name))) for name in names]
        changed = joinpath(site, names[2])
        content = read(changed)
        content[1] = ~content[1]
        write(changed, content)
        @test !success(pipeline(ignorestatus(`$node $(joinpath(@__DIR__, "parts.mjs")) $site $(basename(list))`); stderr = devnull))
        # parts that are compressed on their own: read in order, or each put to its place
        content[1] = ~content[1]
        write(changed, content)
        apart = publish(original, site; part_size = 100_000, apart = true)
        pieces = filter(startswith("data.bin.zz."), readdir(site))
        @test length(pieces) > 3 && isempty(filter(startswith("data.bin.gz."), readdir(site)))
        @test all(name -> filesize(joinpath(site, name)) <= 100_000, pieces)
        @testset "parts apart, $(isempty(how) ? "in order" : "each to its place")" for how in ("", "into")
            fields = split(readchomp(`$node $(joinpath(@__DIR__, "parts.mjs")) $site $(basename(apart)) $(isempty(how) ? String[] : [how])`), '\t')
            @test parse(Int, fields[1]) == filesize(original)
            @test fields[2] == bytes2hex(open(sha256, original))
            @test fields[3] == fields[4] == string(sum(name -> filesize(joinpath(site, name)), pieces))
            # A server that once answers 503, ends the connection or goes silent, for the
            # list and for every part, delays the download and changes nothing else: each
            # file is asked for a second time. One that never serves a part ends it.
            download(trouble) = pipeline(ignorestatus(`$node $(joinpath(@__DIR__, "parts.mjs")) $site $(basename(apart)) $(isempty(how) ? String[] : [how]) $trouble`); stderr = devnull)
            @test fields[5] == "1"
            @test split(readchomp(download("flaky")), '\t') == [fields[1:4]; "2"]
            @test !success(download("broken"))
        end
        # publishing a smaller file again leaves no parts of the larger one behind
        write(original, "small")
        publish(original, site; part_size = 100_000)
        @test filter(startswith("data.bin.gz."), readdir(site)) == ["data.bin.gz.000"]
    end

    # Julia keeps several cache files of a package, for different versions of what it
    # depends on, and a build links the bitcode that belongs to the one Julia loads.
    @testset "bitcode kept by cache file" begin
        depot, bitcode = mktempdir(scratch), mktempdir(scratch)
        compiled = mkpath(joinpath(depot, "compiled", "v$(VERSION.major).$(VERSION.minor)", "Example"))
        library = Libc.Libdl.dlext
        for stem in ("abcde_11111", "abcde_22222"), extension in ("ji", library)
            write(joinpath(compiled, "$stem.$extension"), "image")
        end
        kept = Whisk.bitcode_archive(bitcode, joinpath(compiled, "abcde_11111.ji"))
        @test kept == joinpath(bitcode, "Example", "abcde_11111.bc.a")
        mkpath(dirname(kept))
        write(kept, "bitcode")
        # of a cache file that is gone, and as an earlier Whisk kept it (by package)
        write(joinpath(bitcode, "Example", "abcde_00000.bc.a"), "bitcode")
        write(joinpath(bitcode, "Example-7876af07-990d-54b4-ab0e-23690620f79a.bc.a"), "bitcode")
        Whisk.drop_images_without_bitcode(depot, bitcode)
        # the image without bitcode is gone (Julia compiles it again), and so is bitcode without an image
        @test sort(readdir(compiled)) == sort(["abcde_11111.ji", "abcde_11111.$library"])
        @test readdir(bitcode) == ["Example"]
        @test readdir(joinpath(bitcode, "Example")) == ["abcde_11111.bc.a"]
    end

    @testset "kernels" begin
            file = joinpath(@__DIR__, "kernel_userfile.jl")
            names = ["test_k" * lpad(index, 2, '0') for index in 1:14]
            wasm = Whisk.build(file, mktempdir(scratch); exports = names, warmup = join(names .* "()", "; "))
            native = native_module(file)
            results = run_exports(wasm, names)
            @testset "$name" for (name, result) in zip(names, results)
                if name == "test_k03"
                    # `sum` may add its numbers in any order (`@simd`), and each side takes
                    # the order its vectorizer chose: the last digits differ
                    @test parse(Float64, result) ≈ native_call(native, name) rtol = 1e-12
                else
                    @test parse(Float64, result) == native_call(native, name)
                end
            end
        end

        @testset "garbage collection" begin
            file = joinpath(@__DIR__, "apps", "gc.jl")
            calls = ["gc_collect", "gc_list:100000", "gc_collect", "gc_strings:5000", "gc_arrays:20000",
                     "gc_collect", "gc_list:3000000"]
            names = unique(first.(split.(calls, ':')))
            wasm = Whisk.build(file, mktempdir(scratch); exports = names)
            native = native_module(file)
            results = run_exports(wasm, calls)
            @testset "$call" for (call, result) in zip(calls, results)
                name, arguments... = split(call, r"[:,]")
                @test parse(Float64, result) == native_call(native, name, parse.(Int, arguments)...)
            end
        end

        @testset "runtime started by the first call" begin
            file = joinpath(@__DIR__, "apps", "gc.jl")
            wasm = Whisk.build(file, mktempdir(scratch); exports = ["gc_list"])
            @test run_exports(wasm, ["gc_list:1000"]; lazy = true) == ["1000"]
        end

        @testset "printing before and after trimming's patches" begin
            file = joinpath(@__DIR__, "apps", "printing.jl")
            wasm = Whisk.build(file, mktempdir(scratch); exports = ["printed_length"], warmup = "printed_length()")
            @test run_exports(wasm, ["printed_length"]) == ["19"]
        end

        @testset "argument types the warm-up did not reach" begin
            file = joinpath(@__DIR__, "apps", "generic.jl")
            wasm = Whisk.build(file, mktempdir(scratch); fallback = true, exports = ["any_types", "type_parameters", "keywords", "generated", "more_specific", "missing_method"], warmup = "any_types(1); type_parameters(1); keywords(1); generated(1); more_specific(1); missing_method(1)")
            calls = [(name, n) for name in ("any_types", "type_parameters", "keywords", "generated", "more_specific") for n in 1:3]
            native = native_module(file)
            @test run_exports(wasm, ["$name:$n" for (name, n) in calls]) == [string(native_call(native, name, n)) for (name, n) in calls]
            @test run_exports(wasm, ["missing_method:1", "missing_method:2"]) == ["0", "-1"]
        end

        @testset "reading recorded signatures" begin
            roots = native_module(joinpath(@__DIR__, "..", "src", "buildscript", "roots.jl"))
            statement(type) = "precompile(Tuple{typeof(Base.sin), Base.Val{$type}})\n"
            read_back(type) = only(first(Base.invokelatest(roots.WhiskRoots.traced_signatures, statement(type) * "other output\n")))
            @test read_back("Char(0x2d000000)") == Tuple{typeof(sin), Val{'-'}}
            @test read_back("Core.Char(0xc3a40000)") == Tuple{typeof(sin), Val{'ä'}}
            @test read_back(":var\"H:MM\nyyyy\"") == Tuple{typeof(sin), Val{Symbol("H:MM\nyyyy")}}
        end

        @testset "work of the warm-up that is not the program's" begin
            userfile = joinpath(mktempdir(), "visits.jl")
            write(userfile, """
            @noinline visit(::Val{N}) where {N} = N
            visit_any(values::Vector{Any}) = foreach(visit, values)
            """)
            warmup = """
            WhiskObserver.unobserved(() -> foreach(_ -> visit_any(Any[Val(1), Val(2)]), 1:10))
            visit_any(Any[Val(2), Val(3)])
            """
            roots = read(Whisk.observe_dispatch(userfile, mktempdir(), warmup; project = nothing), String)
            @test [occursin("typeof(Main.visit), Base.Val{$n}}", roots) for n in 1:3] == [false, true, true]
        end
        @testset "C functions the module does not have" begin
            scripts = Module(:Scripts)
            foreach(name -> Base.include(scripts, joinpath(@__DIR__, "..", "src", "buildscript", name)), ("skipped.jl", "foreign.jl"))
            program = Module(:Program)
            Core.eval(program, :(calls_c() = (@ccall("libabsent".absent(1::Cint)::Cint), ccall(:present, Cint, ()))))
            entry = Any[Base.invokelatest(Base.method_instance, program.calls_c, ())]
            missing_functions = Base.invokelatest() do
                push!(scripts.WhiskForeign.RUNTIME_SYMBOLS, "present")
                scripts.WhiskForeign.missing_functions(scripts.WhiskSkipped.collected(entry))
            end
            @test missing_functions == Dict("absent" => Set(["Main.Program.calls_c"]))
        end

        @testset "packages are precompiled before the image" begin
            project = mktempdir(scratch)
            mkpath(joinpath(project, "Cached", "src"))
            write(joinpath(project, "Cached", "Project.toml"), "name = \"Cached\"\nuuid = \"4a1f3c52-7f0e-4c0f-9d63-0d5b8f1c2e71\"\nversion = \"0.1.0\"\n")
            write(joinpath(project, "Cached", "src", "Cached.jl"), "module Cached\nconst PRECOMPILED = Base.JLOptions().incremental == 1\nend\n")
            write(joinpath(project, "Project.toml"), "[deps]\nCached = \"4a1f3c52-7f0e-4c0f-9d63-0d5b8f1c2e71\"\n")
            write(joinpath(project, "Manifest.toml"), "manifest_format = \"2.0\"\n\n[[deps.Cached]]\npath = \"Cached\"\nuuid = \"4a1f3c52-7f0e-4c0f-9d63-0d5b8f1c2e71\"\nversion = \"0.1.0\"\n")
            write(joinpath(project, "program.jl"), "using Cached\nBase.@ccallable was_precompiled()::Int64 = Cached.PRECOMPILED\n")
            wasm = Whisk.build(joinpath(project, "program.jl"), mktempdir(scratch); exports = ["was_precompiled"], warmup = "was_precompiled()", project)
            @test run_exports(wasm, ["was_precompiled"]) == ["1"]
        end

        @testset "calls the warm-up made none like" begin
            scripts = Module(:Scripts)
            foreach(name -> Base.include(scripts, joinpath(@__DIR__, "..", "src", "buildscript", name)), ("skipped.jl", "unseen.jl"))
            library, program = Module(:Library), Module(:Program)
            foreach(T -> Core.eval(library, :(@noinline area(x::$T) = x)), (Int, String, Symbol, Float64, Char)) # more methods than the compiler tries one by one
            Core.eval(library, :(@noinline total(x::Base.RefValue{Any}) = area(x[])))
            Core.eval(program, :(use_library(x) = $(library.total)(x)))
            entry = Any[Base.invokelatest(Base.method_instance, program.use_library, (Base.RefValue{Any},))]
            seen = [entry; Base.invokelatest(Base.method_instance, library.area, (Int,))]
            unseen(entries) = Base.invokelatest(() -> last.(scripts.WhiskUnseen.unseen_calls(scripts.WhiskSkipped.collected(entries), program)))
            @test unseen(entry) == [Tuple{typeof(library.area), Any}]
            @test unseen(seen) == []
        end

        @testset "recursion with growing argument types" begin
            wasm = Whisk.build(joinpath(@__DIR__, "apps", "growing.jl"), mktempdir(scratch); fallback = true, exports = ["path_length"], warmup = "path_length(1)")
            @test run_exports(wasm, ["path_length:$n" for n in (0, 1, 7)]) == ["0", "1", "7"]
        end

        @testset "functions that call each other in a circle" begin
            program = native_module(joinpath(@__DIR__, "apps", "circle.jl"))
            compile_script = native_module(joinpath(@__DIR__, "..", "src", "buildscript", "skipped.jl"))
            entry = Any[Base.invokelatest(Base.method_instance, program.circle_children, ())]
            skipped = Base.invokelatest(compile_script.WhiskSkipped.skipped, entry)
            @test [instance.def.name for instance in skipped] == [:map]
            @test isempty(Base.invokelatest(compile_script.WhiskSkipped.skipped, [entry; collect(skipped)]))
        end

        # as the README's first example: a program and a build directory named relative
        # to the working directory, with a warm-up (which another process runs)
        @testset "relative paths" begin
            directory = mktempdir(scratch)
            cp(joinpath(@__DIR__, "apps", "gc.jl"), joinpath(directory, "gc.jl"))
            wasm = cd(() -> Whisk.build("gc.jl", "out"; exports = ["gc_list"], warmup = "gc_list(10)"), directory)
            @test wasm == joinpath(realpath(directory), "out", "gc.wasm")
            @test isfile(joinpath(directory, "out", "whisk.mjs"))
            @test run_exports(wasm, ["gc_list:1000"]) == ["1000"]
        end

        # Julia tasks each run on a wasm stack of their own, and the event loop waits in
        # the host: both need calls that can be suspended (`julia.async`).
        @testset "tasks and the event loop" begin
            file = joinpath(@__DIR__, "apps", "tasks.jl")
            calls = ["tasks_channel:1000", "tasks_many:300", "tasks_error", "tasks_channel:7", "tasks_constant", "tasks_print", "tasks_sleep:40"]
            names = unique(first.(split.(calls, ':')))
            wasm = Whisk.build(file, mktempdir(scratch); exports = names,
                               warmup = "tasks_channel(10); tasks_many(3); tasks_sleep(5); tasks_error(); tasks_print()")
            native = native_module(file)
            results = run_exports(wasm, calls; async = true)
            @testset "$call" for (call, result) in zip(calls[1:end-1], results)
                name, arguments... = split(call, r"[:,]")
                @test parse(Float64, result) == native_call(native, name, parse.(Int, arguments)...)
            end
            # the timer fired, and the sleep took its time but not much more
            @test 40 <= parse(Float64, results[end]) < 400
        end

        # A program that never returns: it runs in Julia's event loop and exchanges
        # messages with its host.
        @testset "messages between host and program" begin
            file = joinpath(@__DIR__, "apps", "messages.jl")
            warmup = """
                @async (WhiskHost.deliver("abc"); WhiskHost.deliver("publish:abc"); sleep(0.02); WhiskHost.deliver("stop"))
                messages_serve()
                """
            wasm = Whisk.build(file, mktempdir(scratch); exports = ["messages_serve"], warmup)
            node = Whisk.node()
            sent = ["first", "second message", "third", "publish:for the page to load"]
            served, replies... = split(readchomp(`$node $(joinpath(@__DIR__, "messages.mjs")) $wasm $sent`), '\t')
            @test served == "4"
            @test replies[1:3] == reverse.(sent[1:3])
            # the reply was the URL of the published bytes, which the host loaded
            @test replies[4] == "for the page to load"
            @test replies[5] == "the timer ran"
        end

        # The whole system image with the source of its methods: a module that evaluates
        # Julia source text it has never seen. New code runs in the interpreter, which makes
        # its own foreign calls. The build takes about two minutes and 1.5 GB per job.
        @testset "evaluating source text (untrimmed image)" begin
            file = joinpath(@__DIR__, "apps", "cell.jl")
            # The warm-up names code to compile into the image; the cells give the same
            # results either way. Dates (and what it needs) is linked in as package images,
            # which Julia's loader restores on `using`; Statistics is loaded from source.
            directory = mktempdir(scratch)
            build(; options...) = Whisk.build(file, directory; exports = ["whisk_eval", "malloc", "free"], trim = :no, jobs = 3,
                                              warmup = "sort(collect(keys(Dict(\"b\" => 1, \"a\" => 2))))", packages = ["Dates"], options...)
            wasm = build()
            cells = [
                "1 + 1",
                "square_plus_one(x) = x^2 + 1; square_plus_one(3)",
                "struct CellPoint; x::Float64; y::Float64; end; cell_norm(p::CellPoint) = sqrt(p.x^2 + p.y^2); cell_norm(CellPoint(3, 4))",
                # sorting strings compares them with a `ccall` that only the interpreter sees
                "sort(collect(keys(Dict(\"b\" => 1, \"a\" => 2))))",
                "ccall(:strlen, Csize_t, (Cstring,), \"hello\")",
                "ccall(:pow, Cdouble, (Cdouble, Cdouble), 2.0, 10.0)",
                "buffer = zeros(UInt8, 32); n = ccall(:snprintf, Cint, (Ptr{UInt8}, Csize_t, Cstring, Cint...), buffer, 32, \"%d-%d\", 7, 42); String(buffer[1:n])",
                "task = @async (sleep(0.02); 42); fetch(task)",
                "channel = Channel{Int}(2); @async (for i in 1:5 put!(channel, i^2) end; close(channel)); collect(channel)",
                "[1 2; 3 4] * [5, 6]",
                "sqrt(-1)",
                "undefined_cell_function(1)",
                # declared with the wrong integer width and without the variable arguments
                "ccall(:abs, Int, (Int,), -5)",
                "buffer = zeros(UInt8, 32); n = ccall(:snprintf, Cint, (Ptr{UInt8}, Csize_t, Cstring, Cint), buffer, 32, \"<%d>\", 9); String(buffer[1:n])",
                # the file system, and standard libraries that are loaded from their source
                "path = joinpath(mktempdir(), \"note.txt\"); write(path, \"kept\"); read(path, String), filesize(path)",
                "using LinearAlgebra; norm([3.0, 4.0])",
                # LAPACK (rounded: the native side uses another BLAS and LAPACK)
                "A = [4.0 1 2; 1 3 0; 2 0 5]; round.(A \\ [1.0, 2, 3]; digits = 8)",
                "round(det(A); digits = 8), round.(inv(A) * A; digits = 8) == [1 0 0; 0 1 0; 0 0 1]",
                "round.(eigvals(Symmetric(A)); digits = 8), round.(svdvals(A); digits = 8)",
                "norm(cholesky(Symmetric(A)).L * cholesky(Symmetric(A)).L' - A) < 1e-12, norm(qr(A).Q * qr(A).R - A) < 1e-12",
                "round.(eigvals([0.0 1; -1 0]); digits = 8)",
                "using Dates; Dates.format(DateTime(2026, 11, 27, 13, 5), \"yyyy-mm-dd HH:MM\"), dayname(Date(2026, 11, 27))",
                "using Statistics; mean([1, 2, 3]), std([1.0, 2.0, 4.0])",
                # Dates came from a cache file, and with it from its package image
                "Base.pkgorigins[Base.PkgId(Dates)].cachepath !== nothing",
                # pipes between tasks, and standard output redirected into one
                "pipe = Pipe(); Base.link_pipe!(pipe; reader_supports_async = true, writer_supports_async = true); write(pipe.in, \"through a pipe\"); close(pipe.in); read(pipe.out, String)",
                "pipe = Pipe(); redirect_stdout(() -> print(\"captured\"), pipe); close(pipe.in); read(pipe.out, String)",
                # a file mapped into memory
                "using Mmap; path = joinpath(mktempdir(), \"data.bin\"); write(path, UInt8.(1:100)); mapped = open(Mmap.mmap, path); length(mapped), Int(mapped[1]), Int(mapped[100])",
                # changes of files and directories
                "using FileWatching; path = joinpath(mktempdir(), \"watched.txt\"); write(path, \"a\"); task = @async watch_file(path, 5); sleep(0.2); write(path, \"b\"); event = fetch(task); event.changed, event.timedout",
                "watch_file(path, 0.1).timedout",
                "directory = mktempdir(); task = @async watch_folder(directory, 5); sleep(0.2); write(joinpath(directory, \"new.txt\"), \"x\"); name, event = fetch(task); unwatch_folder(directory); name, event.renamed",
                # integers and floating-point numbers of any size (GMP, MPFR), and what
                # Base computes with them: comparing a number with an irrational one
                "big(2)^100, factorial(big(25)), string(big(3)^50 % 1000007)",
                "setprecision(BigFloat, 128) do; string(sqrt(big(2.0))); end",
                "1.0 < pi, 4f0 > pi, Float64(pi, RoundUp) > Float64(pi, RoundDown), string(BigFloat(pi; precision = 80))",
                "parse(BigInt, \"123456789012345678901234567890\") + 1, gcd(big(2)^80, big(6)^40) == big(2)^40",
                # objects with a C function as finalizer that live through several collections
                "kept = [big(2)^i for i in 90:100]; GC.gc(); GC.gc(); GC.gc(); sum(kept)",
                # C functions made of Julia functions: a named one for qsort, a closure, and
                # the one FileWatching makes to poll a file
                "compare_numbers(a, b)::Cint = a < b ? -1 : a > b ? 1 : 0; numbers = [1.3, -2.7, 4.4, 3.1]; compare = @cfunction(compare_numbers, Cint, (Ref{Cdouble}, Ref{Cdouble})); ccall(:qsort, Cvoid, (Ptr{Cdouble}, Csize_t, Csize_t, Ptr{Cvoid}), numbers, length(numbers), sizeof(Cdouble), compare); numbers",
                "triple = x -> x * Cint(3); callback = @cfunction(\$triple, Cint, (Cint,)); GC.@preserve callback ccall(Base.unsafe_convert(Ptr{Cvoid}, callback), Cint, (Cint,), 5)",
                "struct CellPair; a::Int32; b::Float64; end; flipped(pair::CellPair) = CellPair(pair.a + Int32(1), -pair.b); ccall(@cfunction(flipped, CellPair, (CellPair,)), CellPair, (CellPair,), CellPair(2, 0.5))",
                "task = @async poll_file(path, 0.1, 3); sleep(0.3); write(path, \"ccc\"); previous, current = fetch(task); previous.size, current.size",
                # closures of fixed type, which are called through a pointer of one of three types
                "increment = Base.Experimental.@opaque (x::Int) -> 2x + 1; increment(3)",
                "add_four(y) = (Base.Experimental.@opaque (x::Int) -> x + y)(4); add_four(10)",
                # Float16, which wasm has no type for
                "h = Float16(1.5); (h * h, Float32(h), Float16(2.25) + h, typeof(h * 2))",
                "half_sum(v) = (s = zero(Float16); for x in v; s += x * x; end; s); (half_sum(Float16[1, 2, 3.5]), sqrt(Float16(2)), Float16(1/3) + 1.0)",
                # Calls that the call cache of the wasm runtime tells apart by a type that is
                # passed (gf.c in the patch of Julia): types as arguments and as the function,
                # the same type in two objects, a kind next to `Type{T}`, builtin functions,
                # and methods that are defined again after they were called.
                "conv(T, x) = T(x); [(conv(Float64, i), conv(Int, i + 0.0), conv(Float32, i), conv(UInt8, i)) for i in 1:3]",
                "kind_of(::DataType) = \"datatype\"; kind_of(::Type{Int}) = \"Int\"; kind_of(::UnionAll) = \"unionall\"; kind_of(::Union) = \"union\"; [kind_of(T) for T in Any[Float64, Int, Vector, Union{Int,String}, Float64, Int, Tuple{Int}, typeof(Union{})]]",
                "first_parameter(T) = T.parameters[1]; [first_parameter(T) for T in Any[Tuple{Int,Float64}, Tuple{Int,Float64}, Tuple{String}, Tuple{Int, Float64}, Vector{Tuple{Int,Float64}}]]",
                "made(::Type{Int}) = 1; made(::Type{Float64}) = 1.5; before = (made(Int), made(Float64), made(Int)); made(::Type{Int}) = 2; (before, made(Int), made(Float64), made(Int))",
                "struct Remade; x::Int; end; Remade() = Remade(1); before = Remade().x + Remade().x; Remade() = Remade(2); (before, Remade().x, Remade(7).x)",
                "tell(x) = \"any\"; told = [tell(v) for v in Any[1, 2.0, \"s\"]]; tell(x::Int) = \"int\"; tell(::Type{Int}) = \"the type\"; (told, [tell(v) for v in Any[1, 2.0, \"s\", Int, Float64, 1]])",
                "pair = (1, 2.0); named = (a = 1, b = \"two\"); [(getfield(pair, i), getfield(named, i), tuple(), tuple(i), tuple(i, 2.0, \"c\"), isa(i, Int), isa(pair, Tuple), typeof(i) === Int, Core.sizeof(Int32), i === 1) for i in 1:2]",
                "same(x) = x; sum(length(string(same(v))) for v in Any[1, 2.0, \"s\", :s, 'c', 1//2, nothing, missing, (1, 2), [1], Int, Float64, Vector{Int}, 1im, big(1), Int, 1, Vector{Int}])",
                # `try` in a loop: every pass sets the same jmp_buf again, which must not
                # cost more the more passes there were (substrate/src/whisk_sjlj.c)
                "function tried(n); s = 0; for i in 1:n; try; i % 1000 == 0 && error(\"thousand\"); s += 1; catch; s -= 1; end; end; s; end; tried(300_000)",
                "function nested(n); s = 0; for i in 1:n; try; try; i % 3 == 0 && error(\"three\"); s += 1; finally; s += 10; end; catch; s -= 1; end; end; s; end; (nested(10), nested(100_000))",
                "function locked(lock_, n); s = 0; for i in 1:n; lock(lock_); try; s += i; finally; unlock(lock_); end; end; s; end; locked(ReentrantLock(), 300_000)",
            ]
            node = Whisk.node()
            evaluate(wasm) = percent_decode.(readlines(`$node $(joinpath(@__DIR__, "cell.mjs")) --encoded $wasm $cells`))
            native = native_module(file)
            expected = [unsafe_string(native_call(native, "whisk_eval", Base.pointer(cell), Int64(sizeof(cell)))) for cell in cells]
            @testset "$cell" for (cell, result, wanted) in zip(cells, evaluate(wasm), expected)
                @test result == wanted
            end
            # A module that continues from a snapshot of one that had already done
            # something: what that one defined, loaded and had the host make for it (the
            # function behind a `ccall` of interpreted code, a C function made of a Julia
            # function) is there, and the answers are those of a module that did it itself.
            before = "using Dates; kept = [1, 2, 3]; double(x) = 2x; ccall(:strlen, Csize_t, (Cstring,), \"before\"); " *
                     "triple(x::Cint)::Cint = x * Cint(3); tripled = @cfunction(triple, Cint, (Cint,)); ccall(tripled, Cint, (Cint,), 5)"
            after = ["kept, double(21)", "string(Date(2026, 1, 2) + Day(40))", "ccall(:strlen, Csize_t, (Cstring,), \"afterwards\")",
                     "ccall(tripled, Cint, (Cint,), 7)", "task = @async (sleep(0.02); 42); fetch(task)",
                     "path = joinpath(mktempdir(), \"note.txt\"); write(path, \"kept\"); read(path, String)",
                     "import Random; Random.seed!(); 0 <= rand() < 1"]
            cell_runner = joinpath(@__DIR__, "cell.mjs")
            continued(module_file) = percent_decode.(readlines(`$node $cell_runner --encoded $(Whisk.snapshot(module_file, before).wasm) $after`))
            in_one_go(module_file) = percent_decode.(readlines(`$node $cell_runner --encoded $module_file $before $after`))[2:end]
            @testset "continued from a snapshot: $cell" for (cell, result, wanted) in zip(after, continued(wasm), in_one_go(wasm))
                @test result == wanted
            end
            # The same image in a module with Julia's code generator and LLVM in it: what the
            # image has no compiled version of is compiled when it is first called, where the
            # module above interprets it. Only the link differs. (A runtime built in a
            # checkout has a compiler only if that was built as well.)
            if Whisk.has_compiler()
                compiling = build(; compiler = true)
                @testset "compiled in the module: $cell" for (cell, result, wanted) in zip(cells, evaluate(compiling), expected)
                    @test result == wanted
                end
                # compiled, and not interpreted: a million calls in well under a second
                timed = "fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2); fib(15); seconds = @elapsed fib(25); seconds < 1"
                @test only(percent_decode.(readlines(`$node $(joinpath(@__DIR__, "cell.mjs")) --encoded $compiling $timed`))) == "true"
                # code that was compiled before a snapshot is part of it
                compiled = Whisk.snapshot(compiling, "fib(n) = n < 2 ? n : fib(n - 1) + fib(n - 2); fib(15)")
                @test contains(read(compiled.made, String), "\"load\"")
                still_fast = "seconds = @elapsed(result = fib(25)); (result, seconds < 1)"
                @test only(percent_decode.(readlines(`$node $cell_runner --encoded $(compiled.wasm) $still_fast`))) == "(75025, true)"
                # LLVM.jl in such a module: LLVM is part of it, and LLVM.jl finds LLVM's C
                # interface there by name, as it does natively in LLVM's library. It builds
                # IR, runs passes over it and compiles it, for WebAssembly.
                with_llvm = build(; compiler = true, packages = ["Dates", "LLVM"])
                llvm_cells = [
                    "using LLVM, LLVM.IR, LLVM.Build, LLVM.Passes; LLVM.version() == Base.libllvm_version",
                    "ir = LLVM.Context() do ctx; mod = LLVM.Module(\"cell\"); int = LLVM.Int32Type(); " *
                        "f = LLVM.Function(mod, \"sum\", LLVM.FunctionType(int, [int, int])); " *
                        "@dispose builder = IRBuilder() begin; position!(builder, LLVM.at_end(BasicBlock(f, \"entry\"))); " *
                        "ret!(builder, add!(builder, add!(builder, f.parameters[1], f.parameters[2]), ConstantInt(Int32(0)))); end; " *
                        "verify(mod); run!(\"instcombine\", mod); string(mod); end",
                    "LLVM.InitializeWebAssemblyTarget(); LLVM.InitializeWebAssemblyTargetInfo(); LLVM.InitializeWebAssemblyTargetMC(); " *
                        "LLVM.InitializeWebAssemblyAsmPrinter(); LLVM.Context() do ctx; triple = \"wasm32-unknown-unknown\"; " *
                        "machine = LLVM.TargetMachine(LLVM.Target(; triple), triple); " *
                        "object = convert(Vector{UInt8}, LLVM.emit(machine, parse(LLVM.Module, ir), LLVM.API.LLVMObjectFile)); " *
                        "(length(object), String(object[2:4])); end",
                ]
                llvm_results = percent_decode.(readlines(`$node $cell_runner --encoded $with_llvm $llvm_cells`))
                llvm_expected = [unsafe_string(native_call(native, "whisk_eval", Base.pointer(cell), Int64(sizeof(cell)))) for cell in llvm_cells]
                @testset "LLVM.jl in the module: $(first(cell, 60))" for (cell, result, wanted) in zip(llvm_cells, llvm_results, llvm_expected)
                    @test result == wanted
                end
            else
                @info "no compiler for the runtime of Julia $VERSION: the cells are not run in a module that compiles"
            end
        end

        # A real optimizer with its dependencies: BLAS, a C library with a mismatched
        # `ccall` declaration (AMD), dynamic dispatch, types created at run time, and
        # enough allocation to collect garbage between solves.
        @testset "HEMS (Tulip)" begin
            file = joinpath(pkgdir(Whisk), "examples", "hems", "hems.jl")
            wasm = Whisk.build(file, mktempdir(scratch); exports = ["hems_wasm"], warmup = "hems_wasm(10, 4, 4, 3, 7, 20)")
            native = native_module(file)
            nv = getglobal(native, :NV)
            inputs = [(capacity, 4, pv, 3, 7, 20) for pv in (0, 4, 8) for capacity in (2, 6, 10, 14)]
            results = run_exports(wasm, ["hems_wasm:$(join(input, ','))->$(nv + 3)" for input in inputs])
            @testset "$input" for (input, result) in zip(inputs, results)
                solved = parse.(Float64, split(result, ','))
                expected = copy(unsafe_wrap(Array, native_call(native, "hems_wasm", input...), nv + 3))
                @test solved[1:nv] ≈ expected[1:nv] atol = 1e-7
                @test solved[nv+1] ≈ expected[nv+1] rtol = 1e-9      # the optimized bill
                @test solved[nv+2] == expected[nv+2]                 # the baseline bill: no solver involved
                @test solved[nv+3] < 1e-6                            # ‖Ax − b‖∞
            end
        end
    end
finally
    rm(scratch; recursive = true, force = true)
end
