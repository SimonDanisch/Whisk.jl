using Test, Bonito, WhiskBonito
import WhiskHost

const WebSockets = Bonito.HTTP.WebSockets

"Whatever arrives next at `socket`, as bytes."
arriving(socket) = Vector{UInt8}(WebSockets.receive(socket))

@testset "WhiskBonito" begin
    # A page host between a program in ordinary Julia and a page: here the page is a
    # WebSocket client that does what the host's page does in a browser.
    @testset "page host" begin
        host = PageHost(; port = 8597)
        address = page_url(host)
        messages_address = replace(address, "http://" => "ws://") * "whisk-messages"
        try
            shell = Bonito.HTTP.get(address)
            @test shell.status == 200
            @test occursin("whisk-messages", String(shell.body))

            # a page that is open already is told to load anew, and the next one counts
            reloaded = Channel{Vector{UInt8}}(1)
            first_page = @async WebSockets.open(messages_address) do socket
                put!(reloaded, arriving(socket))
            end
            @test timedwait(() -> host.socket !== nothing, 10) === :ok
            waiting = @async WhiskBonito.fresh_page(host; seconds = 20)
            @test take!(reloaded) == UInt8[WhiskBonito.TO_PAGE.reload]
            wait(first_page)

            WebSockets.open(messages_address) do socket
                incoming = fetch(waiting)
                # what the program posts arrives in the page
                WhiskHost.post("Pthe page")
                @test String(arriving(socket)) == "Pthe page"
                WhiskHost.post(UInt8[WhiskBonito.TO_PAGE.bonito, 0x01, 0x02])
                @test arriving(socket) == UInt8[WhiskBonito.TO_PAGE.bonito, 0x01, 0x02]
                # what the page sends arrives as that page's messages
                WebSockets.send(socket, UInt8[0x07, 0x08, 0x09])
                @test take!(incoming) == UInt8[0x07, 0x08, 0x09]
                # what the program publishes is served to the page
                script = WhiskHost.object_url(Vector{UInt8}(codeunits("export const answer = 42;")), "text/javascript")
                @test startswith(script, "/whisk-object/")
                served = Bonito.HTTP.get(rstrip(address, '/') * script)
                @test String(served.body) == "export const answer = 42;"
                @test Bonito.HTTP.header(served, "Content-Type") == "text/javascript"
            end
            @test Bonito.HTTP.get(address * "whisk-object/100000"; status_exception = false).status == 404
        finally
            close(host)
        end
        # a closed host takes nothing more: what is posted now is for the next one
        @test istaskdone(host.carrying)
        WhiskHost.post("Pfor the next host")
        next = PageHost(; port = 8597)
        try
            WebSockets.open(replace(page_url(next), "http://" => "ws://") * "whisk-messages") do socket
                @test String(arriving(socket)) == "Pfor the next host"
            end
        finally
            close(next)
        end
    end

    # An app served to a page that is not there: what the page would do is done by
    # `interact`, widget by widget.
    @testset "an app without a page" begin
        clicks = Ref(0)
        seen = Ref{Any}()
        app = App() do session
            slider = Bonito.Slider(1:5)
            button = Bonito.Button("count")
            on(_ -> clicks[] += 1, session, button.value)
            DOM.div(slider, button, map(value -> "at $value", slider.value))
        end
        exercise(app) do frontend
            interact(frontend)
            seen[] = (widgets = length(frontend.session.connection.widgets), page = frontend.page)
        end
        @test seen[] == (widgets = 2, page = nothing)
        @test clicks[] >= 1
    end
end
