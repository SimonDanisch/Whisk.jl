# Pack a runtime built in dist/<release> as the artifact Whisk downloads, and name it
# in Whisk's Artifacts.toml. Run in an environment that has Whisk:
#
#     include("substrate/package.jl")
#     package_runtime("out"; build = 1)      # -> out/whisk-runtime-1.12.7.tar.gz
#
# The archive then has to be uploaded as an asset of the release `runtime-<release>-<build>`
# of the repository, which is where Artifacts.toml says it is.

using Pkg.Artifacts: create_artifact, archive_artifact, bind_artifact!
using Whisk

"""
    package_runtime(output; build, version = VERSION, repository) -> archive

Write the runtime for the Julia release of `version` (built by `build64.sh`) as
`output/whisk-runtime-<release>.tar.gz` and bind it in Whisk's `Artifacts.toml` to the
asset of that name in the release `runtime-<release>-<build>` of `repository`.

`build` counts the runtimes published for one Julia release: a runtime changes when a
library is added to it or the platform layer is fixed, and a published archive is
never replaced.
"""
function package_runtime(output::AbstractString; build::Integer, version::VersionNumber = VERSION,
                         repository::AbstractString = "https://github.com/SimonDanisch/Whisk.jl")
    release = VersionNumber(version.major, version.minor, version.patch)
    built = joinpath(@__DIR__, "dist", string(release))
    isdir(built) || error("there is no runtime for Julia $release in $built: build64.sh writes it")
    Whisk.index_runtime(built)
    tree = create_artifact() do directory
        files = [joinpath(built, name) for name in readdir(built)]
        for file in [files; joinpath(@__DIR__, "THIRD_PARTY.md")]
            target = joinpath(directory, basename(file))
            cp(file, target)
            # the mode is part of the tree hash, and none of this is executable
            chmod(target, 0o644)
        end
    end
    archive = joinpath(mkpath(output), "whisk-runtime-$release.tar.gz")
    sha256 = archive_artifact(tree, archive)
    url = "$repository/releases/download/runtime-$release-$build/$(basename(archive))"
    bind_artifact!(joinpath(pkgdir(Whisk), "Artifacts.toml"), Whisk.artifact_name(release), tree;
                   download_info = [(url, sha256)], lazy = true, force = true)
    return archive
end
