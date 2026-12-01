"""
The GPU kernels of an app, for its module: which ones the app needed when it was
operated natively, and those compiled into the image of a package.

Lava compiles a kernel when it is first launched and keeps the result with the code
instance it was compiled from (GPUCompiler). A code instance that is made while a
package is precompiled goes into the package's image, results included. So the kernels
are compiled again, from the list of what the app needed, while a package of the
module is precompiled: a page then finds them, where it would otherwise compile each
one itself, every time it is opened.
"""
module WhiskBonitoLavaExt

using WhiskBonito, Lava
using Lava: GPUCompiler
import Serialization
using PrecompileTools: @compile_workload

"A kernel as it is written down: the signature of its method instance, and the settings it is compiled with."
const Kernel = Tuple{Type,GPUCompiler.CompilerConfig}

"""
Whether `job` is of a stage of a graphics pipeline, vertex or fragment. Those are
compiled for a pipeline of a device (Mantle), not kept as kernels are, and what they
are compiled from is no kernel.
"""
is_stage(job::GPUCompiler.CompilerJob) =
    job.source.specTypes.parameters[1] <: Union{Lava.VertexWrapper,Lava.FragmentWrapper}

function WhiskBonito.record_kernels(f, file::AbstractString)
    found = Set{Kernel}()
    finding = ReentrantLock()
    # (every lookup of a kernel is reported, compiled before or not, in any task; and so
    # is every stage of a graphics pipeline that is compiled, which is no kernel)
    note(job::GPUCompiler.CompilerJob) = (is_stage(job) || lock(() -> push!(found, (job.source.specTypes, job.config)), finding); nothing)
    note(job) = nothing
    result = GPUCompiler.with_compile_hook(f, note)
    # in one order, whichever the app happened to need them in: a file that differs
    # has its package compiled again
    kernels = sort!(collect(found); by = repr)
    mkpath(dirname(file))
    Serialization.serialize(file, kernels)
    @info "$(length(kernels)) GPU kernels were recorded"
    return result
end

function WhiskBonito.compile_kernels(file::AbstractString)
    isfile(file) || return 0
    include_dependency(file)
    kernels = Serialization.deserialize(file)::Vector{Kernel}
    # In a workload of PrecompileTools: Julia then keeps what is inferred in it with
    # the image of the package that is being precompiled, also for methods of other
    # packages, which kernels are.
    @compile_workload begin
        for (signature, config) in kernels
            types = signature.parameters
            instance = GPUCompiler.methodinstance(types[1], Tuple{types[2:end]...})
            Lava.compile_or_lookup(GPUCompiler.CompilerJob(instance, config))
        end
    end
    @info "$(length(kernels)) GPU kernels were compiled"
    return length(kernels)
end

end # module WhiskBonitoLavaExt
