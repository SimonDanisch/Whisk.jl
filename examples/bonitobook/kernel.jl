# The base image of a module that runs programs it was not built with: Julia itself,
# the message channel to the host, and one entry point that evaluates source text.
#
# Everything else is a package: compiled on its own as a package image, linked into the
# module, and loaded by `using` (see `Whisk.build`, `packages`). The page starts its
# program by evaluating a line of Julia, for example `using MyApp; MyApp.serve()`.

include(joinpath(@__DIR__, "..", "..", "src", "host", "WhiskHost.jl"))
include(joinpath(@__DIR__, "..", "..", "test", "apps", "cell.jl"))
