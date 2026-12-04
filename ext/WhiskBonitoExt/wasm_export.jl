# The app is recreated from its source in the browser's Julia. The caller's live
# App or Routes supplies the initial HTML while that Julia starts.

if isdefined(Bonito, :custom_static_export)
    Bonito.custom_static_export(::Whisk.WASMSession) = true
end

function import_root(expression)
    Meta.isexpr(expression, (:as, :(:))) && return import_root(first(expression.args))
    Meta.isexpr(expression, :.) && return first(expression.args)
    return expression
end

has_wasm_session(x) = x === :WASMSession
has_wasm_session(x::QuoteNode) = x.value === :WASMSession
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

function literal_includes!(files, expression, directory)
    expression isa Expr || return
    expression.head in (:quote, :inert) && return
    if Meta.isexpr(expression, :call, 2) && expression.args[1] === :include
        path = literal_include_path(expression.args[2], directory)
        path === nothing || push!(files, normpath(joinpath(directory, path)))
        return
    end
    foreach(arg -> literal_includes!(files, arg, directory), expression.args)
end

function stage_app_source(source, output)
    source = abspath(source)
    directory = dirname(source)
    staged = Pair{String,String}[]
    dependencies = Set(["Bonito", "WhiskHost"])
    pending = String[source]
    processed = Set{String}()
    while !isempty(pending)
        path = popfirst!(pending)
        path in processed && continue
        relative = splitpath(relpath(path, directory))
        first(relative) == ".." && error("include $path is outside the app directory. Supply sources under $directory")
        input = Meta.parseall(read(path, String); filename = path)
        literal_includes!(pending, input, dirname(path))
        transformed = wasm_source_expression(input, dependencies)
        text = sprint() do io
            for entry in transformed.args
                entry isa LineNumberNode && continue
                Base.show_unquoted(io, entry)
                println(io)
            end
        end
        target = write_changed(joinpath(output, relative...), text)
        push!(staged, target => Whisk.guest_path("app", relative...))
        push!(processed, path)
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

function portable_app_setup(source)
    return Whisk.WASM_BUILD_SETUP * """
        module WhiskSite
            import Bonito, WhiskHost
            module AppSource end
            const result = Base.include(AppSource, $(repr(source)))
            const app = isdefined(AppSource, :__whisk_exported_app__) ? AppSource.__whisk_exported_app__ : result
            app isa Union{Bonito.App,Bonito.Routes} ||
                error("the app's source needs to return an App or Routes")
            route_app(app::Bonito.App, route) = app
            route_app(routes::Bonito.Routes, route) = routes.routes[route]
            serve(route) = Bonito.serve_page(route_app(app, route),
                Bonito.PageHost(WhiskHost.post, WhiskHost.messages, WhiskHost.object_url))
        end
        nothing
        """
end

function export_wasm_app(folder, routes, source; project = Base.active_project(), builddir = Whisk.builddir(project),
                         jobs::Integer = min(Sys.CPU_THREADS, 8), part_size::Integer = 20 * 2^20,
                         compiler::Bool = true, snapshot::Bool = true, bootstrap = nothing,
                         files = Pair{String,String}[], packages = String[], html_name = "index.html")
    isdefined(Bonito, :PageHost) || error("the wasm exporter needs Bonito's page connection")
    source = abspath(source)
    site = mkpath(abspath(folder))
    # Keep builds of two apps in the same project independent.
    source_key = bytes2hex(Whisk.sha256(source))[1:16]
    builddir = mkpath(joinpath(builddir, source_key))
    staged, dependencies = stage_app_source(source, joinpath(builddir, "source"))
    union!(dependencies, packages)
    roots = app_dependencies(project, dependencies)
    host = only(filter(id -> id.name == "WhiskHost", roots))
    extra_packages = Dict(host => joinpath(pkgdir(Whisk), "lib", "WhiskHost"))
    bootstrap = bootstrap === nothing ? Whisk.portable_bootstrap() : Whisk.portable_bootstrap(bootstrap)
    compiled = timed("the app's module is built") do
        Whisk.build_portable_module(builddir, project, roots; bootstrap, preferences = page_preferences(project),
                                    files = [staged; files], extra_packages, compiler, workers = Int(jobs))
    end
    initial = portable_app_setup(Whisk.guest_path("app", basename(source)))
    output = publish_site_module(compiled, site; part_size, snapshot, initial)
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
            Whisk.write_page(io, app, assets, output, "$load\nWhiskSite.serve($(repr(route)))")
        end
        mv(html * ".new", html; force = true)
    end
    return output
end

function Bonito.export_static(destination::AbstractString, site::Union{App,Routes}, session::Whisk.WASMSession)
    source = something(session.source, Some(Base.source_path(nothing)))
    source isa String && isfile(source) ||
        throw(ArgumentError("export the app from a Julia source file or pass its path to Whisk.WASMSession"))
    if site isa App && endswith(lowercase(destination), ".html")
        return export_wasm_app(dirname(abspath(destination)), site_routes(site), source;
                               html_name = basename(destination), session.options...)
    end
    return export_wasm_app(destination, site_routes(site), source; session.options...)
end
