#!/usr/bin/julia

# Check the global overrides (`Overrides.DepsVersion` and `Overrides.RemoveDeps`
# in pkgs/global.toml) for ones that are not needed anymore
# or are holding back the version of a package.
#
# Usage: julia scripts/check_overrides.jl [--fix-obsolete] [--fix-no-effect]
#                                         [--fix-not-tracked] [--fix-all]
#
# Reported issues:
# * obsolete: the version range can never match the package again
#   (since a package is never downgraded).
# * not needed: the current version of the package isn't matched,
#   no registered version at or above it is matched,
#   or the matched versions don't depend on the dependency anymore.
# * holding back: newer versions of the package not covered by the override
#   need the override to use the current/latest version of the dependency,
#   or the original compat allows newer versions of the dependency than the override.
# * no effect: the original compat allows the same registered versions
#   of the dependency as the override.
# * not tracked: the package isn't tracked.
#
# The fix options remove the overrides from global.toml that are
# * obsolete (`--fix-obsolete`),
# * have no effect on any of the matching versions at or above the current one
#   (`--fix-no-effect`),
# * for packages that aren't tracked (`--fix-not-tracked`),
# * or any of these (`--fix-all`).
# Everything else is only reported.

include("utils.jl")

const Versions = Pkg.Versions

struct OverrideEntry
    kind::String # DepsVersion or RemoveDeps
    idx::Int # Index in the global.toml array
    raw::Dict{String,Any}
    uuid::Base.UUID
    version::Versions.VersionSpec
    deps::Vector{Base.UUID}
    depversion::Union{Nothing,Versions.VersionSpec}
end

function load_override_entries(ctx::Context)
    res = OverrideEntry[]
    overrides = get(Dict{String,Any}, ctx.global_info, "Overrides")
    for (idx, raw) in enumerate(get(overrides, "DepsVersion", []))
        push!(res, OverrideEntry("DepsVersion", idx, raw,
                                 get_unique_uuid(ctx.registry, raw["pkg"]),
                                 Versions.semver_spec(raw["version"]),
                                 [get_unique_uuid(ctx.registry, raw["dep"])],
                                 Versions.semver_spec(raw["depversion"])))
    end
    for (idx, raw) in enumerate(get(overrides, "RemoveDeps", []))
        push!(res, OverrideEntry("RemoveDeps", idx, raw,
                                 get_unique_uuid(ctx.registry, raw["pkg"]),
                                 Versions.semver_spec(raw["version"]),
                                 [get_unique_uuid(ctx.registry, p) for p in raw["remove"]],
                                 nothing))
    end
    return res
end

function describe(e::OverrideEntry)
    keys = e.kind == "DepsVersion" ? ("pkg", "version", "dep", "depversion") :
        ("pkg", "version", "remove")
    return "[[Overrides.$(e.kind)]] #$(e.idx): " *
        join(("$(k) = $(repr(e.raw[k]))" for k in keys), ", ")
end

pkg_name(ctx::Context, uuid) = ctx.registry[uuid].name

function format_versions(vers)
    vers = sort(vers)
    if length(vers) <= 3
        return join(vers, ", ")
    end
    return "$(vers[1]) ... $(vers[end]) ($(length(vers)) versions)"
end

const severity_labels = Dict(:obsolete=>"obsolete",
                             :untracked=>"not tracked",
                             :not_needed=>"not needed",
                             :no_effect=>"no effect",
                             :holding_back=>"holding back")

# Reasons for removing an override => command line option
const fix_options = Dict(:obsolete=>"--fix-obsolete",
                         :no_effect=>"--fix-no-effect",
                         :untracked=>"--fix-not-tracked")

struct OverrideCheck
    entry::OverrideEntry
    findings::Vector{Tuple{Symbol,String}}
    # Reasons (keys of `fix_options`) the override can be removed for
    removable::Vector{Symbol}
end

