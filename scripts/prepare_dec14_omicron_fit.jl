using MocosSimTemporalAdjustment
using TOML

const MTA = MocosSimTemporalAdjustment

function prepare_omicron_fit(source_profile, checkpoint_path, launcher_dir; candidates_per_round=nothing)
    fit = load_fit_config(source_profile)
    isempty(fit.temporal) && error("The source profile must fit temporal parameters")
    saved = load_checkpoint(checkpoint_path)
    old_horizons = fit.options.horizons
    1 <= saved.stage <= length(old_horizons) &&
        old_horizons[1:saved.stage] == saved.options.horizons[1:saved.stage] ||
        error("The checkpoint and profile must have the same completed horizons")
    saved.stage < length(old_horizons) || error("The checkpoint is already at the final horizon")

    # Resolve the January rise and March peak between the December and April anchors.
    wave_horizons = [494, 508, 522, 538, 550, 564, 578, 592, 606]
    retained = [day for day in old_horizons if day <= max(480, saved.horizon) || day > 606]
    added = [day for day in wave_horizons if saved.horizon < day <= last(old_horizons)]
    anchors = fit.checkpoint_policy === nothing ? Int[] : fit.checkpoint_policy.anchors
    horizons = sort!(unique(vcat(retained, added, anchors, last(old_horizons))))

    raw = TOML.parsefile(source_profile)
    search = raw["search"]
    for key in ("start_day", "step_days", "end_day")
        delete!(search, key)
    end
    search["horizons"] = horizons
    if candidates_per_round !== nothing
        random_count = candidates_per_round - saved.options.survivors
        random_count > 0 || error("The round budget must exceed the saved survivor count")
        # Later temporal rounds divide random_starts by four and reserve slots for the survivors.
        search["random_starts"] = saved.stage == 1 ? random_count : 4 * random_count
        search["trials_per_survivor"] = 0
    end
    get!(raw, "scoring", Dict{String,Any}())["recent_weight"] = 0.45

    directory = mktempdir(dirname(source_profile); prefix="fit_omicron_", cleanup=false)
    path = joinpath(directory, "fit.toml")
    MTA._relocate_fit_paths!(raw, source_profile, fit.evaluator.config, directory)
    launcher = raw["launcher"]
    launcher["project_dir"] = launcher_dir
    launcher["advanced_cli"] = joinpath(launcher_dir, "advanced_cli.jl")
    launcher["write_household_attack_rate"] = true
    MTA._load_fit_config(path, raw)
    open(io -> TOML.print(io, raw), path, "w")

    println(stderr, "Day ", saved.horizon, " checkpoint accepted=", saved.accepted)
    println(stderr, "Future horizons ", horizons[saved.stage+1:end])
    candidates_per_round === nothing || println(stderr, "Candidates per round up to ", candidates_per_round)
    println(path)
end

length(ARGS) in (3, 4) ||
    error("Usage: julia --project=. scripts/prepare_dec14_omicron_fit.jl FIT.toml CHECKPOINT.jls HAR_LAUNCHER_DIR [CANDIDATES_PER_ROUND]")
candidates_per_round = length(ARGS) == 4 ? parse(Int, ARGS[4]) : nothing
prepare_omicron_fit(abspath.(ARGS[1:3])...; candidates_per_round)
