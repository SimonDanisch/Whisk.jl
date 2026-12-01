# Build the page of the RayMakie notebook (demo.md): a BonitoBook notebook whose figures
# RayMakie draws on the GPU of the page, rasterized and ray traced. In a project that
# has Bonito, BonitoBook, RayMakie, Hikari, ElectronCall and Whisk with its lib/ packages:
#
#     include("examples/raymakie/build.jl")
#     build_ray_page("site/raymakie")
#
# It needs a machine with a GPU that a headless Electron reaches: the notebook is run
# once in a page that is there (workload.jl), which is where its figures are drawn.
#
# Work in progress: it also needs changes to Mantle (shaders a build carries), to
# RayMakie's Bonito extension and to Lava that are not pushed yet, so it builds on the
# machine it was written on and nowhere else for now.

using Whisk, Bonito, WhiskBonito
import TOML

# (the helpers that say which files of a package a module reads at run time)
include(joinpath(@__DIR__, "..", "bonitobook", "build.jl"))

"The build behind an export of Bonito apps, whose steps this build takes: an environment of its own and the texture atlases."
site_build() = Base.get_extension(Whisk, :WhiskBonitoExt)

"""
    ray_environment(builddir; workloads) -> project file

The environment the page is built in: that of the active project with RayBook added,
in the build directory. Without `workloads`, the precompile workloads of Hikari,
RayMakie and Mantle are switched off there: they compile for the GPU devices of a
desktop, and a page has none of those. What the notebook needs is compiled into
RayBook, for the device of a page.
"""
function ray_environment(builddir::AbstractString; workloads::Bool = false)
    project = site_build().program_environment(builddir, Base.active_project(), ["RayBook" => joinpath(@__DIR__, "RayBook")])
    preferences = joinpath(dirname(project), "LocalPreferences.toml")
    off = Dict{String,Any}(name => Dict{String,Any}("precompile_workload" => false) for name in ("Hikari", "RayMakie", "Mantle"))
    text = workloads ? "" : sprint(io -> TOML.print(io, off))
    isfile(preferences) && read(preferences, String) == text || write(preferences, text)
    return project
end

"""
    record_ray_workload(builddir, environment) -> recorded

Run the notebook natively in a page that is there (`workload.jl`) and write what it
needed to RayBook: the methods Julia compiled (`src/recorded.jl`) and the GPU kernels
(`src/kernels.bin`). The files are only written when they change.
"""
function record_ray_workload(builddir::AbstractString, environment::AbstractString, notebook::AbstractString)
    source = joinpath(@__DIR__, "RayBook", "src")
    kernels = joinpath(source, "kernels.bin")
    recorded = joinpath(source, "recorded.jl")
    # What was recorded stays while the notebook and what runs it are what they were: the
    # run takes minutes, and no two of them record quite the same, which would have
    # RayBook compiled and the module linked again for nothing.
    made_with = join((read(notebook, String), read(joinpath(@__DIR__, "workload.jl"), String),
                      read(joinpath(source, "RayBook.jl"), String), read(joinpath(dirname(environment), "LocalPreferences.toml"), String)), "\n\n")
    stamp = joinpath(builddir, "workload", "ray-recorded-with")
    isfile(recorded) && isfile(kernels) && isfile(joinpath(source, "shaders.bin")) && isfile(stamp) &&
        read(stamp, String) == made_with && return recorded
    rm(stamp; force = true)
    shaders = joinpath(source, "shaders.bin")
    exercise = "exercise_notebooks(; shaders = $(repr(shaders)))"
    statement = "WhiskBonito.record_kernels(() -> Core.eval(Main, Meta.parse($(repr(exercise)))), $(repr(kernels)))"
    statements = Whisk.observe_compilation(joinpath(@__DIR__, "workload.jl"), joinpath(builddir, "workload"), statement;
                                           project = environment)
    text = join(sort!(unique!(readlines(statements))), '\n') * '\n'
    isfile(recorded) && read(recorded, String) == text || write(recorded, text)
    write(stamp, made_with)
    return recorded
end

"""
    build_ray_page(site; builddir = site * "-build", notebook = "demo.md", jobs = 3,
                   part_size = 20 * 2^20, workloads = false) -> site

Build the page into the directory `site`, ready for a static host. The module has
Julia's compiler in it (`compiler = true`): a figure a reader changes needs kernels
that nobody compiled ahead. The page starts from a snapshot of the module with RayBook
loaded.
"""
function build_ray_page(site::AbstractString; builddir::AbstractString = site * "-build",
                        notebook::AbstractString = joinpath(@__DIR__, "demo.md"), jobs::Integer = 3,
                        part_size::Integer = 20 * 2^20, workloads::Bool = false)
    builddir = mkpath(abspath(builddir))
    environment = ray_environment(builddir; workloads)
    site_build().timed(() -> record_ray_workload(builddir, environment, notebook), "what the notebook compiles is recorded")
    bonitobook = package_directory("BonitoBook")
    files = Any[
        read_at_run_time(joinpath(bonitobook, "src"))..., read_at_run_time(joinpath(bonitobook, "plugins"))...,
        joinpath(package_directory("BonitoBook", "BonitoWidgets"), "assets"),
        site_build().makie_atlases(Whisk.build_depot(builddir))...,
        notebook => "/book/demo.md",
    ]
    wasm = site_build().timed("the module is built") do
        Whisk.build(Whisk.kernel(), builddir; exports = ["whisk_eval", "malloc", "free"], trim = :no, jobs,
                    packages = ["RayBook"], files, compiler = true, project = environment)
    end
    mkpath(site)
    cp(Whisk.loader(), joinpath(site, "whisk.mjs"); force = true)
    started = site_build().timed(() -> Whisk.snapshot(wasm, "using RayBook; GC.gc()"), "the module is run up to its snapshot")
    names = site_build().timed(() -> Whisk.publish(started, site; part_size), "the module is written to the site")
    lists = [names.wasm, names.files, names.memory]
    published = [names.wasm, names.files, names.memory, names.made]
    program = "import Random; Random.seed!(); RayBook.serve_book(\"/book/demo.md\")"
    kept = Set{String}(published)
    foreach(list -> union!(kept, first.(Whisk.listed_parts(joinpath(site, list)))), lists)
    foreach(file -> startswith(file, "kernel.") && !(file in kept) && rm(joinpath(site, file)), readdir(site))
    # the page until Julia has started: the notebook with its text and code
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    write_page = "include($(repr(joinpath(@__DIR__, "workload.jl")))); write_book_page(ARGS...)"
    run(`$julia --startup-file=no --history-file=no --project=$environment -e $write_page
         $(abspath(site)) $(abspath(notebook)) $program $published`)
    return site
end
