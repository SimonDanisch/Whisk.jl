# The app is recreated from its source in the browser's Julia. The caller's live
# App or Routes supplies the initial HTML while that Julia starts.

function import_root(expression)
    Meta.isexpr(expression, (:as, :(:))) && return import_root(first(expression.args))
    Meta.isexpr(expression, :.) && return first(expression.args)
    return expression
end

has_wasm_session(x) = x === :WASMSession || x === :WasmConnection
has_wasm_session(x::QuoteNode) = has_wasm_session(x.value)
has_wasm_session(x::Expr) = any(has_wasm_session, x.args)

function wasm_source_expression(expression, dependencies)
    expression isa Expr || return expression
    head, args = expression.head, expression.args
    if head in (:using, :import)
        imports = []
        for item in args
            package = import_root(item)
            package === :Whisk && continue
            package isa Symbol && package !== :. && push!(dependencies, String(package))
            push!(imports, item)
        end
        return isempty(imports) ? nothing : Expr(head, imports...)
    end
    if head == :call && has_wasm_session(expression)
        callee = first(args)
        export_call = callee === :export_static ||
            (Meta.isexpr(callee, :., 2) && callee.args == [:Bonito, QuoteNode(:export_static)])
        if export_call
            positional = filter(x -> !Meta.isexpr(x, :parameters) && !Meta.isexpr(x, :kw), args[2:end])
            length(positional) >= 2 || error("the wasm export call needs an app or routes")
            return :(global __whisk_exported_app__ = $(positional[2]))
        end
    end
    # Do not change quoted code or expressions that an app passes around as data.
    head in (:quote, :inert) && return expression
    return Expr(head, (wasm_source_expression(arg, dependencies) for arg in args)...)
end

function literal_include_path(expression, directory)
    expression isa String && return expression
    Meta.isexpr(expression, :macrocall) && first(expression.args) === Symbol("@__DIR__") && return directory
    if Meta.isexpr(expression, :call) && first(expression.args) === :joinpath
        parts = map(part -> literal_include_path(part, directory), expression.args[2:end])
        all(part -> part !== nothing, parts) && !isempty(parts) && return joinpath(parts...)
    end
    return nothing
end

function literal_app_files!(includes, resources, expression, directory)
    expression isa Expr || return
    expression.head in (:quote, :inert) && return
    if Meta.isexpr(expression, :call) && length(expression.args) >= 2
        callee = first(expression.args)
        destination = if callee === :include
            includes
        elseif callee === :include_dependency || callee == :(Base.include_dependency)
            resources
        else
            nothing
        end
        if destination !== nothing
            path = literal_include_path(expression.args[2], directory)
            path === nothing || push!(destination, normpath(joinpath(directory, path)))
            return
        end
    end
    foreach(arg -> literal_app_files!(includes, resources, arg, directory), expression.args)
end

function app_relative_path(path, root)
    relative = splitpath(relpath(path, root))
    first(relative) == ".." &&
        throw(ArgumentError("app file $path is outside $root. Bundle external data through the files option."))
    return relative
end

function stage_app_source(source, output)
    source = abspath(source)
    directory = dirname(source)
    staged = String[]
    dependencies = Set(["Bonito", "WhiskHost"])
    pending = String[source]
    resources = String[]
    processed = Set{String}()
    while !isempty(pending)
        path = popfirst!(pending)
        path in processed && continue
        relative = app_relative_path(path, directory)
        input = Meta.parseall(read(path, String); filename = path)
        literal_app_files!(pending, resources, input, dirname(path))
        transformed = wasm_source_expression(input, dependencies)
        text = sprint() do io
            for entry in transformed.args
                entry isa LineNumberNode && continue
                Base.show_unquoted(io, entry)
                println(io)
            end
        end
        push!(staged, write_changed(joinpath(output, relative...), text))
        push!(processed, path)
    end
    for path in unique(resources)
        path in processed && continue
        relative = splitpath(relpath(path, directory))
        # External resources can be supplied through the explicit files option.
        first(relative) == ".." && continue
        isfile(path) || throw(ArgumentError("app resource $path must be a file"))
        push!(staged, write_changed(joinpath(output, relative...), read(path, String)))
    end
    # The portable builder copies the complete staged source tree.
    keep = Set(staged)
    for (directory, subdirs, names) in walkdir(output; topdown=false)
        for name in names
            path = joinpath(directory, name)
            path in keep || rm(path)
        end
        for subdir in subdirs
            path = joinpath(directory, subdir)
            isempty(readdir(path)) && rm(path)
        end
    end
    return staged, dependencies
end

function app_dependencies(project, packages)
    settings = TOML.parsefile(project)
    deps = merge(standard_libraries(), get(settings, "deps", Dict{String,Any}()))
    if haskey(settings, "name") && haskey(settings, "uuid")
        deps[settings["name"]] = settings["uuid"]
    end
    deps["WhiskHost"] = TOML.parsefile(joinpath(pkgdir(Whisk), "lib", "WhiskHost", "Project.toml"))["uuid"]
    missing = sort!(collect(setdiff(packages, keys(deps))))
    isempty(missing) || throw(ArgumentError("add $(join(missing, ", ")) to the dependencies of $project"))
    return Base.PkgId[Base.PkgId(Base.UUID(deps[name]), name) for name in sort!(collect(packages))]
end

workload_name(::Nothing) = nothing
workload_name(workload::Function) = workload_name(nameof(workload))
function workload_name(name::Symbol)
    Base.isidentifier(String(name)) ||
        throw(ArgumentError("precompile_workload must name a function defined or imported in the app source"))
    return name
end

