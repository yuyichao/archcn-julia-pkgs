#!/usr/bin/julia

using Pkg
using TOML

include("Resolve/Resolve.jl")
include("info_cache.jl")

const project_toml_names = ("Project.toml", "JuliaProject.toml")

_get(d, key, default) = if d === nothing
    return default
else
    return get(d, key, default)
end

toml_print(x) = sprint(x) do io, x
    TOML.print(io, x, sorted=true)
end

const use_compress = :uncompressed_compat in fieldnames(Pkg.Registry.VersionInfo)

if use_compress
    registry_info(reg, pkgentry) = Pkg.Registry.registry_info(pkgentry)
    # Copy the compat since the registry caches the uncompressed version
    # and `get_compat_info` modifies the returned value.
    pkginfo_compat(pkginfo) = Dict(ver=>copy(compat) for (ver, compat)
                                   in Pkg.Registry.compat_info(pkginfo))
    pkginfo_weak_compat(pkginfo) = Pkg.Registry.weak_compat_info(pkginfo)
else
    registry_info(reg, pkgentry) = Pkg.Registry.registry_info(reg, pkgentry)
    function decompress_ver_range(pkginfo, dict::Dict{K,T}) where {K,T}
        res = Dict{VersionNumber,T}()
        for (ver, _) in pkginfo.version_info
            res[ver] = T()
            for (vr, val) in dict
                if ver in vr
                    merge!(res[ver], val)
                end
            end
        end
        return res
    end
    function pkginfo_compat(pkginfo)
        res = decompress_ver_range(pkginfo, pkginfo.compat)
        for (vr, deps) in pkginfo.deps
            for (ver, compat) in res
                ver in vr || continue
                for dep in deps
                    if !haskey(compat, dep)
                        compat[dep] = Pkg.Versions.VersionSpec("*")
                    end
                end
            end
        end
        return res
    end
    pkginfo_weak_compat(pkginfo) = decompress_ver_range(pkginfo, pkginfo.weak_compat)
end

function find_general_registry()
    Pkg.Registry.update("General")
    for reg in Pkg.Registry.reachable_registries()
        if reg.name == "General"
            return reg
        end
    end
end

function load_packages(pkgsdir)
    res = Dict{Base.UUID,Any}()
    paths = Dict{Base.UUID,String}()
    for dir in readdir(pkgsdir, join=true)
        isdir(dir) || continue
        try
            d = TOML.parsefile(joinpath(dir, "info.toml"))
            uuid = Base.UUID(d["Pkg"]["uuid"])
            res[uuid] = d
            paths[uuid] = dir
        catch e
            @error e
        end
    end
    return res, paths
end

function get_pkg_uuids(registry::Pkg.Registry.RegistryInstance, pkg)
    if length(pkg) == 36 && contains(pkg, "-")
        return [Base.UUID(pkg)]
    end
    return Pkg.Registry.uuids_from_name(registry, pkg)
end

function get_unique_uuid(reg_or_ctx, pkg)
    uuids = get_pkg_uuids(reg_or_ctx, pkg)
    if length(uuids) == 0
        error("Package $(pkg) not found in registry")
    elseif length(uuids) > 1
        error("Package $(pkg) not unique in registry")
    end
    return uuids[1]
end

struct RemoveDeps
    version::Pkg.Versions.VersionSpec
    remove::Vector{Base.UUID}
end

# These are stored in global info instead of the package info
# since we may need this before we add the package
# and won't have a package info to add it to
function load_remove_deps(registry, global_info)
    remove_deps = Dict{Base.UUID,Vector{RemoveDeps}}()

    _remove_deps = _get(get(global_info, "Overrides", nothing), "RemoveDeps", nothing)
    if _remove_deps === nothing
        return remove_deps
    end

    for _r in _remove_deps
        uuid = get_unique_uuid(registry, _r["pkg"])
        rs = get!(remove_deps, uuid) do
            return RemoveDeps[]
        end
        push!(rs, RemoveDeps(Pkg.Versions.semver_spec(_r["version"]),
                             [get_unique_uuid(registry, p) for p in _r["remove"]]))
    end

    return remove_deps
end

struct DepsVersionOvr
    version::Pkg.Versions.VersionSpec
    dep::Base.UUID
    depversion::Pkg.Versions.VersionSpec
end

function load_deps_version_ovr(registry, global_info)
    deps_version_ovr = Dict{Base.UUID,Vector{DepsVersionOvr}}()

    _deps_version_ovr = _get(get(global_info, "Overrides", nothing),
                             "DepsVersion", nothing)
    if _deps_version_ovr === nothing
        return deps_version_ovr
    end

    for _r in _deps_version_ovr
        uuid = get_unique_uuid(registry, _r["pkg"])
        rs = get!(deps_version_ovr, uuid) do
            return DepsVersionOvr[]
        end
        push!(rs, DepsVersionOvr(Pkg.Versions.semver_spec(_r["version"]),
                                 get_unique_uuid(registry, _r["dep"]),
                                 Pkg.Versions.semver_spec(_r["depversion"])))
    end

    return deps_version_ovr
end

struct Context
    pkgsdir::String
    workdir::String
    registry::Pkg.Registry.RegistryInstance
    packages_info::Dict{Base.UUID,Any}
    global_info::Dict{String,Any}
    package_paths::Dict{Base.UUID,String}
    remove_deps::Dict{Base.UUID,Vector{RemoveDeps}}
    deps_version_ovr::Dict{Base.UUID,Vector{DepsVersionOvr}}
    _packages_info::Dict{Base.UUID,Any}
    _global_info::Dict{String,Any}
    info_cache::InfoCache
    # Results of commit lookup for (uuid, version) in this run,
    # including the ones that are not found (which are not stored in info_cache).
    commit_results::Dict{Tuple{Base.UUID,VersionNumber},Any}
    lock::ReentrantLock
    function Context()
        pkgsdir = joinpath(@__DIR__, "../pkgs")
        workdir = get(ENV, "JL_ARCHCN_WORKDIR",
                      joinpath(Base.DEPOT_PATH[1], "archcn"))
        mkpath(workdir)
        info_cache = InfoCache(get(ENV, "JL_ARCHCN_INFO_CACHE",
                                   joinpath(workdir, "infocache")))
        registry = find_general_registry()
        packages_info, paths = load_packages(pkgsdir)
        global_info = TOML.parsefile(joinpath(pkgsdir, "global.toml"))
        return new(pkgsdir, workdir, registry, packages_info, global_info, paths,
                   load_remove_deps(registry, global_info),
                   load_deps_version_ovr(registry, global_info),
                   deepcopy(packages_info), deepcopy(global_info), info_cache,
                   Dict{Tuple{Base.UUID,VersionNumber},Any}(), ReentrantLock())
    end
end

function write_back_info(ctx::Context)
    changed = false
    if ctx.global_info != ctx._global_info
        changed = true
        open(joinpath(ctx.pkgsdir, "global.toml"), "w") do io
            TOML.print(io, ctx.global_info)
        end
    end
    for (k, v) in ctx.packages_info
        if v == get(ctx._packages_info, k, nothing)
            continue
        end
        changed = true
        open(joinpath(ctx.package_paths[k], "info.toml"), "w") do io
            TOML.print(io, v, sorted=true)
        end
    end
    return changed
end

