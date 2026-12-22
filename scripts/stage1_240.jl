#!/usr/bin/env julia
module Stage1

using MocosSimTemporalAdjustment
using JSON, JLD2, Random, SHA, Statistics, TOML
const MTA = MocosSimTemporalAdjustment
const ROOT = dirname(@__DIR__)
include("stage1/scoring.jl")
include("stage1/design.jl")

function atomic_json(path, data)
    mktemp(dirname(path)) do tmp, io
        JSON.print(io, data, 2)
        println(io)
        close(io)
        Base.Filesystem.rename(tmp, path)
    end
end

function freeze(path, data)
    if isfile(path)
        JSON.parsefile(path) == data || error("Input changed since $path was created. Start in a new directory.")
    else
        atomic_json(path, data)
    end
end

function validate(profile)
    p = profile["search"]
    length(p["seeds"]) == 3 && allunique(p["seeds"]) || error("Expected three different seeds")
    p["initial"] >= 4 && p["rounds"] >= 1 && 1 <= p["finalists"] < p["initial"] ||
        error("Invalid search budget")
    0 <= p["explore"] < p["batch"] <= 256 || error("Invalid batch")
    p["patience"] >= 1 && 0 <= p["relative_gain"] < 1 || error("Invalid early stopping rule")
    p["max_repair_tasks"] >= 0 && 0 <= p["timing_offset"] <= 0.1 || error("Invalid search options")
    1 <= profile["slurm"]["max_workers"] <= 100 || error("Invalid worker count")
    0 < profile["limits"]["dark_figure"][1] < profile["limits"]["dark_figure"][2] ||
        error("Invalid dark figure range")
    lim = profile["limits"]
    if haskey(lim, "household_har_band")
        band = lim["household_har_band"]
        length(band) == 2 && 0 <= band[1] <= band[2] <= 1 || error("Invalid household HAR band")
    end
    if haskey(p, "hart")
        scales = p["hart"]["age_scales"]
        !isempty(scales) && first(scales) == 1 && allunique(scales) && issorted(scales) ||
            error("Expected age coupling pilots starting at scale 1")
        hart = p["hart"]
        pair = get(hart, "temporal_pair", nothing)
        p["initial"] >= 3 + length(scales) + (isnothing(pair) ? 0 : 2) ||
            error("Too many Hart pilots")
        0 < p["hart"]["coupled_age_max_increase"] <= 1 || error("Invalid age coupling increase")
        if !isnothing(pair)
            offsets = pair["infection_offsets"]
            "infection_modulation" in hart["curves"] && p["timing_offset"] > 0 &&
                length(offsets) == length(hart["block_ends"]) &&
                all(abs(x) <= p["timing_offset"] for x in offsets) ||
                error("Invalid infection offsets for the paired timing pilots")
            pair["age_scale"] in scales && pair["age_scale"] > 1 ||
                error("Use a positive paired age correction from age_scales")
        end
    end
end

digest(path) = open(io -> bytes2hex(sha256(io)), path)
function setup(work, profile, job)
    validate(profile)
    inputs = joinpath(work, "inputs")
    output = mkpath(joinpath(work, "results"))
    hart = get(profile["search"], "hart", nothing)
    launcher = isnothing(hart) ? joinpath(work, "MocosSimLauncher") :
        realpath(joinpath(work, "hart-source", "MocosSimLauncher"))
    data_dir = realpath(joinpath(work, "data"))
    history = JSON.parsefile(joinpath(inputs, "timing.json"))
    control = JSON.parsefile(joinpath(inputs, "control.json"))
    if !isnothing(hart)
        history = hart_reference(control, history, hart)
    end
    base = prepare(control, history, data_dir; refine=!isnothing(hart))
    d = design(base, history, profile)
    gt = truth(joinpath(ROOT, "gt"))
    targets = [MetricTarget("daily_$k", gt[k]) for k in TOTALS]
    basefile = joinpath(output, "base.json")
    freeze(basefile, base)
    s = profile["slurm"]
    config = LauncherConfig(project_dir=launcher, base_config=basefile, output_dir=output,
        input_base_dir=data_dir, timeout_seconds=s["timeout_seconds"], write_household_attack_rate=true)
    ev = LauncherEvaluator(config, Dict(k => String(k) for k in keys(d.control)), targets)
    MTA._daily_reporting(ev) == "episodes-v1" || error("Need the episode-aware launcher")
    execution = ExecutionOptions(backend=:slurm, max_workers=s["max_workers"], progress=true,
        slurm=SlurmOptions(memory=s["memory"], time_limit=s["time_limit"],
                           sbatch_args=["--job-name=$job-workers"]))
    files = [joinpath(dir, name) for dir in (ROOT, launcher) for name in ("Project.toml", "Manifest.toml")]
    isnothing(hart) || push!(files, joinpath(launcher,"src","load_params.jl"))
    append!(files, [joinpath(inputs, f) for f in ("control.json", "timing.json")])
    append!(files, [joinpath(data_dir, f) for f in readdir(data_dir) if endswith(f, ".jld2")])
    append!(files, [joinpath(ROOT, "gt", "daily_age_$(a)_$k.csv") for a in ("total", AGES...) for k in TOTALS])
    freeze(joinpath(output, "inputs.json"), Dict("profile" => profile, "julia" => string(VERSION),
        "revisions" => [readchomp(`git -C $dir rev-parse HEAD`) for dir in (ROOT, launcher)],
        "sha256" => Dict(path => digest(path) for path in files)))
    (; ev, d, gt, target=counts(gt), profile, execution, output)
