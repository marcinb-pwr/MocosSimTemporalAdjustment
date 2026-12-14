using MocosSimTemporalAdjustment
using JSON
using Statistics

const MTA = MocosSimTemporalAdjustment

function audit(fit, root)
    policy = fit.checkpoint_policy
    policy === nothing && error("The audit profile needs [adaptive_checkpoints]")
    isdir(root) || error("Run directory does not exist: $root")
    reports = Dict{Int,Vector{Tuple{String,Dict{String,Any}}}}()
    for (directory, _, files) in walkdir(root)
        "evaluation.json" in files || continue
        report = JSON.parsefile(joinpath(directory, "evaluation.json"))
        push!(get!(reports, report["horizon"], Tuple{String,Dict{String,Any}}[]), (directory, report))
    end
    isempty(reports) && error("No evaluation.json reports under $root")
    rows = NamedTuple[]
    for day in sort!(collect(keys(reports)))
        settings = MTA._checkpoint_windows(policy, day)
        MTA._check_adaptive_observations(policy, [day], fit.evaluator.targets)
        following = findfirst(>(day), fit.options.horizons)
        allow_provisional = following !== nothing &&
                            fit.options.horizons[following] - day <= policy.max_provisional_days
        groups = Dict{Dict{String,Any},Vector{NamedTuple}}()
        failures = 0
        for (directory, report) in reports[day]
            if report["status"] != "completed"
                failures += 1
                continue
            end
            daily = joinpath(directory, "output_daily.jld2")
            isfile(daily) || error("Completed run is missing its daily output: $directory")
            config_path = joinpath(directory, "config_candidate.json")
            config = isfile(config_path) ? JSON.parsefile(config_path) : Dict{String,Any}("directory" => directory)
            delete!(config, "params_seed")
            group = get!(groups, config, NamedTuple[])
            seed = report["seed"]
            any(entry -> entry.seed == seed, group) && continue
            scored = score_daily(daily, fit.evaluator.targets, day;
                smoothing_days=fit.evaluator.smoothing_days, scoring=fit.evaluator.scoring,
                expected_trajectories=get(config, "num_trajectories", 1), count_windows=settings)
            push!(group, (; directory=relpath(directory, root), seed, scored.score, scored.count_windows))
        end
        ordered = sort!(collect(values(groups)); by=group -> minimum(g.directory for g in group))
        reference = nothing
        threshold = fit.options.score_tolerance
        if policy.mode === :autonomous && !isempty(ordered)
            # Archived runs do not identify a live reference batch. Choose a fixed run path
            # before using any candidate loss to set the limit.
            group = first(ordered)
            scores = getproperty.(group, :score)
            evidence = getproperty.(group, :count_windows)
            reference_score = median(scores)
            measured = MTA._assess_checkpoint(policy, settings, evidence, scores, reference_score, reference_score)
            reference = merge(MTA._reference_threshold(policy, reference_score, scores, measured),
                              (; source=:archive_path_order, sources=getproperty.(group, :directory)))
            threshold = reference.threshold
        end
        candidates = [begin
            scores = getproperty.(group, :score)
            evidence = getproperty.(group, :count_windows)
            assessment = MTA._assess_checkpoint(policy, settings, evidence, scores, median(scores),
                                                threshold; allow_provisional)
            (; sources=getproperty.(group, :directory), seeds=getproperty.(group, :seed), assessment)
        end for group in ordered]
        decisions = Dict(String(d) => count(c -> c.assessment.decision === d, candidates)
                         for d in (:confirmed, :provisional, :refit))
        best_score = isempty(candidates) ? nothing : argmin(c -> c.assessment.score, candidates)
        best_gate = isempty(candidates) ? nothing :
                    argmin(c -> MTA._checkpoint_rank(c.assessment), candidates)
        successes = sum(length, values(groups); init=0)
        println("day=$day runs=$successes failed=$failures threshold=$threshold ",
                "confirmed=$(decisions["confirmed"]) provisional=$(decisions["provisional"]) refit=$(decisions["refit"])")
        push!(rows, (; day, successes, failures, threshold, reference, decisions, best_score, best_gate))
    end
    rows
end

2 <= length(ARGS) <= 3 || error("Usage: julia --project=. scripts/audit_checkpoints.jl FIT.toml RUN_DIR [REPORT.json]")
fit = load_fit_config(ARGS[1])
root = abspath(ARGS[2])
rows = audit(fit, root)
if length(ARGS) == 3
    path = abspath(ARGS[3])
    MTA._write_json(path, (; profile=abspath(ARGS[1]), source=root, policy=MTA._checkpoint_policy_key(fit.checkpoint_policy),
        score_kind="data only", stages=rows))
    println("Archive audit saved to ", path)
end
