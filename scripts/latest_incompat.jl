# Version incompatibilities that keep packages from their latest versions.
#
# This assumes that every tracked package is on its latest registered version
# and checks what in the dependency information (with the global overrides applied)
# makes this impossible for each package that isn't on its latest version.
# Issues with the package content (JLL products, build files, missing commits etc.)
# are not considered.

const latest_incompat_file = "latest_incompat.toml"

latest_version(pkginfo) = maximum(keys(pkginfo.version_info))

# Hard dependencies of version `ver` of a package
function pkg_hard_deps(pkginfo, ver)
    deps = Set{Base.UUID}()
    for (vrange, vdeps) in pkginfo.deps
        ver in vrange || continue
        union!(deps, values(vdeps))
    end
    return deps
end

# Compat for the hard dependencies on tracked packages of version `ver` of a package
# from `compat_info` (from `get_compat_info` or `pkginfo_compat`).
function tracked_deps_compat(ctx::Context, pkginfo, ver, compat_info)
    res = Dict{Base.UUID,Pkg.Versions.VersionSpec}()
    haskey(compat_info, ver) || return res
    deps = pkg_hard_deps(pkginfo, ver)
    for (dep, spec) in compat_info[ver]
        if dep in deps && haskey(ctx.packages_info, dep)
            res[dep] = spec
        end
    end
    return res
end

# The latest version of all tracked packages
# and their compat for tracked packages at that version.
struct LatestState
    latest::Dict{Base.UUID,VersionNumber}
    compat::Dict{Base.UUID,Dict{Base.UUID,Pkg.Versions.VersionSpec}}
end

function LatestState(ctx::Context)
    latest = Dict{Base.UUID,VersionNumber}()
    compat = Dict{Base.UUID,Dict{Base.UUID,Pkg.Versions.VersionSpec}}()
    for uuid in keys(ctx.packages_info)
        pkgentry = ctx.registry[uuid]
        pkginfo = registry_info(ctx.registry, pkgentry)
        ver = latest_version(pkginfo)
        latest[uuid] = ver
        compat[uuid] = tracked_deps_compat(ctx, pkginfo, ver,
                                           get_compat_info(ctx, pkgentry))
    end
    return LatestState(latest, compat)
end

# A package that is incompatible with another one when both are on the latest version
struct IncompatDep
    uuid::Base.UUID
    # Latest version of the other package
    version::VersionNumber
    # The compat that is not satisfied
    # (of the dependent for this package, or of this package for the dependency)
    compat::Pkg.Versions.VersionSpec
end

struct LatestIncompat
    version::VersionNumber
    latest::VersionNumber
    # Only the hard dependencies (`deps` and `unknown`) are filled in.
    missing_deps::MissingDepsInfo
    # Latest versions of tracked packages that do not allow the latest version of this package
    dependents::Vector{IncompatDep}
    # Tracked dependencies whose latest version is not allowed by the latest version
    # of this package
    dependencies::Vector{IncompatDep}
end

has_incompat(info::LatestIncompat) =
    !isempty(info.missing_deps.deps) || !isempty(info.missing_deps.unknown) ||
    !isempty(info.dependents) || !isempty(info.dependencies)

"""
    compute_latest_incompat(ctx, state=LatestState(ctx))

Return the incompatibilities for each tracked package that is not on its latest version
assuming that all tracked packages are on their latest version.
"""
function compute_latest_incompat(ctx::Context, state::LatestState=LatestState(ctx))
    res = Dict{Base.UUID,LatestIncompat}()
    for (uuid, arch_info) in ctx.packages_info
        ver = VersionNumber(arch_info["Status"]["version"])
        latest = state.latest[uuid]
        ver == latest && continue
        missing_deps = MissingDepsInfo()
        check_missing_deps(ctx, ctx.registry[uuid], latest,
                           get(arch_info["Pkg"], "is_jll", false), missing_deps)
        # Weak dependencies do not prevent a version from being used.
        empty!(missing_deps.weak_deps)
        dependencies = IncompatDep[]
        for (dep, spec) in state.compat[uuid]
            dep_latest = state.latest[dep]
            if !(dep_latest in spec)
                push!(dependencies, IncompatDep(dep, dep_latest, spec))
            end
        end
        res[uuid] = LatestIncompat(ver, latest, missing_deps, IncompatDep[], dependencies)
    end
    for (uuid, compat) in state.compat
        for (dep, spec) in compat
            info = get(res, dep, nothing)
            info === nothing && continue
            if !(info.latest in spec)
                push!(info.dependents, IncompatDep(uuid, state.latest[uuid], spec))
            end
        end
    end
    return res
end

function todict(ctx::Context, info::IncompatDep)
    return Dict{String,Any}("name"=>ctx.packages_info[info.uuid]["Pkg"]["name"],
                            "uuid"=>string(info.uuid),
                            "version"=>string(info.version),
                            "compat"=>string(info.compat))
end

function todict(ctx::Context, info::LatestIncompat)
    res = Dict{String,Any}("version"=>string(info.version),
                           "latest"=>string(info.latest))
    if !isempty(info.missing_deps.deps)
        res["missing_deps"] = get_pkg_uuid_names(ctx, info.missing_deps.deps)
    end
    if !isempty(info.missing_deps.unknown)
        res["unknown_deps"] = sort!([string(uuid) for uuid in info.missing_deps.unknown])
    end
    for (key, deps) in (("dependents", info.dependents),
                        ("dependencies", info.dependencies))
        isempty(deps) && continue
        res[key] = sort!([todict(ctx, dep) for dep in deps],
                         by=x->(x["name"], x["uuid"]))
    end
    return res
end

const latest_incompat_header = """
# Generated by scripts/check_update.jl, do not edit.
#
# For each package not on its latest version, what in the dependency information
# prevents it from being on the latest version if all packages are on their latest
# version. Issues with the package content are not included.
#
# * missing_deps/unknown_deps: dependencies of the latest version that aren't tracked
# * dependents: packages whose latest version (`version`) has a `compat`
#   that does not allow the latest version of this package
# * dependencies: packages whose latest version (`version`) is not allowed by
#   the `compat` of the latest version of this package

"""

function write_latest_incompat(ctx::Context)
    res = Dict{String,Any}()
    for (uuid, info) in compute_latest_incompat(ctx)
        has_incompat(info) || continue
        name = ctx.packages_info[uuid]["Pkg"]["name"]
        d = todict(ctx, info)
        d["uuid"] = string(uuid)
        res[name] = d
    end
    content = latest_incompat_header * toml_print(res)
    path = joinpath(ctx.pkgsdir, latest_incompat_file)
    if isfile(path) && read(path, String) == content
        return false
    end
    write(path, content)
    return true
end