end

function in_directory(ev, dir)
    cfg = ev.config
    new = LauncherConfig(; (k => k == :output_dir ? dir : getfield(cfg,k)
                            for k in fieldnames(LauncherConfig))...)
    MTA._with_launcher_config(ev, new)
end

function saved_runs(ev, dir, params, seeds)
    runs = MTA._starting_saved_runs(ev, dir, params, END_DAY, seeds; retry_missing=true)
    filter(r -> get(r.report, "household_attack_rate", nothing) !== nothing, runs)
end

function batch(ctx, name, params, seeds)
    dir = mkpath(joinpath(ctx.output, name))
    ev = in_directory(ctx.ev, dir)
    # This file is written before submission. Never infer candidate identity
    # from array indices, which are local to a single submission or repair.
    plans = [Dict(string(k) => v for (k,v) in p) for p in params]
    freeze(joinpath(dir, "plan.json"), Dict("seeds" => seeds, "parameters" => plans))
    checkpoint = joinpath(dir, "replicates.json")
    if isfile(checkpoint)
        cached = JSON.parsefile(checkpoint)
        length(cached) == length(params) &&
            all([r["seed"] for r in rows] == seeds for rows in cached) ||
            error("Incomplete checkpoint at $checkpoint")
        println("$name using completed checkpoint")
        return cached
    end
    total = length(params)*length(seeds)
    saved = saved_runs(ev, dir, params, seeds)
    println("$name day=240 valid=$(length(saved)) pending=$(total-length(saved))")
    flush(stdout)
    function schedule(previous)
        MTA._retry_starting_batch(ev, params, END_DAY, seeds, ctx.execution, length(seeds), previous)
        saved_runs(ev, dir, params, seeds)
    end
    if length(saved) < total
        saved = schedule(saved)
    end
    missing = total - length(saved)
    if missing > 0
        # An exception from sbatch or squeue propagates immediately. There
        # may be a live job even if sbatch timed out before returning its ID.
        budget = joinpath(ctx.output, "repairs.json")
        used = isfile(budget) ? JSON.parsefile(budget) : Dict{String,Int}()
        if !haskey(used, name) && sum(values(used); init=0) + missing <= ctx.d.options["max_repair_tasks"]
            used[name] = missing
            atomic_json(budget, used)
            println("$name attempting one repair of $missing missing pairs")
            saved = schedule(saved)
        end
    end
    length(saved) == total || error("$name has $(total-length(saved)) incomplete pairs. Inspect the worker logs and resume.")
    by_pair = Dict((r.values,r.seed) => r for r in saved)
    reports = map(params) do p
        map(seeds) do seed
            run = by_pair[(p,seed)]
            data, har = trajectory(run.source, run.report)
            r = score(data, ctx.gt)
            r["seed"] = seed
            r["har"] = har
            r["source"] = run.source
            r
        end
    end
    atomic_json(checkpoint, reports)
    reports
end

function advance(reference, stale, current, options)
    if !isfinite(reference) || current < reference * (1-options["relative_gain"])
        return current, 0
    end
    reference, stale+1
end

function ranking(archive)
    sort(archive; by=r -> (!isempty(r.stats["excess"]), r.stats["objective"], r.index))
end

function compare(rows, fresh, target, limits)
    length(rows) == length(fresh) && all(length(r) == 1 for r in fresh) ||
        error("Incomplete third-seed validation")
    candidates = map(eachindex(rows)) do i
        row = rows[i]
        replicates = vcat(row.replicates, fresh[i])
        stats = assess(replicates, target, limits)
        (; row.index, row.params, stats, replicates)
    end
    control = first(candidates)
    control.index == 1 || error("Control must be first")
    results = map(candidates) do row
        blocked = sort(collect(keys(row.stats["excess"])))
        if row.index == control.index
            push!(blocked, "reference_control")
        else
            for key in ("cumulative", "temporal", "loss")
                row.stats[key] < control.stats[key] || push!(blocked, "control_" * key)
            end
            last(row.replicates)["loss"] < last(control.replicates)["loss"] ||
                push!(blocked, "held_out_seed")
        end
        (; row..., blocked)
    end
    qualified = filter(r -> isempty(r.blocked), results[2:end])
    selected = first(ranking(isempty(qualified) ? results : qualified))
    (; status=isempty(qualified) ? "needs_review" : "validated",
       selected, results, passing=[r.index for r in qualified])
