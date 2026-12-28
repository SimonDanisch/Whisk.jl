# juliac raises the number of arguments up to which `print`, `cat` and the like are
# specialized, but only after the program is loaded. A call made before that leaves the
# `Vararg` version in the dispatch cache, which the compiler then compiles while the
# module, where the raised limit applies, looks for the exact one. So raise them first.
for (name, limit) in (:throw_boundserror => 5, :throw_eachindex_mismatch_indices => 5, :_throw_boundserror_indices => 5,
        :print => 10, :println => 10, :print_to_string => 10,
        :_cat => 10, :__cat => 10, :__cat_offset! => 10, :cat_size_shape => 10, :_cat_size_shape => 10)
    isdefined(Base, name) && setfield!(typeof(getglobal(Base, name)).name, :max_args, Int32(limit), :monotonic)
end