function get_pkg_uuid_names(ctx::Context, pkgs)
    info = Dict{String,Any}[]
    for uuid in pkgs
        entry = ctx.registry[uuid]
        push!(info, Dict{String,Any}("name"=>entry.name,
                                     "uuid"=>string(uuid)))
    end
    sort!(info, by=x->(x["name"], x["uuid"]))
    return info
end

# Where to find the source of a package version.
# This is looked up from the registry on the main thread
# since the registry may not be thread safe
# and is all the information needed to do the git operations,
# which may run on other threads.
struct PkgSource
    uuid::Base.UUID
    ver::VersionNumber
    name::String
    url::String
    tree::String
end

function PkgSource(ctx::Context, uuid, ver)
    pkgentry = ctx.registry[uuid]
    pkginfo = registry_info(ctx.registry, pkgentry)
    return PkgSource(uuid, ver, pkgentry.name, pkginfo.repo,
                     string(pkginfo.version_info[ver].git_tree_sha1))
end

gitcache_dir(ctx::Context) = joinpath(ctx.workdir, "gitcache")

# Note that the returned path is only valid until the repo is used again.
function checkout_pkg_ver(ctx::Context, uuid, ver)
    src = PkgSource(ctx, uuid, ver)
    return with_repo(src.url, src.name, gitcache_dir(ctx), need=src.tree) do repo
        reset_tree(repo, src.tree)
        return LibGit2.workdir(repo)
    end
end

# Get information computed from the content of the package source.
# The tree hash is always looked up from the registry
# but the information for each tree hash is cached.
# Thread safe.
function get_pkg_tree_info(f, ctx::Context, src::PkgSource, key)
    return get_tree_info(ctx.info_cache, src.tree, key) do
        return with_repo(src.url, src.name, gitcache_dir(ctx),
                         need=src.tree) do repo
            reset_tree(repo, src.tree)
            return f(LibGit2.workdir(repo))
        end
    end
end

struct NormalPkgInfo
    deps_build::Bool
    artifacts::Bool
end

get_pkg_extern_info(ctx::Context, uuid, ver) =
    get_pkg_extern_info(ctx, PkgSource(ctx, uuid, ver))
function get_pkg_extern_info(ctx::Context, src::PkgSource)
    info = get_pkg_tree_info(ctx, src, "extern") do repopath
        return Dict{String,Any}(
            "deps_build"=>isfile(joinpath(repopath, "deps/build.jl")),
            "artifacts"=>isfile(joinpath(repopath, "Artifacts.toml")))
    end
    return NormalPkgInfo(info["deps_build"], info["artifacts"])
end

# Returns product type => product name => product path
get_pkg_jll_products(ctx::Context, uuid, ver) =
    get_pkg_jll_products(ctx, PkgSource(ctx, uuid, ver))
function get_pkg_jll_products(ctx::Context, src::PkgSource)
    products = get_pkg_tree_info(collect_jll_products, ctx, src, "jll_products")
    # Make a copy so that the cached version won't be mutated
    return Dict{String,Dict{String,String}}(k=>Dict{String,String}(v)
                                            for (k, v) in products)
end

include("git_utils.jl")
include("jll_utils.jl")

struct MissingDepsInfo
    deps::Set{Base.UUID}
    weak_deps::Set{Base.UUID}
    unknown::Set{Base.UUID}
    function MissingDepsInfo()
        return new(Set{Base.UUID}(), Set{Base.UUID}(), Set{Base.UUID}())
    end
end

Base.isempty(info::MissingDepsInfo) =
    isempty(info.deps) && isempty(info.weak_deps) && isempty(info.unknown)

function todict(ctx::Context, info::MissingDepsInfo)
    res = Dict{String,Any}("type"=>"missing_deps")
    if !isempty(info.deps)
        res["deps"] = get_pkg_uuid_names(ctx, info.deps)
    end
    if !isempty(info.weak_deps)
        res["weak_deps"] = get_pkg_uuid_names(ctx, info.weak_deps)
    end
    if !isempty(info.unknown)
        res["unknown"] = sort!(collect(info.unknown))
    end
    return res
end

const JLLWrappers_UUID = Base.UUID("692b3bcd-3c85-4b1f-b108-f13ce0eb3210")
const LazyJLLWrappers_UUID = Base.UUID("21706172-204c-4d4f-5420-656854206f44")
# Wrapper generator packages used by JLLs, replaced by our own generated wrapper.
is_jll_wrappers_pkg(uuid) = uuid == JLLWrappers_UUID || uuid == LazyJLLWrappers_UUID

function get_compat_info(ctx::Context, pkgentry)
    pkginfo = registry_info(ctx.registry, pkgentry)
    compat_infos = pkginfo_compat(pkginfo)
    remove_deps = get(ctx.remove_deps, pkgentry.uuid, nothing)
    if remove_deps !== nothing
        for r in remove_deps
            for (ver, compat_info) in compat_infos
                ver in r.version || continue
                for d in r.remove
                    delete!(compat_info, d)
                end
            end
        end
    end
    deps_version_ovr = get(ctx.deps_version_ovr, pkgentry.uuid, nothing)
    if deps_version_ovr !== nothing
        for r in deps_version_ovr
            for (ver, compat_info) in compat_infos
                ver in r.version || continue
                if r.dep in keys(compat_info)
                    compat_info[r.dep] = r.depversion
                end
            end
        end
    end
    return compat_infos
end

function collect_latest_deps(ctx::Context, pkgentry, ver, latest_deps)
    for (uuid, ver) in get_compat_info(ctx, pkgentry)[ver]
        latest_deps[uuid] = true
    end
    pkginfo = registry_info(ctx.registry, pkgentry)
    weak_compat_info = pkginfo_weak_compat(pkginfo)
    if weak_compat_info !== nothing
        for (uuid, depver) in weak_compat_info[ver]
            get!(latest_deps, uuid, false)
        end
    end
end

function check_missing_deps(ctx::Context, pkgentry, new_ver, is_jll,
                            out::MissingDepsInfo)
    stdlibs = get(Dict{String,Any}, ctx.global_info, "StdLibs")
    pkginfo = registry_info(ctx.registry, pkgentry)

    compat_info = get_compat_info(ctx, pkgentry)[new_ver]
    for (uuid, ver) in compat_info
        if uuid == Pkg.Registry.JULIA_UUID || haskey(stdlibs, string(uuid))
            continue
        end
        if is_jll && is_jll_wrappers_pkg(uuid)
            continue
        end
        uuid in keys(ctx.packages_info) && continue
        if !haskey(ctx.registry, uuid)
            push!(out.unknown, uuid)
            continue
        end
        push!(out.deps, uuid)
    end

    _weak_compat_info = pkginfo_weak_compat(pkginfo)
    if _weak_compat_info === nothing
        return isempty(out.deps)
    end
    for (uuid, ver) in _weak_compat_info[new_ver]
        if uuid == Pkg.Registry.JULIA_UUID || haskey(stdlibs, string(uuid))
            continue
        end
        if is_jll && is_jll_wrappers_pkg(uuid)
            continue
        end
        uuid in keys(ctx.packages_info) && continue
        if !haskey(ctx.registry, uuid)
            push!(out.unknown, uuid)
            continue
        end
        push!(out.weak_deps, uuid)
    end
    # Do not treat missing weak dependencies as hard break
    return isempty(out.deps)
