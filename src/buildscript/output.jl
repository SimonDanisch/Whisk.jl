# juliac's trim patches leave `stdout` and `stderr` as the streams of the compiling process, whose handles are gone in
# a module, and turn logging off. Both work in a module. Also loaded for the warm-up, which records what printing needs.

@eval Base function reinit_stdio()
    global stdout = fdio(Cint(1))
    global stderr = fdio(Cint(2))
    return nothing
end

@eval Base.CoreLogging @inline function current_logger_for_env(std_level::LogLevel, group, _module)
    state = current_logstate()
    return std_level >= state.min_enabled_level ? state.logger : nothing
end