# Whether `info` (incompatibility of the latest version from `compute_latest_incompat`)
# only consists of the given missing dependencies and dependencies.
function only_incompat(info, missing_deps, deps)
    info === nothing && return false
    isempty(info.dependents) || return false
    isempty(info.missing_deps.unknown) || return false
    return issubset(info.missing_deps.deps, missing_deps) &&
        all(d->d.uuid in deps, info.dependencies)
end

only_incompat_note(latest) =
    "this is the only incompatibility of the latest version $(latest) when all packages are on their latest version (see pkgs/$(latest_incompat_file))"

function check_deps_version(ctx::Context, e::OverrideEntry, incompat, findings,
                            pkgentry, pkginfo, cur, relevant)
    name = pkgentry.name
    dep = e.deps[1]
    dep_name = pkg_name(ctx, dep)
    depversion = e.depversion
    dep_info = registry_info(ctx.registry, ctx.registry[dep])
    dep_latest = latest_version(dep_info)
    dep_arch_info = get(ctx.packages_info, dep, nothing)
    dep_cur = dep_arch_info === nothing ? nothing :
        VersionNumber(dep_arch_info["Status"]["version"])
    # Since we never downgrade, only the versions at or above the current one matter.
    dep_vers = sort!([v for v in keys(dep_info.version_info)
                      if dep_cur === nothing || v >= dep_cur])
    dep_vers_desc = dep_cur === nothing ? "registered versions of $(dep_name)" :
        "registered versions of $(dep_name) at or above the current $(dep_cur)"

    orig_compat = pkginfo_compat(pkginfo)

    # Effect of the override on the versions it applies to.
    nodep = VersionNumber[]
    groups = Dict{String,Tuple{Versions.VersionSpec,Vector{VersionNumber}}}()
    for v in relevant
        spec = get(orig_compat[v], dep, nothing)
        if spec === nothing || !(dep in pkg_hard_deps(pkginfo, v))
            push!(nodep, v)
            continue
        end
        push!(get!(()->(spec, VersionNumber[]), groups, string(spec))[2], v)
    end
    if !isempty(relevant) && length(nodep) == length(relevant)
        push!(findings, (:not_needed,
                         "$(name) $(format_versions(relevant)) (the matching versions at or above the current $(cur)) does not depend on $(dep_name)"))
    end
    # Whether the override has no effect on any of the matching versions it applies to.
    no_effect = !isempty(groups)
    for (spec_str, (spec, vers)) in sort!(collect(groups), by=x->minimum(x[2][2]))
        allowed_orig = filter(in(spec), dep_vers)
        allowed_ovr = filter(in(depversion), dep_vers)
        if allowed_orig == allowed_ovr
            push!(findings, (:no_effect,
                             "for $(name) $(format_versions(vers)), the original compat $(dep_name) = \"$(spec_str)\" allows the same $(dep_vers_desc)"))
            continue
        end
        no_effect = false
        isempty(allowed_orig) && continue
        max_orig = maximum(allowed_orig)
        if isempty(allowed_ovr) || max_orig > maximum(allowed_ovr)
            max_ovr = isempty(allowed_ovr) ? "none" : string(maximum(allowed_ovr))
            push!(findings, (:holding_back,
                             "for $(name) $(format_versions(vers)), the original compat $(dep_name) = \"$(spec_str)\" allows $(dep_name) up to $(max_orig) but the override only up to $(max_ovr) (of the $(dep_vers_desc))"))
        end
    end

    # Whether the override not covering newer versions is holding them back.
    latest = latest_version(pkginfo)
    compat_info = get_compat_info(ctx, pkgentry)
    dep_vers_check = dep_cur == dep_latest ? ((dep_latest, "current and latest"),) :
        ((dep_cur, "current"), (dep_latest, "latest"))
    # Blocked dependency versions => (package version => compat)
    blocked_groups = Dict{Vector{String},Dict{VersionNumber,Versions.VersionSpec}}()
    for v in keys(pkginfo.version_info)
        (v > cur && !(v in e.version)) || continue
        dep in pkg_hard_deps(pkginfo, v) || continue
        spec = get(compat_info[v], dep, nothing)
        spec === nothing && continue
        blocked = String[]
        for (dv, desc) in dep_vers_check
            dv === nothing && continue
            if !(dv in spec) && dv in depversion
                push!(blocked, "$(dv) ($(desc))")
            end
        end
        isempty(blocked) && continue
        get!(Dict{VersionNumber,Versions.VersionSpec}, blocked_groups, blocked)[v] = spec
    end
    for (blocked, specs) in sort!(collect(blocked_groups), by=x->minimum(keys(x[2])))
        vers = collect(keys(specs))
        max_ver = maximum(vers)
        spec_strs = unique(string(spec) for spec in values(specs))
        compat_desc = length(spec_strs) == 1 ? "$(dep_name) = \"$(spec_strs[1])\"" :
            "for $(dep_name) (e.g. \"$(specs[max_ver])\" for $(max_ver))"
        msg = "$(name) $(format_versions(vers)) (not covered by the override) has compat $(compat_desc) which does not allow $(dep_name) $(join(blocked, ", ")) but the override does"
        if latest in vers && !(dep_latest in specs[latest]) && dep_latest in depversion &&
            only_incompat(get(incompat, e.uuid, nothing), (), (dep,))
            msg *= "; $(only_incompat_note(latest))"
        end
        push!(findings, (:holding_back, msg))
    end
    return no_effect
