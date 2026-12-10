include("package.jl")

function package_release(output::AbstractString, build::Int)
    build > 0 || throw(ArgumentError("the artifact build number must be positive"))
    output = mkpath(abspath(output))
    artifacts_toml = joinpath(output, "Artifacts.toml")
    println(package_runtime(output; build, artifacts_toml))
    println(package_compiler(output; build, artifacts_toml))

    # Portable package precompilation currently uses a Julia 1.12 bootstrap.
    if VERSION.minor == 12
        runtime = Whisk.Runtime(VERSION, joinpath(@__DIR__, "dist", string(VERSION)))
        mktempdir() do directory
            builddir = joinpath(directory, "build")
            Whisk.build(Whisk.kernel(), builddir; trim = :no, exports = ["whisk_eval", "malloc", "free"],
                        packages = ["Pkg", "REPL", "SuiteSparse", "Test"], runtime)
            bootstrap = Whisk.prepare_bootstrap(builddir, joinpath(directory, "bootstrap"); runtime)
            module_file = joinpath(bootstrap, "kernel.wasm")
            evaluate = joinpath(pkgdir(Whisk), "test", "cell.mjs")
            result = readchomp(`$(Whisk.node()) $evaluate --encoded $module_file $("sum(1:9)")`)
            result == "45" || error("the portable bootstrap returned $(repr(result)), expected 45")
            println(package_bootstrap(output, bootstrap; build, artifacts_toml))
        end
    end
    return artifacts_toml
end

if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) == 2 || error("usage: julia --project substrate/package-release.jl OUTPUT BUILD")
    package_release(ARGS[1], parse(Int, ARGS[2]))
end