end

struct ExternInfo
    deps_build::Int8 # -1: removed, 1: added, 0: unchanged
    artifacts::Int8
end

Base.isempty(info::ExternInfo) = info.deps_build == 0 && info.artifacts == 0

function todict(ctx::Context, info::ExternInfo)
    res = Dict{String,Any}("type"=>"extern")
    if info.deps_build != 0
        res["deps_build"] = info.deps_build
    end
    if info.artifacts != 0
        res["artifacts"] = info.artifacts
    end
    return res
end

function check_extern(ctx::Context, arch_info, new_ver)
    arch_info_pkg = arch_info["Pkg"]
    has_deps_build = get(arch_info_pkg, "has_deps_build", false)
    has_artifacts = get(arch_info_pkg, "has_artifacts", false)
    info = get_pkg_extern_info(ctx, Base.UUID(arch_info_pkg["uuid"]), new_ver)
    return ExternInfo(info.deps_build - has_deps_build,
                      info.artifacts - has_artifacts)
end

struct PkgCommitMissing
    tree_hash::String
end

function todict(ctx::Context, info::PkgCommitMissing)
    return Dict{String,Any}("type"=>"commit_missing", "hash"=>info.tree_hash)
end

struct NotOnLatestInfo
    version::VersionNumber
    latest::VersionNumber
    dependent::Vector{Base.PkgId}
    dependency::Vector{Base.PkgId}
end

function todict(ctx::Context, info::NotOnLatestInfo)
    return Dict{String,Any}("type"=>"not_on_latest",
                            "version"=>string(info.version),
                            "latest"=>string(info.latest),
                            "dependent"=>["$(id.name) [$(id.uuid)]"
                                          for id in info.dependent],
                            "dependency"=>["$(id.name) [$(id.uuid)]"
                                           for id in info.dependency])
end

struct NotNeeded
    has_weak::Bool
end

function todict(ctx::Context, info::NotNeeded)
    res = Dict{String,Any}("type"=>"not_needed")
    if info.has_weak
        res["has_weak"] = true
    end
    return res
end

struct CheckError
    e
end

struct PackageVersionInfo
    issues::Dict{VersionNumber,Vector{Any}}
    good_versions::Set{VersionNumber}
    latest::VersionNumber
    PackageVersionInfo(latest) =
        new(Dict{VersionNumber,Vector{Any}}(), Set{VersionNumber}(), latest)
end

function need_check_version(new_ver, version, had_issues)
    new_ver >= version || return false
    # Only rescan current version if we had some issue for this package
    # to see if it is resolved.
    return new_ver != version || had_issues
end

# Gather the info from the package source needed by `find_new_versions`
# in parallel.
function prefetch_new_versions(ctx::Context)
    jobs = PrefetchJob[]
    for (uuid, arch_info) in ctx.packages_info
        pkginfo = registry_info(ctx.registry, ctx.registry[uuid])
        version = VersionNumber(arch_info["Status"]["version"])
        had_issues = haskey(arch_info, "Issues")
        is_jll = get(arch_info["Pkg"], "is_jll", false)
        for new_ver in keys(pkginfo.version_info)
            need_check_version(new_ver, version, had_issues) || continue
            push!(jobs, PrefetchJob(ctx, uuid, new_ver,
                                    extern=!is_jll, jll=is_jll))
        end
    end
    prefetch_pkg_info(ctx, jobs)
end

function find_new_versions(ctx::Context, uuid, version, latest_deps)
    pkgentry = ctx.registry[uuid]
    pkginfo = registry_info(ctx.registry, pkgentry)
    arch_info = ctx.packages_info[uuid]
    is_jll = get(arch_info["Pkg"], "is_jll", false)

    pkg_ver_info = PackageVersionInfo(maximum(keys(pkginfo.version_info)))
    had_issues = haskey(arch_info, "Issues")

    missing_deps_info = MissingDepsInfo()
    jll_changes = JLLChanges()
    for new_ver in keys(pkginfo.version_info)
        new_ver >= version || continue
        if new_ver == pkg_ver_info.latest
            collect_latest_deps(ctx, pkgentry, new_ver, latest_deps)
        end
        need_check_version(new_ver, version, had_issues) || continue
        ver_ok = true

        try
            ver_ok &= check_missing_deps(ctx, pkgentry, new_ver, is_jll,
                                         missing_deps_info)
        catch
            @show current_exceptions()
            ver_ok = false
            push!(get!(Vector{Any}, pkg_ver_info.issues, new_ver),
                  CheckError(current_exceptions()))
        end
        if !isempty(missing_deps_info)
            push!(get!(Vector{Any}, pkg_ver_info.issues, new_ver), missing_deps_info)
            missing_deps_info = MissingDepsInfo()
        end
        if is_jll
            try
                ver_ok &= check_jll_content(ctx, arch_info, new_ver, jll_changes)
            catch
                @show current_exceptions()
                ver_ok = false
                push!(get!(Vector{Any}, pkg_ver_info.issues, new_ver),
                      CheckError(current_exceptions()))
            end
            if !isempty(jll_changes)
                push!(get!(Vector{Any}, pkg_ver_info.issues, new_ver),
                      jll_changes)
                jll_changes = JLLChanges()
            end
        else
            try
                extern_info = check_extern(ctx, arch_info, new_ver)
                if !isempty(extern_info)
                    ver_ok = false
                    push!(get!(Vector{Any}, pkg_ver_info.issues, new_ver),
                          extern_info)
                end
            catch
                @show current_exceptions()
                ver_ok = false
                push!(get!(Vector{Any}, pkg_ver_info.issues, new_ver),
                      CheckError(current_exceptions()))
            end
        end

        if ver_ok
            push!(pkg_ver_info.good_versions, new_ver)
        end
    end

    return pkg_ver_info
end