end

function check_remove_deps(ctx::Context, e::OverrideEntry, incompat, findings,
                           pkgentry, pkginfo, cur, relevant)
    name = pkgentry.name
    removed_names = join((pkg_name(ctx, d) for d in e.deps), ", ")
    if !isempty(relevant) && all(v->isdisjoint(e.deps, pkg_hard_deps(pkginfo, v)),
                                 relevant)
        push!(findings, (:not_needed,
                         "$(name) $(format_versions(relevant)) (the matching versions at or above the current $(cur)) does not depend on $(removed_names)"))
    end
    # Whether the override not covering newer versions is holding them back.
    latest = latest_version(pkginfo)
    groups = Dict{Vector{Base.UUID},Vector{VersionNumber}}()
    for v in keys(pkginfo.version_info)
        (v > cur && !(v in e.version)) || continue
        missing_deps = sort!([d for d in intersect(e.deps, pkg_hard_deps(pkginfo, v))
                              if !haskey(ctx.packages_info, d)])
        isempty(missing_deps) && continue
        push!(get!(Vector{VersionNumber}, groups, missing_deps), v)
    end
    for (missing_deps, vers) in sort!(collect(groups), by=x->minimum(x[2]))
        msg = "$(name) $(format_versions(vers)) (not covered by the override) depends on $(join((pkg_name(ctx, d) for d in missing_deps), ", ")) which is not tracked but removed by the override"
        if latest in vers && only_incompat(get(incompat, e.uuid, nothing),
                                           missing_deps, ())
            msg *= "; $(only_incompat_note(latest))"
        end
        push!(findings, (:holding_back, msg))
    end
end

function check_override(ctx::Context, e::OverrideEntry, incompat)
    findings = Tuple{Symbol,String}[]
    res = OverrideCheck(e, findings, Symbol[])
    pkgentry = ctx.registry[e.uuid]
    name = pkgentry.name
    arch_info = get(ctx.packages_info, e.uuid, nothing)
    if arch_info === nothing
        push!(findings, (:untracked, "$(name) is not tracked"))
        push!(res.removable, :untracked)
        return res
    end
    cur = VersionNumber(arch_info["Status"]["version"])
    future = Versions.VersionSpec(Versions.VersionRange(Versions.VersionBound(cur),
                                                        Versions.VersionBound("*")))
    if isempty(intersect(e.version, future))
        push!(findings, (:obsolete,
                         "$(name) is at $(cur) so the version range can never match again"))
        push!(res.removable, :obsolete)
        return res
    end
    pkginfo = registry_info(ctx.registry, pkgentry)
    relevant = sort!([v for v in keys(pkginfo.version_info)
                      if v >= cur && v in e.version])
    if isempty(relevant)
        push!(findings, (:not_needed,
                         "no registered version of $(name) at or above the current $(cur) matches (it may match a future version)"))
    elseif !(cur in e.version)
        push!(findings, (:not_needed,
                         "the current $(name) $(cur) does not match (only newer versions do: $(format_versions(relevant)))"))
    end
    if e.kind == "DepsVersion"
        if check_deps_version(ctx, e, incompat, findings, pkgentry, pkginfo,
                              cur, relevant)
            push!(res.removable, :no_effect)
        end
    else
        check_remove_deps(ctx, e, incompat, findings, pkgentry, pkginfo, cur, relevant)
    end
    return res
