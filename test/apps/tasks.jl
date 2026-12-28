# Exercises Julia tasks and the event loop: tasks that run concurrently and hand values
# to each other, tasks that finish, timers, and waiting for the host.

# a producer task and the calling task alternate on an unbuffered channel
Base.@ccallable function tasks_channel(n::Int64)::Int64
    channel = Channel{Int64}(0)
    producer = @async begin
        for i in 1:n
            put!(channel, i)
        end
        close(channel)
    end
    total = 0
    for value in channel
        total += value
    end
    wait(producer)
    return total
end

# many short-lived tasks, each started, run to its end and collected
Base.@ccallable function tasks_many(n::Int64)::Int64
    total = 0
    for round in 1:n
        tasks = [@async(i * round) for i in 1:10]
        total += sum(fetch, tasks; init = 0)
    end
    return total
end

# the event loop: a sleeping task, and a timer whose callback runs as a task
Base.@ccallable function tasks_sleep(milliseconds::Int64)::Float64
    start = time_ns()
    fired = Ref(0)
    timer = Timer(_ -> fired[] += 1, 0.001; interval = 0.002)
    sleep(milliseconds / 1000)
    close(timer)
    elapsed = (time_ns() - start) / 1e6
    return fired[] > 0 ? elapsed : -1.0
end

# an error in a task reaches whoever waits for it
Base.@ccallable function tasks_error()::Int64
    task = @async error("failed on purpose")
    try
        wait(task)
    catch err
        return err isa TaskFailedException ? 1 : 2
    end
    return 0
end

# a task that captures no variables, which nothing in the warm-up starts
const FINISHED = Ref(0)
Base.@ccallable function tasks_constant()::Int64
    wait(@async FINISHED[] += 1)
    return FINISHED[]
end

Base.@ccallable tasks_print()::Int64 = write(stderr, "printed by a test\n")
