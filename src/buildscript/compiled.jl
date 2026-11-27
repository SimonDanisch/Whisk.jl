# Recording what a program compiles.
#
# Run as the program of an ordinary Julia process by `Whisk.observe_compilation`:
#
#     julia --trace-compile=<trace> compiled.jl <user file> <warm-up file>
#
# The process loads the user's file and runs the code in the warm-up file. Julia's
# compile trace then holds one `precompile(Tuple{...})` statement for every method
# instance the JIT compiled on the way. An untrimmed image is built with those
# statements, so that the same code finds compiled methods in the wasm module, where
# nothing can be compiled any more and the alternative is the interpreter.
Base.include(Main, ARGS[1])
Base.include(Main, ARGS[2])