end

# Remove the given overrides from global.toml.
# This is done on the text to keep the formatting of the rest of the file.
function remove_overrides(ctx::Context, entries)
    path = joinpath(ctx.pkgsdir, "global.toml")
    to_remove = Dict{String,Set{Int}}()
    for e in entries
        push!(get!(Set{Int}, to_remove, e.kind), e.idx)
    end

    lines = readlines(path)
    keep = trues(length(lines))
    counters = Dict{String,Int}()
    removing = false
    for (i, line) in enumerate(lines)
        m = match(r"^\s*\[\[\s*Overrides\.(\w+)\s*\]\]\s*$", line)
        if m !== nothing
            kind = m[1]
            idx = counters[kind] = get(counters, kind, 0) + 1
            removing = idx in get(to_remove, kind, ())
        elseif startswith(lstrip(line), '[')
            removing = false
        end
        if removing
            keep[i] = false
        end
    end
    lines = lines[keep]
    while !isempty(lines) && isempty(strip(lines[end]))
        pop!(lines)
    end
    content = join(lines, "\n") * "\n"

    # Make sure exactly the overrides to be removed are gone.
    expected = deepcopy(ctx.global_info)
    overrides = expected["Overrides"]
    for (kind, idxs) in to_remove
        deleteat!(overrides[kind], sort!(collect(idxs)))
        isempty(overrides[kind]) && delete!(overrides, kind)
    end
    isempty(overrides) && delete!(expected, "Overrides")
    if TOML.parse(content) != expected
        error("Failed to remove the overrides from $(path)")
    end
    write(path, content)
    return
end

function main(args)
    fixes = Set{Symbol}()
    for arg in args
        if arg == "--fix-all"
            union!(fixes, keys(fix_options))
            continue
        end
        reason = findfirst(==(arg), fix_options)
        if reason === nothing
            println(stderr, "Usage: julia scripts/check_overrides.jl [$(join(sort!(collect(values(fix_options))), "] ["))] [--fix-all]")
            exit(1)
        end
        push!(fixes, reason)
    end

    ctx = Context()
    incompat = compute_latest_incompat(ctx)
    results = [check_override(ctx, e, incompat) for e in load_override_entries(ctx)]
    filter!(r->!isempty(r.findings), results)

    counts = Dict{Symbol,Int}()
    for r in results
        println(describe(r.entry))
        for (severity, msg) in r.findings
            counts[severity] = get(counts, severity, 0) + 1
            println("  - [$(severity_labels[severity])] $(msg)")
        end
        if !isempty(r.removable)
            println("  => removable with ", join((fix_options[reason]
                                                  for reason in r.removable), " or "))
        end
        println()
    end
    if isempty(results)
        println("No issues found with the overrides.")
        return
    end
    println("Summary: ", join(("$(n) $(severity_labels[s])"
                               for (s, n) in sort!(collect(counts))), ", "))

    for (reason, option) in sort!(collect(fix_options), by=x->x[2])
        n = count(r->reason in r.removable, results)
        n == 0 && continue
        println("$(n) override(s) removable with $(option)",
                reason in fixes ? " (removing)" : "")
    end
    to_remove = [r.entry for r in results if !isdisjoint(r.removable, fixes)]
    isempty(to_remove) && return
    remove_overrides(ctx, to_remove)
    println("Removed $(length(to_remove)) override(s) from pkgs/global.toml.")
    return
end

main(ARGS)