function export_wasm_app(folder, routes, source; project = Base.active_project(), builddir = Whisk.builddir(project),
                         jobs::Integer = min(Sys.CPU_THREADS, 8), part_size::Integer = 20 * 2^20,
                         compiler::Bool = true, snapshot::Bool = true, bootstrap = nothing,
                         files = Pair{String,String}[], packages = String[], html_name = "index.html",
                         runner::Bonito.WasmRunner = Bonito.WebWorker(), precompile_workload = nothing)
    isdefined(Bonito, :WasmHost) || error("the wasm exporter needs Bonito's WasmConnection")
    source = abspath(source)
    site = mkpath(abspath(folder))
    # Keep builds of two apps in the same project independent.
    source_key = bytes2hex(Whisk.sha256(source))[1:16]
    app_builddir = mkpath(joinpath(builddir, source_key))
    hook = workload_name(precompile_workload)
    source_dir = joinpath(app_builddir, "WhiskApp", "src", "app")
    staged, dependencies = stage_app_source(source, source_dir)
    union!(dependencies, packages)
    app_dependencies(project, dependencies)
    program = program_packages(app_builddir, source, project, dependencies)
    environment = program_environment(app_builddir, project, program)
    record_workloads(app_builddir, environment, last(last(program)), runner; precompile_workload = hook)

    if bootstrap === nothing && Sys.islinux() && Sys.ARCH === :x86_64
        # The native image may hold host paths from @__DIR__ even where the
        # package cache expects its sources at the guest depot path.
        native_files = [files; [path => abspath(path) for path in staged]]
        output = build_module(site, app_builddir, environment; jobs, part_size, compiler, snapshot, files = native_files)
        initial = "using WhiskAppCompiled"
    else
        bootstrap = bootstrap === nothing ? Whisk.portable_bootstrap() : Whisk.portable_bootstrap(bootstrap)
        roots = app_dependencies(environment, union(dependencies, ["WhiskAppCompiled"]))
        portable = joinpath(app_builddir, "portable")
        wasm = timed("the app's module is built") do
            Whisk.build_portable_module(portable, environment, roots; bootstrap, preferences = wasm_preferences(environment),
                                        files, extra_packages = Dict{Base.PkgId,String}(), compiler, workers = Int(jobs))
        end
        initial = Whisk.WASM_BUILD_SETUP * "\nusing WhiskAppCompiled"
        output = publish_site_module(wasm, site; part_size, snapshot, initial)
    end
    load = snapshot ? "import Random; Random.seed!()" : initial
    assets = Bonito.AssetFolder(site, site)
    destinations = Set{String}()
    for (route, app) in routes.routes
        parts = split(route, '/'; keepempty = false)
        all(part -> part ∉ (".", "..") && !occursin('\\', part), parts) ||
            throw(ArgumentError("invalid static route $route"))
        directory = mkpath(joinpath(site, parts...))
        html = joinpath(directory, html_name)
        html ∉ destinations || error("several routes export to $html")
        push!(destinations, html)
        assets.current_dir = directory
        open(html * ".new", "w") do io
            Whisk.write_page(io, app, assets, output, "$load\nWhiskAppCompiled.serve($(repr(route)), $(runner_code(runner, "WhiskAppCompiled.Bonito")))"; runner)
        end
        mv(html * ".new", html; force = true)
    end
    return output
end

Bonito.export_asset_server(::Whisk.WASMSession, folder) = nothing

function Bonito.create_session(config::Whisk.WASMSession, asset_server, ::Nothing)
    isnothing(asset_server) || throw(ArgumentError("the Wasm export creates its own asset server"))
    options = (; config.options..., source = config.source)
    runner = get(options, :runner, Bonito.WebWorker())
    connection = Bonito.WasmConnection(; runner, export_options = options)
    return Bonito.create_session(connection, nothing, nothing)
end

Bonito.export_static(session::Session{WasmConnection}, destination::String, app::App; precompile_workload = nothing) =
    export_wasm_session(session, destination, app; precompile_workload)
Bonito.export_static(session::Session{WasmConnection}, destination::String, routes::Routes; precompile_workload = nothing) =
    export_wasm_session(session, destination, routes; precompile_workload)
Bonito.export_static(::Session{WasmConnection}, ::IO, ::App; precompile_workload = nothing) =
    throw(ArgumentError("the Wasm export needs a destination directory"))

function export_wasm_session(session::Session{WasmConnection}, destination::String, site; precompile_workload)
    connection = Bonito.connection(session)
    backend = get(connection.export_options, :backend, Whisk.Compiler())
    options = Base.structdiff(connection.export_options, (; source = nothing, runner = nothing,
                                                        precompile_workload = nothing, backend = nothing))
    source = something(get(connection.export_options, :source, nothing), Some(Base.source_path(nothing)))
    if precompile_workload === nothing
        precompile_workload = get(connection.export_options, :precompile_workload, nothing)
    end
    return export_wasm_session(backend, destination, site, source;
                               runner = connection.runner, precompile_workload, options...)
end

function export_wasm_session(::Whisk.Compiler{false}, destination::String, site, source;
                             runner, precompile_workload, options...)
    source isa String && isfile(source) ||
        throw(ArgumentError("export the app from a Julia source file or pass its path to Whisk.WASMSession"))
    if site isa App && endswith(lowercase(destination), ".html")
        return export_wasm_app(dirname(abspath(destination)), site_routes(site), source;
                               html_name = basename(destination), runner, precompile_workload, options...)
    end
    return export_wasm_app(destination, site_routes(site), source; runner, precompile_workload, options...)
end

function export_wasm_session(backend, destination::String, site, source;
                             runner, precompile_workload, options...)
    return export_recorded_app(destination, site, source, backend; options...)
end
