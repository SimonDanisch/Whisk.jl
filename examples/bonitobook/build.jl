# Build the notebook through Bonito's regular Wasm export.
using Bonito, Whisk

"""
    package_directory(package) -> directory
    package_directory(package, dependency) -> directory

Where the sources of `package` are, a package of the active project; or those of
`dependency`, a package that `package` depends on.
"""
package_directory(package::AbstractString) = dirname(dirname(Base.find_package(package)))
function package_directory(package::AbstractString, dependency::AbstractString)
    id = Base.identify_package(Base.identify_package(package), dependency)
    return dirname(dirname(Base.locate_package(id)))
end

"""
    read_at_run_time(directory) -> entries for the `files` of `Whisk.build`

The directory `directory` of a package whose code reads files from it at run time, at
the places the module looks for it.

`Whisk` puts a path of one of the host's depots into the module's depot, which is where
Julia's loader checks the files a package was compiled from. Code that names a file by
where its source was when it was compiled (`@__DIR__`) opens the host's path instead,
so a directory in a depot goes there as well. A package under development lies outside
the depots, and the two are one place.
"""
function read_at_run_time(directory::AbstractString)
    in_depot = any(depot -> startswith(directory, joinpath(depot, "")), DEPOT_PATH)
    return in_depot ? [directory, directory => directory] : [directory]
end

"""
    build_book_page(site; notebook = joinpath(@__DIR__, "demo.md"), options...)

Export the BonitoBook demo. Options such as `compiler`, `snapshot` and
`builddir` are passed to Whisk's static exporter.
"""
function build_book_page(site::AbstractString;
                         notebook::AbstractString = joinpath(@__DIR__, "demo.md"),
                         compiler::Bool = false, jobs::Integer = 3, options...)
    source = joinpath(@__DIR__, "app.jl")
    scope = Module(:BonitoBookDemo)
    Core.eval(scope, :(include(file) = Base.include(@__MODULE__, file)))
    Base.include(scope, source)
    app = Base.invokelatest(scope.demo_app, abspath(notebook))
    bonitobook = package_directory("BonitoBook")
    # The notebook and the folder with its style, where the page's Julia finds them.
    book_files = [
        abspath(notebook) => "/book/demo.md",
        joinpath(dirname(abspath(notebook)), ".bbook", "style.jl") => "/book/.bbook/style.jl",
    ]
    files = [
        read_at_run_time(joinpath(bonitobook, "src"))...,
        read_at_run_time(joinpath(bonitobook, "plugins"))...,
        joinpath(package_directory("BonitoBook", "BonitoWidgets"), "assets"),
        book_files...,
    ]
    # The portable compiler already copies package directories into the guest.
    native = Sys.islinux() && Sys.ARCH === :x86_64 && get(options, :bootstrap, nothing) === nothing
    connection = Whisk.WASMSession(source; compiler, jobs, options..., files = native ? files : book_files)
    return Base.invokelatest(export_static, String(site), app; connection, precompile_workload = :warmup_notebook!)
end