function collect_messages(ctx::Context, uuid, info::PackageVersionInfo,
                          messages)
    arch_info = ctx.packages_info[uuid]
    if isempty(info.issues)
        delete!(arch_info, "Issues")
        return
    end
    empty_issue = []
    name = arch_info["Pkg"]["name"]
    old_issues = get(Dict{String,Any}, arch_info, "Issues")
    new_issues = Dict{String,Any}()
    for (ver, issues) in info.issues
        ver_str = string(ver)
        pkgprefix = "$(name)@$(ver_str) [$(uuid)]"
        for issue in issues
            if isa(issue, MissingDepsInfo)
                issue_dict = todict(ctx, issue)
                push!(get!(Vector{Any}, new_issues, ver_str), issue_dict)
                if issue_dict in get(old_issues, ver_str, empty_issue)
                    continue
                end
                push!(messages, "Missing dependencies for $(pkgprefix):\n$(toml_print(issue_dict))")
            elseif isa(issue, JLLChanges)
                issue_dict = todict(ctx, issue)
                push!(get!(Vector{Any}, new_issues, ver_str), issue_dict)
                if issue_dict in get(old_issues, ver_str, empty_issue)
                    continue
                end
                push!(messages, "JLL changed for $(pkgprefix):\n$(toml_print(issue_dict))")
            elseif isa(issue, ExternInfo)
                issue_dict = todict(ctx, issue)
                push!(get!(Vector{Any}, new_issues, ver_str), issue_dict)
                if issue_dict in get(old_issues, ver_str, empty_issue)
                    continue
                end
                push!(messages, "External dependencies changed for $(pkgprefix):\n$(toml_print(issue_dict))")
            elseif isa(issue, PkgCommitMissing)
                issue_dict = todict(ctx, issue)
                push!(get!(Vector{Any}, new_issues, ver_str), issue_dict)
                if issue_dict in get(old_issues, ver_str, empty_issue)
                    continue
                end
                push!(messages, "Package commit not found for $(pkgprefix):\n$(toml_print(issue_dict))")
            elseif isa(issue, NotOnLatestInfo)
                issue_dict = todict(ctx, issue)
                push!(get!(Vector{Any}, new_issues, ver_str), issue_dict)
                if issue_dict in get(old_issues, ver_str, empty_issue)
                    continue
                end
                push!(messages,
                      "Package not on latest version $(pkgprefix):\nLatest $(issue.latest)\n$(toml_print(issue_dict))")
            elseif isa(issue, NotNeeded)
                issue_dict = todict(ctx, issue)
                push!(get!(Vector{Any}, new_issues, ver_str), issue_dict)
                if issue_dict in get(old_issues, ver_str, empty_issue)
                    continue
                end
                push!(messages,
                      "Package not explicitly required and not needed as dependency: $(pkgprefix)")
            elseif isa(issue, CheckError)
                push!(messages,
                      "Error during version check for $(pkgprefix):\n$(sprint(print, issue.e))")
            else
                push!(messages, "Unknown issue for $(pkgprefix): $(issue)")
            end
        end
    end
    if isempty(new_issues)
        delete!(arch_info, "Issues")
    else
        arch_info["Issues"] = new_issues
    end
    return
end

function resolve_new_versions(ctx::Context, check_results, latest_deps)
    @info "Computing new versions"

    compat = Dict{Base.UUID,Dict{VersionNumber,
                                 Dict{Base.UUID,Pkg.Versions.VersionSpec}}}()
    compat_weak = Dict{Base.UUID,Dict{VersionNumber,Set{Base.UUID}}}()
    uuid_to_name = Dict{Base.UUID,String}()
    reqs = Dict{Base.UUID,Pkg.Versions.VersionSpec}()
    fixed = Dict{Base.UUID,Resolve.Fixed}()

    ver_ub = Pkg.Versions.VersionBound("*")

    for (uuid, arch_info) in ctx.packages_info
        versions = check_results[uuid].good_versions
        name = arch_info["Pkg"]["name"]
        uuid_to_name[uuid] = name
        cur_ver = VersionNumber(arch_info["Status"]["version"])
        reqs[uuid] = Pkg.Versions.VersionSpec(Pkg.Versions.VersionRange(
            Pkg.Versions.VersionBound(cur_ver), ver_ub))

        pkgentry = ctx.registry[uuid]
        pkginfo = registry_info(ctx.registry, pkgentry)

        push!(versions, cur_ver)

        _compat = Dict{VersionNumber,Dict{Base.UUID,Pkg.Versions.VersionSpec}}()
        compat[uuid] = _compat

        compat_info = get_compat_info(ctx, pkgentry)

        # deps = Set{Base.UUID}()
        for ver in versions
            # empty!(deps)
            deps = Set{Base.UUID}()
            for (vrange, vdeps) in pkginfo.deps
                ver in vrange || continue
                union!(deps, values(vdeps))
            end
            __compat = Dict{Base.UUID,Pkg.Versions.VersionSpec}()
            _compat[ver] = __compat
            if haskey(compat_info, ver)
                for (dep_uuid, dep_ver) in compat_info[ver]
                    if haskey(ctx.packages_info, dep_uuid) && (dep_uuid in deps)
                        __compat[dep_uuid] = dep_ver
                    end
                end
            end
        end
    end

    graph = Resolve.Graph(compat, compat_weak, uuid_to_name, reqs, fixed,
                          true, nothing)
    solution = Resolve.resolve(graph)
    prefetch_pkg_info(ctx, [PrefetchJob(ctx, uuid, ver, commit=true,
                                        arch_info=ctx.packages_info[uuid])
                            for (uuid, ver) in solution
                            if ver != VersionNumber(ctx.packages_info[uuid]["Status"]["version"])])
    for (uuid, ver) in solution
        arch_info = ctx.packages_info[uuid]
        arch_info_status = arch_info["Status"]
        old_version = VersionNumber(arch_info_status["version"])
        check_res = check_results[uuid]
        latest = check_res.latest
        if ver != latest
            dependent = Base.PkgId[]
            dependency = Base.PkgId[]
            pkg_compat = get(compat[uuid], latest, nothing)
            pkg_compat !== nothing && for (dep, verspec) in pkg_compat
                if !haskey(solution, dep) || !(solution[dep] in verspec)
                    push!(dependency, Base.PkgId(dep, uuid_to_name[dep]))
                end
            end
            for (dep, depver) in solution
                dep_compat = get(compat[dep], depver, nothing)
                if dep_compat === nothing
                    continue
                end
                if !(latest in get(dep_compat, uuid, Pkg.Versions.VersionSpec("*")))
                    push!(dependent, Base.PkgId(dep, uuid_to_name[dep]))
                end
            end
            if !isempty(dependent) || !isempty(dependency)
                sort!(dependent, by=x->(x.name, x.uuid))
                sort!(dependency, by=x->(x.name, x.uuid))
                push!(get!(Vector{Any}, check_res.issues, ver),
                      NotOnLatestInfo(ver, latest, dependent, dependency))
            end
        end
        dep_type = get(latest_deps, uuid, nothing)
        if dep_type !== true && !get(arch_info["Pkg"], "required", false)
            push!(get!(Vector{Any}, check_res.issues, ver), NotNeeded(dep_type === false))
        end
        if ver == old_version
            continue
        end
        issues = check_res.issues
        filter!(kv->kv.first >= ver, issues)
        arch_info["Status"]["version"] = string(ver)
        res = find_package_commit(ctx, uuid, ver, arch_info)
        if res isa PkgCommitMissing
            push!(get!(Vector{Any}, issues, ver), res)
        else
            verfile = joinpath(ctx.package_paths[uuid], "version")
            write(verfile, "version: $(ver)@$(res)\n")
        end
    end
end

# All the information needed to look for the commit of a package version.
# Collected on the main thread.
struct PkgCommitQuery
    src::PkgSource
    branch::Union{Nothing,String}
    last_commit::Union{Nothing,String}
end

function PkgCommitQuery(ctx::Context, uuid, ver, arch_info)
    package_path = get(ctx.package_paths, uuid, nothing)
    last_commit = nothing
    if package_path !== nothing
        verfile = joinpath(package_path, "version")
        if isfile(verfile)
            verstrs = split(read(verfile, String), '@')
            if length(verstrs) == 2
                hash_str = strip(verstrs[2])
                if length(hash_str) == 40
                    last_commit = String(hash_str)
                end
            end
        end
    end
    branch = _get(_get(arch_info, "Pkg", nothing), "branch", nothing)
    return PkgCommitQuery(PkgSource(ctx, uuid, ver), branch, last_commit)
end

