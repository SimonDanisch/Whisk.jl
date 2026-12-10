# Pack a runtime built in dist/<release> as the artifact Whisk downloads, and name it
# in Whisk's Artifacts.toml. Run in an environment that has Whisk:
#
#     include("substrate/package.jl")
#     package_runtime("out"; build = 1)      # -> out/whisk-runtime-1.12.7.tar.gz
#
# The archive then has to be uploaded as an asset of the release `runtime-<release>-<build>`
# of the repository, which is where Artifacts.toml says it is.
#
# The compiler of a runtime (build-llvm.sh) is an artifact of its own, packed the same way:
#
#     package_compiler("out"; build = 1)     # -> out/whisk-compiler-1.12.7.tar.gz, for the
#                                            #    release `compiler-<release>-<build>`

using Pkg.Artifacts: create_artifact, archive_artifact, bind_artifact!
using Whisk

"""
    package_runtime(output; build, version = VERSION, repository, artifacts_toml) -> archive

Write the runtime for the Julia release of `version` (built by `build64.sh`) as
`output/whisk-runtime-<release>.tar.gz` and bind it in `artifacts_toml` to the
asset of that name in the release `runtime-<release>-<build>` of `repository`.

`build` counts the runtimes published for one Julia release: a runtime changes when a
library is added to it or the platform layer is fixed, and a published archive is
never replaced.
"""
function package_runtime(output::AbstractString; build::Integer, version::VersionNumber = VERSION,
                         repository::AbstractString = "https://github.com/SimonDanisch/Whisk.jl",
                         artifacts_toml::AbstractString = joinpath(pkgdir(Whisk), "Artifacts.toml"))
    release = VersionNumber(version.major, version.minor, version.patch)
    built = joinpath(@__DIR__, "dist", string(release))
    isdir(built) || error("there is no runtime for Julia $release in $built: build64.sh writes it")
    Whisk.index_runtime(built)
    tree = create_artifact() do directory
        # (the compiler, in a directory of its own, is another artifact: package_compiler)
        files = filter(isfile, [joinpath(built, name) for name in readdir(built)])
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
    bind_artifact!(artifacts_toml, Whisk.artifact_name(release), tree;
                   download_info = [(url, sha256)], lazy = true, force = true)
    return archive
end

"""
    package_compiler(output; build, version = VERSION, repository, artifacts_toml) -> archive

Write the compiler for the Julia release of `version` (Julia's code generator and LLVM
as one object, built by `build-llvm.sh`) as `output/whisk-compiler-<release>.tar.gz`
and bind it in `artifacts_toml` to the asset of that name in the release
`compiler-<release>-<build>` of `repository`. It is an artifact of its own because it
is several times the size of the runtime, and only modules that compile at run time
need it.
"""
function package_compiler(output::AbstractString; build::Integer, version::VersionNumber = VERSION,
                          repository::AbstractString = "https://github.com/SimonDanisch/Whisk.jl",
                          artifacts_toml::AbstractString = joinpath(pkgdir(Whisk), "Artifacts.toml"))
    release = VersionNumber(version.major, version.minor, version.patch)
    object = joinpath(@__DIR__, "dist", string(release), "compiler", "compiler.o")
    isfile(object) || error("there is no compiler for Julia $release in $(dirname(object)): build-llvm.sh writes it")
    # with the index of what the compiler offers by name (LLVM's C interface)
    index = Whisk.index_compiler(object)
    tree = create_artifact() do directory
        for file in (object, index, joinpath(@__DIR__, "THIRD_PARTY.md"))
            target = joinpath(directory, basename(file))
            cp(file, target)
            chmod(target, 0o644)
        end
    end
    archive = joinpath(mkpath(output), "whisk-compiler-$release.tar.gz")
    sha256 = archive_artifact(tree, archive)
    url = "$repository/releases/download/compiler-$release-$build/$(basename(archive))"
    bind_artifact!(artifacts_toml, Whisk.compiler_artifact_name(release), tree;
                   download_info = [(url, sha256)], lazy = true, force = true)
    return archive
end

"""
    package_bootstrap(output, directory; build, repository, artifacts_toml) -> archive

Package the output of `Whisk.prepare_bootstrap` and bind it as the platform-neutral
bootstrap artifact of its Julia release. Upload the archive to the corresponding
`bootstrap-<release>-<build>` release alongside the other build artifacts.
"""
function package_bootstrap(output::AbstractString, directory::AbstractString; build::Integer,
                           repository::AbstractString = "https://github.com/SimonDanisch/Whisk.jl",
                           artifacts_toml::AbstractString = joinpath(pkgdir(Whisk), "Artifacts.toml"))
    bootstrap = Whisk.portable_bootstrap(directory)
    release = bootstrap.runtime.version
    tree = create_artifact() do target
        Whisk.copy_tree(path -> endswith(path, ".linked-from"), directory, target)
        cp(joinpath(@__DIR__, "THIRD_PARTY.md"), joinpath(target, "THIRD_PARTY.md"); force = true)
    end
    archive = joinpath(mkpath(output), "whisk-bootstrap-$release.tar.gz")
    sha256 = archive_artifact(tree, archive)
    url = "$repository/releases/download/bootstrap-$release-$build/$(basename(archive))"
    bind_artifact!(artifacts_toml, Whisk.bootstrap_artifact_name(release), tree;
                   download_info = [(url, sha256)], lazy = true, force = true)
    return archive
end
