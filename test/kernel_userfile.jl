# Program for the kernel-correctness suite: exposes every test kernel as a
# `Base.@ccallable` entry point.
include(joinpath(@__DIR__, "kernels.jl"))
using .WhiskTestKernels

Base.@ccallable test_k01()::Float64 = WhiskTestKernels.k01_arith()
Base.@ccallable test_k02()::Float64 = WhiskTestKernels.k02_float()
Base.@ccallable test_k03()::Float64 = WhiskTestKernels.k03_mapreduce()
Base.@ccallable test_k04()::Float64 = WhiskTestKernels.k04_sort()
Base.@ccallable test_k05()::Float64 = WhiskTestKernels.k05_dict()
Base.@ccallable test_k06()::Float64 = WhiskTestKernels.k06_string()
Base.@ccallable test_k07()::Float64 = WhiskTestKernels.k07_int128()
Base.@ccallable test_k08()::Float64 = WhiskTestKernels.k08_closure()
Base.@ccallable test_k09()::Float64 = WhiskTestKernels.k09_kwargs()
Base.@ccallable test_k10()::Float64 = WhiskTestKernels.k10_comprehension()
Base.@ccallable test_k11()::Float64 = WhiskTestKernels.k11_nan()
Base.@ccallable test_k12()::Float64 = WhiskTestKernels.k12_rational()
Base.@ccallable test_k13()::Float64 = WhiskTestKernels.k13_float16()
Base.@ccallable test_k14()::Float64 = WhiskTestKernels.k14_addrspace()