# Thread safe.
function find_package_commit(ctx::Context, q::PkgCommitQuery)
    src = q.src
    # The tree hash for the version always comes from the registry,
    # but the commit for a tree hash in a repo never needs to be looked up again.
    cached_commit = lookup_cached_commit(ctx.info_cache, src.url, src.tree)
    if cached_commit !== nothing
        return LibGit2.GitHash(cached_commit)
    end
    commit = find_package_commit(src.url, src.name, gitcache_dir(ctx),
                                 q.branch, src.tree, q.last_commit)
    if commit === nothing
        # Not cached since the commit may become available later.
        return PkgCommitMissing(src.tree)
    else
        cache_commit!(ctx.info_cache, src.url, src.tree, string(commit))
        return commit
    end
end

function find_package_commit(ctx::Context, uuid, ver, arch_info)
    # Use the result from `prefetch_pkg_info` if available.
    res = @lock ctx.lock get(ctx.commit_results, (uuid, ver), nothing)
    if res !== nothing
        return res
    end
    res = find_package_commit(ctx, PkgCommitQuery(ctx, uuid, ver, arch_info))
    @lock ctx.lock ctx.commit_results[(uuid, ver)] = res
    return res
end

# Package information to be gathered by `prefetch_pkg_info`.
struct PrefetchJob
    src::PkgSource
    commit::Union{Nothing,PkgCommitQuery}
    extern::Bool
    jll::Bool
end

function PrefetchJob(ctx::Context, uuid, ver; arch_info=nothing,
                     commit=false, extern=false, jll=false)
    src = PkgSource(ctx, uuid, ver)
    query = commit ? PkgCommitQuery(ctx, uuid, ver, arch_info) : nothing
    return PrefetchJob(src, query, extern, jll)
end

function _run_prefetch_job(ctx::Context, job::PrefetchJob)
    # Errors are ignored here. They'll show up again and get reported
    # when the information is requested by the main (sequential) code.
    if job.extern
        try
            get_pkg_extern_info(ctx, job.src)
        catch
            @debug "Error getting external dependency info" job.src exception=current_exceptions()
        end
    end
    if job.jll
        try
            get_pkg_jll_products(ctx, job.src)
        catch
            @debug "Error getting JLL info" job.src exception=current_exceptions()
        end
    end
    if job.commit !== nothing
        try
            res = find_package_commit(ctx, job.commit)
            @lock ctx.lock ctx.commit_results[(job.src.uuid, job.src.ver)] = res
        catch
            @debug "Error finding commit" job.src exception=current_exceptions()
        end
    end
end

"""
    prefetch_pkg_info(ctx, jobs)

Gather the package information requested in `jobs` in parallel
if more than one thread is available. Otherwise do nothing
since the information will be gathered when it is used anyway.

The results are stored in the info cache (tree info and found commits)
and `ctx.commit_results` (all commit lookups) to be used by the main code.

Jobs using the same repo directory are run sequentially in the same task.
"""
function prefetch_pkg_info(ctx::Context, jobs)
    nthreads = Threads.nthreads()
    if nthreads <= 1 || isempty(jobs)
        return
    end
    groups = Dict{String,Vector{PrefetchJob}}()
    for job in jobs
        push!(get!(Vector{PrefetchJob}, groups, job.src.name), job)
    end
    @info "Gathering package information for $(length(jobs)) package versions in $(length(groups)) repos using $(nthreads) threads"
    # Make sure libgit2 is initialized before using it from multiple threads.
    LibGit2.ensure_initialized()
    # The finalizer of a LibGit2 object that wasn't closed explicitly
    # takes a global lock in LibGit2 (`ensure_initialized`).
    # Finalizers may run when any lock is released and are not allowed
    # to wait on a lock so this will crash if the lock is held by another thread.
    # All LibGit2 objects created in the parallel section must be closed
    # explicitly, and make sure no unclosed objects from before are left for
    # the GC to finalize in the parallel section.
    GC.gc()
    @sync for group in values(groups)
        Threads.@spawn for job in group
            _run_prefetch_job(ctx, job)
        end
    end
    return
end

function scan(ctx::Context)
    messages = String[]
    check_results = Dict{Base.UUID,PackageVersionInfo}()
    npackages = length(ctx.packages_info)
    latest_deps = Dict{Base.UUID,Bool}()
    prefetch_new_versions(ctx)
    for (idx, (uuid, arch_info)) in enumerate(ctx.packages_info)
        pkgentry = ctx.registry[uuid]
        @info "($(idx)/$(npackages)) Checking $(pkgentry.name) [$uuid]"
        check_res = find_new_versions(ctx, uuid,
                                      VersionNumber(arch_info["Status"]["version"]),
                                      latest_deps)
        check_results[uuid] = check_res
    end
    resolve_new_versions(ctx, check_results, latest_deps)
    @info "Collecting messages"
    for (uuid, arch_info) in ctx.packages_info
        collect_messages(ctx, uuid, check_results[uuid], messages)
    end
    @info "Writing back info"
    changed = write_back_info(ctx)
    @info "Checking incompatibilities of the latest versions"
    changed |= write_latest_incompat(ctx)
    return messages, changed
end

struct JLLPkgInfo
    products::Dict{String,Vector{Tuple{String,String}}}
end

struct FullPkgInfo
    name::String
    uuid::Base.UUID
    url::String
    ver::VersionNumber
    commit::String

    extra::Union{JLLPkgInfo,NormalPkgInfo}
end

function collect_full_pkg_info(ctx::Context, uuid, ver)
    pkgentry = ctx.registry[uuid]
    pkginfo = registry_info(ctx.registry, pkgentry)
    name = pkgentry.name
    url = pkginfo.repo
    @info "Collecting info for package $(name) [$(uuid)] @ $(ver)"
    tree = pkginfo.version_info[ver].git_tree_sha1
    # TODO: guess branch name
    commit = find_package_commit(ctx, uuid, ver,
                                 get(ctx.packages_info, uuid, nothing))
    if commit isa PkgCommitMissing
        @warn "Cannot find commit hash for $(name)[$(uuid)]@$(ver)"
        exit(1)
    else
        commit = string(commit)
    end

    if endswith(name, "_jll")
        extra = JLLPkgInfo(Dict(k=>sort!([(name, path) for (name, path) in v])
                                for (k, v) in get_pkg_jll_products(ctx, uuid, ver)))
    else
        extra = get_pkg_extern_info(ctx, uuid, ver)
    end
    return FullPkgInfo(name, uuid, url, ver, commit, extra)
end

