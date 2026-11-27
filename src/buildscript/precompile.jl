# Precompile packages against the base image.
#
# Run by `Whisk.precompile_packages`, on the host, in a Julia process that runs on the
# base image's native system image:
#
#     julia --sysimage=<base> precompile.jl <listing> <package>...
#
# The packages and everything they depend on are precompiled by Julia's own machinery,
# several at a time. Because the base image was built by Whisk, each compile also
# writes the package image as bitcode (buildscript/bitcode.jl). Then the packages are
# loaded, which says what a module that uses them will load, and in which order:
# <listing> gets one line `name<TAB>uuid<TAB>cache file` per package image.
listing, packages... = ARGS
Base.Precompilation.precompilepkgs(collect(String, packages))
for package in packages
    Core.eval(Main, :(using $(Symbol(package))))
end
open(listing, "w") do io
    for mod in Base.loaded_modules_order
        id = Base.PkgId(mod)
        origin = get(Base.pkgorigins, id, nothing)
        # no cache file: part of the base image
        origin === nothing || origin.cachepath === nothing || println(io, id.name, '\t', id.uuid, '\t', origin.cachepath)
    end
end
