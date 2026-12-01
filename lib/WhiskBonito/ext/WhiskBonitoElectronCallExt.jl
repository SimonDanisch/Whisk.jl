"""
The browser that a `PageHost`'s page is opened in while a module is built: a window
of Electron that is never shown.
"""
module WhiskBonitoElectronCallExt

using WhiskBonito, ElectronCall

"""
    WhiskBonito.browser(url; width = 1200, height = 900, arguments = ...) -> application

A window of Electron on `url` that has WebGPU on the GPU of the machine. It does not
appear on a desktop and takes no focus: Electron runs without a display
(`--ozone-platform=headless`), with ANGLE on Vulkan, which is what lets a WebGPU canvas
be presented there. `arguments` are Electron's, for a machine where others are needed
(one without a GPU, for instance). `close(application)` ends it.
"""
function WhiskBonito.browser(url::AbstractString; width::Integer = 1200, height::Integer = 900,
                             arguments::Vector{String} = ["--enable-unsafe-webgpu", "--enable-features=Vulkan",
                                                          "--ignore-gpu-blocklist", "--ozone-platform=headless",
                                                          "--use-angle=vulkan"])
    application = ElectronCall.Application(; additional_electron_args = [arguments; "--user-data-dir=$(mktempdir())"])
    # a window that is not shown paints no frames unless it is rendered offscreen
    window = ElectronCall.Window(application, ElectronCall.URI("about:blank"); width, height, show = false,
                                 webPreferences = Dict{String,Any}("offscreen" => true, "backgroundThrottling" => false))
    shown = run(application, "(() => { const w = require('electron').BrowserWindow.fromId($(window.id)); return [w.isVisible(), w.isFocused()]; })()")
    shown == [false, false] || error("the browser's window is visible or has the focus: $shown")
    run(application, "(() => { require('electron').BrowserWindow.fromId($(window.id)).loadURL($(repr(url))); return 1; })()")
    return application
end

end # module WhiskBonitoElectronCallExt