function resolve_all_dependencies(ctx::Context, uuids)
    uuids = Set{Base.UUID}(uuids)
    for (uuid, v) in ctx.packages_info
        push!(uuids, uuid)
    end
    todo_pkgs = copy(uuids)
    done_pkgs = Set{Base.UUID}()

    compat = Dict{Base.UUID,Dict{VersionNumber,
                                 Dict{Base.UUID,Pkg.Versions.VersionSpec}}}()
    compat_weak = Dict{Base.UUID,Dict{VersionNumber,Set{Base.UUID}}}()
    uuid_to_name = Dict{Base.UUID,String}()
    reqs = Dict{Base.UUID,Pkg.Versions.VersionSpec}()
    fixed = Dict{Base.UUID,Resolve.Fixed}()
    latest_vers = Dict{Base.UUID,VersionNumber}()

    ver_ub = Pkg.Versions.VersionBound("*")
    stdlibs = get(Dict{String,Any}, ctx.global_info, "StdLibs")

    function process_package(uuid)
        pkgentry = ctx.registry[uuid]
        pkginfo = registry_info(ctx.registry, pkgentry)
        name = pkgentry.name
        uuid_to_name[uuid] = name
        latest_vers[uuid] = maximum(keys(pkginfo.version_info))

        arch_info = get(ctx.packages_info, uuid, nothing)
        arch_info_status = _get(arch_info, "Status", nothing)
        old_ver = VersionNumber(_get(arch_info_status, "version", "0"))

        if uuid in uuids
            reqs[uuid] = Pkg.Versions.VersionSpec(Pkg.Versions.VersionRange(
                Pkg.Versions.VersionBound(old_ver), ver_ub))
        end

        _compat = Dict{VersionNumber,Dict{Base.UUID,Pkg.Versions.VersionSpec}}()
        compat[uuid] = _compat

        compat_info = get_compat_info(ctx, pkgentry)

        # deps = Set{Base.UUID}()
        for ver in keys(pkginfo.version_info)
            ver >= old_ver || continue
            # empty!(deps)
            deps = Set{Base.UUID}()
            for (vrange, vdeps) in pkginfo.deps
                ver in vrange || continue
                union!(deps, values(vdeps))
            end

            __compat = Dict{Base.UUID,Pkg.Versions.VersionSpec}()
            _compat[ver] = __compat

            for (dep_uuid, dep_ver) in compat_info[ver]
                if dep_uuid == Pkg.Registry.JULIA_UUID ||
                    haskey(stdlibs, string(dep_uuid))
                    continue
                end
                if is_jll_wrappers_pkg(dep_uuid)
                    continue
                end
                if !(dep_uuid in deps)
                    continue
                end
                if !haskey(ctx.registry, dep_uuid)
                    @warn "Unkown package UUID $(dep_uuid) as dependency for $(name)[$(uuid)]@$(ver)"
                    continue
                end
                if !(dep_uuid in done_pkgs)
                    push!(todo_pkgs, dep_uuid)
                end
                __compat[dep_uuid] = dep_ver
            end
        end
    end

    while !isempty(todo_pkgs)
        uuid = pop!(todo_pkgs)
        push!(done_pkgs, uuid)
        process_package(uuid)
    end

    graph = Resolve.Graph(compat, compat_weak, uuid_to_name, reqs, fixed, true, nothing)
    versions = Resolve.resolve(graph)

    if get(ENV, "JL_ARCHCN_ADD_PACKAGE_DEBUG", "0") != "0"
        for (uuid, ver) in versions
            latest = latest_vers[uuid]
            if ver != latest
                dependent = Base.PkgId[]
                dependency = Base.PkgId[]
                pkg_compat = get(compat[uuid], latest, nothing)
                pkg_compat !== nothing && for (dep, verspec) in pkg_compat
                    if !haskey(versions, dep) || !(versions[dep] in verspec)
                        push!(dependency, Base.PkgId(dep, uuid_to_name[dep]))
                    end
                end
                for (dep, depver) in versions
                    dep_compat = get(compat[dep], depver, nothing)
                    if dep_compat === nothing
                        continue
                    end
                    if !(latest in get(dep_compat, uuid, Pkg.Versions.VersionSpec("*")))
                        push!(dependent, Base.PkgId(dep, uuid_to_name[dep]))
                    end
                end
                if !isempty(dependent) || !isempty(dependency)
                    sort!(dependent, by=x->(x.name, x.uuid))
                    sort!(dependency, by=x->(x.name, x.uuid))
                    issue_dict = todict(ctx, NotOnLatestInfo(ver, latest, dependent,
                                                             dependency))
                    pkgentry = ctx.registry[uuid]
                    pkginfo = registry_info(ctx.registry, pkgentry)
                    name = pkgentry.name
                    println("Package not on latest version $(name)@$(ver) [$(uuid)]:\nLatest $(latest)\n$(toml_print(issue_dict))")
                end
            end
        end
    end
    return versions
end

function collect_all_pkg_info(ctx::Context, versions)
    res = Dict{Base.UUID,FullPkgInfo}()
    todo = Pair{Base.UUID,VersionNumber}[]
    for (uuid, ver) in versions
        arch_info = get(ctx.packages_info, uuid, nothing)
        arch_info_status = _get(arch_info, "Status", nothing)
        old_ver = VersionNumber(_get(arch_info_status, "version", "0"))
        if old_ver == ver
            continue
        end
        push!(todo, uuid=>ver)
    end
    prefetch_pkg_info(ctx, [begin
                                is_jll = endswith(ctx.registry[uuid].name, "_jll")
                                PrefetchJob(ctx, uuid, ver, commit=true,
                                            arch_info=get(ctx.packages_info, uuid, nothing),
                                            extern=!is_jll, jll=is_jll)
                            end for (uuid, ver) in todo])
    for (uuid, ver) in todo
        res[uuid] = collect_full_pkg_info(ctx, uuid, ver)
    end
    return res
end

function write_additional_extra_info(ctx::Context, arch_info, pkgdir,
                                     extra_info::JLLPkgInfo)
    # The package may not have been recorded as a JLL yet
    # if the arch package was created before the info was written.
    arch_info["Pkg"]["is_jll"] = true
    products = get!(Dict{String,Vector{String}},
                    get!(Dict{String,Any}, arch_info, "JLL"), "products")
    for key in ("library", "executable", "file")
        new_ps = get(extra_info.products, key, nothing)
        ps = get(products, key, nothing)
        jlltoml_key = key
        if key == "executable"
            jlltoml_key = "binary"
        end

        if new_ps !== nothing
            new_p_names = [p[1] for p in new_ps]
            if ps !== nothing
                add = setdiff(Set(new_p_names), ps)
                remove = setdiff(ps, new_p_names)
                resize!(ps, length(new_ps))
                ps .= new_p_names
                if isempty(add) && isempty(remove)
                    continue
                end
                open(joinpath(pkgdir, "jll.toml"), "a") do io
                    if !isempty(add)
                        for p in new_ps
                            if p[1] in add
                                println(io)
                                println(io, "[[$(jlltoml_key)]]")
                                println(io, "name = \"$(p[1])\"")
                                if p[1] != p[2]
                                    println(io, "file = \"$(p[2])\"")
                                end
                            end
                        end
                    end
                    if !isempty(remove)
                        for p in remove
                            println(io, "# $(jlltoml_key) product removed: $(p)")
                        end
                    end
                end
            else
                products[key] = new_p_names
                open(joinpath(pkgdir, "jll.toml"), "a") do io
                    for p in new_ps
                        println(io)
                        println(io, "[[$(jlltoml_key)]]")
                        println(io, "name = \"$(p[1])\"")
                        if p[1] != p[2]
                            println(io, "file = \"$(p[2])\"")
                        end
                    end
                end
            end
        elseif ps !== nothing
            delete!(products, key)
            open(joinpath(pkgdir, "jll.toml"), "a") do io
                for p in ps
                    println(io, "# $(key) product removed: $(p)")
                end
            end
        end
    end
end

