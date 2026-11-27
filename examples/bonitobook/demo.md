# Julia in the browser

This notebook runs without a server. Julia, BonitoBook and Makie are compiled to a
WebAssembly module, and every cell below is evaluated in this page.

```julia (editor=true, logging=false, output=true)
using WGLMakie
xs = range(0, 4pi; length = 200)
lines(xs, sin.(xs) .* exp.(-xs ./ 8); axis = (; title = "computed in the browser"))
```

```julia (editor=true, logging=false, output=true)
using LinearAlgebra
A = [2.0 1 0; 1 3 1; 0 1 4]
eigvals(A)
```

```julia (editor=true, logging=true, output=true)
println("Julia ", VERSION, " on ", Sys.ARCH)
sum(abs2, 1:10)
```
