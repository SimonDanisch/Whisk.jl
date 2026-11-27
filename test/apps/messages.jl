# A program that keeps running and talks to its host by messages: it replies to each
# message with the bytes reversed, until the message "stop".

include(joinpath(@__DIR__, "..", "..", "src", "host", "WhiskHost.jl"))

# A timer runs alongside, as background work the event loop has to keep serving while
# the program waits for the host.
Base.@ccallable function messages_serve()::Int64
    ticks = Ref(0)
    timer = Timer(_ -> ticks[] += 1, 0.001; interval = 0.001)
    served = 0
    for message in WhiskHost.messages()
        String(copy(message)) == "stop" && break
        WhiskHost.post(reverse(message))
        served += 1
    end
    close(timer)
    WhiskHost.post(ticks[] > 0 ? "the timer ran" : "the timer did not run")
    return served
end