function write_additional_extra_info(ctx::Context, arch_info, pkgdir,
                                     extra_info::NormalPkgInfo)
    arch_info_pkg = arch_info["Pkg"]
    has_deps_build = get(arch_info_pkg, "has_deps_build", false)
    has_artifacts = get(arch_info_pkg, "has_artifacts", false)

    if has_deps_build == extra_info.deps_build &&
        has_artifacts == extra_info.artifacts
        return
    end
    open(joinpath(pkgdir, "PKGBUILD"), "a") do io
        if has_deps_build != extra_info.deps_build
            println(io, "# deps_build: $(has_deps_build) -> $(extra_info.deps_build)")
            if extra_info.deps_build
                arch_info_pkg["has_deps_build"] = true
            else
                delete!(arch_info_pkg, "has_deps_build")
            end
        end
        if has_artifacts != extra_info.artifacts
            println(io, "# artifacts: $(has_artifacts) -> $(extra_info.artifacts)")
            if extra_info.artifacts
                arch_info_pkg["has_artifacts"] = true
            else
                delete!(arch_info_pkg, "has_artifacts")
            end
        end
    end
    return
end

function write_new_package(ctx::Context, arch_info, pkgdir,
                           full_pkg_info, extra_info::JLLPkgInfo)
    arch_info["Pkg"]["is_jll"] = true
    products = get!(Dict{String,Vector{String}},
                    get!(Dict{String,Any}, arch_info, "JLL"), "products")
    first_item = Ref(true)
    for key in ("library", "executable", "file")
        ps = get(extra_info.products, key, nothing)
        if ps === nothing
            continue
        end
        jlltoml_key = key
        if key == "executable"
            jlltoml_key = "binary"
        end

        p_names = [p[1] for p in ps]
        products[key] = p_names
        open(joinpath(pkgdir, "jll.toml"), "a") do io
            for p in ps
                if first_item[]
                    first_item[] = false
                else
                    println(io)
                end
                println(io, "[[$(jlltoml_key)]]")
                println(io, "name = \"$(p[1])\"")
                if p[1] != p[2]
                    println(io, "file = \"$(p[2])\"")
                end
            end
        end
    end
    arch_pkg_name = "julia-git-$(lowercase(full_pkg_info.name))-src"
    write("$(pkgdir)/PKGBUILD", """
pkgname=$(arch_pkg_name)
pkgver=$(full_pkg_info.ver)
_commit=$(full_pkg_info.commit)
pkgrel=1
pkgdesc="$(full_pkg_info.name).jl"
url="$(full_pkg_info.url)"
arch=('any')
license=('MIT')
# TODO: Add dependency on the libraries
makedepends=(git julia-pkg-scripts)
depends=(julia-git)
source=("git+$(full_pkg_info.url)#commit=\$_commit"
        jll.toml)
sha256sums=('SKIP')

build() {
  cd $(full_pkg_info.name).jl

  julia /usr/lib/julia/julia-gen-jll.jl $(full_pkg_info.name) ../jll.toml
}

package() {
  cd $(full_pkg_info.name).jl

  JULIA_INSTALL_SRCPKG=1 . /usr/lib/julia/julia-install-pkg.sh $(full_pkg_info.name) "\${pkgdir}" "\${pkgname}" julia-git
}
""")
    return
end

function write_new_package(ctx::Context, arch_info, pkgdir,
                           full_pkg_info, extra_info::NormalPkgInfo)
    arch_info_pkg = arch_info["Pkg"]
    if extra_info.deps_build
        arch_info_pkg["has_deps_build"] = true
    else
        delete!(arch_info_pkg, "has_deps_build")
    end
    if extra_info.artifacts
        arch_info_pkg["has_artifacts"] = true
    else
        delete!(arch_info_pkg, "has_artifacts")
    end
    arch_pkg_name = "julia-git-$(lowercase(full_pkg_info.name))-src"
    open("$(pkgdir)/PKGBUILD", "w") do fh
        write(fh, """
pkgname=$(arch_pkg_name)
pkgver=$(full_pkg_info.ver)
_commit=$(full_pkg_info.commit)
pkgrel=1
pkgdesc="$(full_pkg_info.name).jl"
url="$(full_pkg_info.url)"
arch=('any')
license=('MIT')
makedepends=(git julia-pkg-scripts)
depends=(julia-git)
source=("git+$(full_pkg_info.url)#commit=\$_commit")
sha256sums=('SKIP')

""")

        if extra_info.deps_build
            println(fh, "# TODO: handle deps/build.jl\n")
        end
        if extra_info.artifacts
            println(fh, "# TODO: handle artifacts\n")
        end

        write(fh, """
package() {
  cd $(full_pkg_info.name).jl

  JULIA_INSTALL_SRCPKG=1 . /usr/lib/julia/julia-install-pkg.sh $(full_pkg_info.name) "\${pkgdir}" "\${pkgname}" julia-git
}
""")
    end
    return
end

function write_repo(ctx::Context, pkg_infos, repodir)
    new_packages = Set{String}()
    stdlibs = get(Dict{String,Any}, ctx.global_info, "StdLibs")
    for (uuid, full_pkg_info) in pkg_infos
        name = full_pkg_info.name
        arch_pkg_name = "julia-git-$(lowercase(name))-src"

        pkgdir = joinpath(repodir, "archlinuxcn", arch_pkg_name)
        pkgbuild_path = joinpath(pkgdir, "PKGBUILD")

        pkg_exist = isfile(pkgbuild_path)
        # Packages we were already tracking without their own arch package
        # (e.g. sub-packages built as part of another package, or stdlibs)
        # should only have their version updated.
        tracked_only = !pkg_exist && (haskey(ctx._packages_info, uuid) ||
                                      haskey(stdlibs, string(uuid)))

        arch_info = get!(Dict{String,Any}, ctx.packages_info, uuid)
        arch_info_pkg = get!(Dict{String,Any}, arch_info, "Pkg")
        arch_info_pkg["name"] = name
        arch_info_pkg["uuid"] = string(uuid)
        arch_info_status = get!(Dict{String,Any}, arch_info, "Status")
        arch_info_status["version"] = string(full_pkg_info.ver)

        pkginfo_path = get!(()->joinpath(ctx.pkgsdir, name),
                            ctx.package_paths, uuid)
        mkpath(pkginfo_path)
        verfile = joinpath(pkginfo_path, "version")
        write(verfile, "version: $(full_pkg_info.ver)@$(full_pkg_info.commit)\n")
        if tracked_only
            @info "Update version for $(name) [$(uuid)] @ $(full_pkg_info.ver) (no package of its own)"
        elseif pkg_exist
            @info "Update PKGBUILD for $(name) [$(uuid)] @ $(full_pkg_info.ver)"
            write_additional_extra_info(ctx, arch_info, pkgdir, full_pkg_info.extra)
        else
            @info "Generate PKGBUILD for $(name) [$(uuid)] @ $(full_pkg_info.ver)"
            push!(new_packages, name)
            mkpath(pkgdir)
            cp(joinpath(@__DIR__, "lilac-common.py"), joinpath(pkgdir, "lilac.py"))
            write("$(pkgdir)/lilac.yaml", """
maintainers:
  - github: yuyichao

post_build: git_pkgbuild_commit

repo_depends:
  - julia-git
  - julia-pkg-scripts

update_on:
  - source: regex
    url: https://build.archlinuxcn.org/~yuyichao/julia/pkgs/$(name)/version
    regex: 'version: *([^ ]*@[^ ]*)'
  - source: manual
    manual: 1
""")
            write_new_package(ctx, arch_info, pkgdir, full_pkg_info,
                              full_pkg_info.extra)
        end
    end
    new_packages = sort!(collect(new_packages))
    edit_precompiled_pkgfile(joinpath(repodir, "archlinuxcn",
                                      "julia-git-precompiled-packages",
                                      "lilac.yaml"),
                             new_packages)
    edit_precompiled_pkgfile(joinpath(repodir, "archlinuxcn",
                                      "julia-git-precompiled-packages",
                                      "PKGBUILD"),
                             new_packages)
    edit_precompiled_pkgfile(joinpath(repodir, "archlinuxcn",
                                      "julia-git-precompiled-packages",
                                      "package.list"),
                             new_packages)
    edit_precompiled_pkgfile(joinpath(repodir, "alarmcn",
                                      "julia-git-precompiled-packages",
                                      "lilac.yaml"),
                             new_packages)
    edit_precompiled_pkgfile(joinpath(repodir, "alarmcn",
                                      "julia-git-precompiled-packages",
                                      "PKGBUILD"),
                             new_packages)
    edit_precompiled_pkgfile(joinpath(repodir, "alarmcn",
                                      "julia-git-precompiled-packages",
                                      "package.list"),
                             new_packages)