end

function search(ctx; evaluate=batch)
    d = ctx.d
    p = d.options
    limits = ctx.profile["limits"]
    seeds = p["seeds"]
    archive = NamedTuple[]
    reference, stale, completed = Inf, 0, 0
    for round in 1:p["rounds"]
        name = "round_" * lpad(string(round), 2, '0')
        entries = proposals(d, round, archive)
        reports = evaluate(ctx, name, [r.params for r in entries], seeds[1:2])
        length(reports) == length(entries) && all(length(r) == 2 for r in reports) ||
            error("Incomplete paired evaluation for $name")
        for (row,reps) in zip(entries,reports)
            stats = assess(reps, ctx.target, limits)
            push!(archive, (; row..., index=length(archive)+1, stats, replicates=reps))
        end
        best = first(ranking(archive[2:end]))
        current = minimum(r.stats["objective"] for r in archive[2:end])
        reference, stale = advance(reference, stale, current, p)
        completed = round
        println("$name configurations=$(length(archive)) leader=$(best.index) objective=$(best.stats["objective"]) stale=$stale")
        flush(stdout)
        atomic_json(joinpath(ctx.output, "progress.json"),
                    (; round, configurations=length(archive), stale, leader=best.index, best.stats))
        stale >= p["patience"] && break
    end
    atomic_json(joinpath(ctx.output, "screen_result.json"),
        (; seeds=seeds[1:2], rounds=completed, ground_truth=ctx.target,
         candidates=[(; r.index, r.params, r.stats) for r in archive]))
    finalists = vcat(archive[1:1], first(ranking(archive[2:end]), p["finalists"]))
    fresh = evaluate(ctx, "validation", [r.params for r in finalists], seeds[3:3])
    result = compare(finalists, fresh, ctx.target, limits)
    chosen = result.selected
    # Export parameters without binding the next stage to a winning random seed.
    config = MTA._config_with_parameters(ctx.ev, chosen.params)
    delete!(config, "params_seed")
    config["stop_simulation_time"] = END_DAY
    config["window_start"] = 0
    delete!(config, "checkpoint_time")
    config["num_trajectories"] = 1
    filename = result.status == "validated" ? "starting_config.json" : "best_unvalidated.json"
    atomic_json(joinpath(ctx.output, filename), config)
    report = (; result.status, selected_index=chosen.index, file=filename, rounds=completed,
        configurations=length(archive), distinct_simulations=2*length(archive)+length(finalists),
        seeds, days=DAYS, ground_truth=ctx.target, selected_stats=chosen.stats,
        selected_weekly=weekly_report(chosen.replicates, ctx.gt),
        blockers=chosen.blocked, passing_candidates=result.passing, candidates=result.results)
    atomic_json(joinpath(ctx.output, "starting_point_result.json"), report)
    println("Result $(result.status) index=$(chosen.index) file=$filename")
    report
end

function main(args)
    length(args) == 3 && args[1] in ("--check", "--run") ||
        error("Usage: stage1_240.jl --check|--run WORKDIR JOBNAME")
    work = abspath(args[2])
    profile_file = islink(joinpath(work, "hart-source")) ? "stage1_240_hart.toml" : "stage1_240.toml"
    profile = TOML.parsefile(joinpath(ROOT, "experiments", profile_file))
    ctx = setup(work, profile, args[3])
    p = ctx.d.options
    count = p["initial"] + (p["rounds"]-1)*p["batch"]
    maximum_runs = 2*count + p["finalists"] + 1
    initial = proposals(ctx.d, 1, NamedTuple[])
    for r in initial
        render_candidate(ctx.ev, r.params, END_DAY, first(p["seeds"]))
    end
    println("Episodes v1, days 120/180/240 from each 240-day trajectory, HAR at 240")
    println("Profile $profile_file")
    println("Up to $count configurations, $maximum_runs distinct simulations, $(p["max_repair_tasks"]) automatic repair tasks")
    println("Output $(ctx.output)")
    flush(stdout)
    args[1] == "--run" && search(ctx)
end

end # module Stage1

abspath(PROGRAM_FILE) == (@__FILE__) && Stage1.main(ARGS)