end

function edit_precompiled_pkgfile(path, new_packages)
    @info "Updating $(path)"
    mv(path, "$(path).bak")
    try
        open(path, "w") do io
            _edit_precompiled_pkgfile(io, eachline("$(path).bak"), new_packages)
        end
        rm("$(path).bak")
    catch
        mv("$(path).bak", path, force=true)
        rethrow()
    end
end

function _edit_precompiled_pkgfile(fout, linein, new_packages)
    for line in linein
        println(fout, line)
        if line == "###=== JLPKG_UPDATE_ON_LIST {{"
            @info "Found update_on list"
            items = ["  - alias: alpm-lilac\n    alpm: julia-git-$(lowercase(pkg))-src"
                     for pkg in new_packages]
            insert_lines_sorted(fout, linein, items, 2,
                                "###=== }} JLPKG_UPDATE_ON_LIST")
        elseif line == "###=== JLPKG_DEPEND_LIST {{"
            @info "Found depend list"
            items = ["  - julia-git-$(lowercase(pkg))-src"
                     for pkg in new_packages]
            insert_lines_sorted(fout, linein, items, 1,
                                "###=== }} JLPKG_DEPEND_LIST")
        elseif line == "###=== JLPKG_UPDATE_ON_BUILD_LIST {{"
            @info "Found update_on_build list"
            items = ["  - pkgbase: julia-git-$(lowercase(pkg))-src"
                     for pkg in new_packages]
            insert_lines_sorted(fout, linein, items, 1,
                                "###=== }} JLPKG_UPDATE_ON_BUILD_LIST")
        elseif line == "###=== JLPKG_JLNAME_LIST {{"
            @info "Found _jlpackages list"
            items = ["  $(pkg)" for pkg in new_packages]
            insert_lines_sorted(fout, linein, items, 1,
                                "###=== }} JLPKG_JLNAME_LIST")
        elseif line == "###=== JLPKG_PACKAGE_LIST {{"
            @info "Found packages.list"
            items = ["julia-git-$(lowercase(pkg))" for pkg in new_packages]
            insert_lines_sorted(fout, linein, items, 1,
                                "###=== }} JLPKG_PACKAGE_LIST")
        end
    end
end

function next_lines(line_it, nline, endline)
    line1, _ = iterate(line_it)
    if line1 == endline
        return
    end
    if nline == 1
        return line1
    end
    buf = IOBuffer()
    write(buf, line1)
    for i in 2:nline
        line, _ = iterate(line_it)
        write(buf, "\n")
        write(buf, line)
    end
    return String(take!(buf))
end

function insert_lines_sorted(fout, linein, new_items, nline, endline)
    item_idx = 1
    nitems = length(new_items)
    while true
        line = next_lines(linein, nline, endline)
        if line === nothing
            while item_idx <= nitems
                println(fout, new_items[item_idx])
                item_idx += 1
            end
            println(fout, endline)
            return
        end
        while item_idx <= nitems && new_items[item_idx] < line
            println(fout, new_items[item_idx])
            item_idx += 1
        end
        println(fout, line)
    end
end

get_pkg_uuids(ctx::Context, pkg) = get_pkg_uuids(ctx.registry, pkg)

function _add_pkg_uuids(ctx::Context, uuids, new_packages)
    for name in new_packages
        pkg_uuids = get_pkg_uuids(ctx, name)
        if length(pkg_uuids) == 0
            @error "Package $(name) not found in registry"
            exit(1)
        elseif length(pkg_uuids) != 1
            buf = IOBuffer()
            println(buf, "Package $(name) not unique in registry. Possible matches:")
            for uuid in pkg_uuids
                println(buf, "  $(uuid)")
            end
            println(buf, "Please specify the package using the UUID instead.")
            @error String(take!(buf))
            exit(1)
        end
        push!(uuids, pkg_uuids[1])
    end
end

function update_packages(ctx::Context, repodir, new_packages=nothing;
                         require_new_pkg=true)
    uuids = Base.UUID[]
    new_uuids = nothing
    if new_packages !== nothing
        _add_pkg_uuids(ctx, uuids, new_packages)
        new_uuids = copy(uuids)
    end
    versions = resolve_all_dependencies(ctx, uuids)
    full_pkg_infos = collect_all_pkg_info(ctx, versions)
    if new_packages !== nothing && require_new_pkg
        for uuid in new_uuids
            arch_info = get!(Dict{String,Any}, ctx.packages_info, uuid)
            arch_info_pkg = get!(Dict{String,Any}, arch_info, "Pkg")
            arch_info_pkg["required"] = true
        end
    end
    write_repo(ctx, full_pkg_infos, repodir)
    write_back_info(ctx)
    return
end

function find_dependents(ctx::Context, pkg)
    pkg_uuids = get_pkg_uuids(ctx, pkg)
    if length(pkg_uuids) == 0
        error("Package $(pkg) not found in registry")
    elseif length(pkg_uuids) != 1
        buf = IOBuffer()
        println(buf, "Package $(pkg) not unique in registry. Possible matches:")
        for uuid in pkg_uuids
            println(buf, "  $(uuid)")
        end
        println(buf, "Please specify the package using the UUID instead.")
        error(String(take!(buf)))
    end
    pkg_uuid = pkg_uuids[1]
    dependents = Set{Base.UUID}()
    for (uuid, arch_info) in ctx.packages_info
        cur_ver = VersionNumber(arch_info["Status"]["version"])
        pkgentry = ctx.registry[uuid]
        pkginfo = registry_info(ctx.registry, pkgentry)
        for (vrange, vdeps) in pkginfo.deps
            cur_ver in vrange || continue
            if pkg_uuid in values(vdeps)
                push!(dependents, uuid)
                break
            end
        end
    end
    return dependents
end

show_pkg_info(ctx::Context, uuid) = show_pkg_info(stdout, ctx, uuid)

function show_pkg_info(io::IO, ctx::Context, uuid)
    pkgentry = get(ctx.registry, uuid, nothing)
    if pkgentry === nothing
        println(io, "Unknown package [$uuid]")
        return
    end
    println(io, "$(pkgentry.name) [$uuid]")
    return
end

include("latest_incompat.jl")
