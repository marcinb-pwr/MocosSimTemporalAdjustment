using JSON, TOML, MocosSimTemporalAdjustment
const MTA = MocosSimTemporalAdjustment

# Replay one saved finalist per array task, without proposing new parameters.
function replay_episode_reports(source, launcher_dir, output, task)
    source, launcher_dir, output = abspath.((source, launcher_dir, output))
    result = JSON.parsefile(joinpath(source, "fit_result.json"))
    seeds = Int.(result["replicate_seeds"])
    !isempty(seeds) && allunique(seeds) || error("Expected distinct saved replicate seeds")
    horizon = Int(result["horizon"])
    best = JSON.parsefile(joinpath(source, "best_config.json"))
    best["stop_simulation_time"] == horizon || error("Mismatched best_config and fit horizon")
    raw = TOML.parsefile(joinpath(source, "fit.toml"))
    cfg = raw["launcher"]
    cfg["project_dir"] = launcher_dir
    cfg["advanced_cli"] = joinpath(launcher_dir, "advanced_cli.jl")
    cfg["julia_bin"] = joinpath(Sys.BINDIR, Base.julia_exename())
    cfg["write_household_attack_rate"] = true
    cfg["write_summary"] = true
    cfg["output_dir"] = output
    output == source && error("Use a separate output directory")
    cfg["input_base_dir"] = MTA._config_path(source, get(cfg, "input_base_dir", "."))
    for metric in raw["metrics"]
        metric["file"] = MTA._config_path(source, metric["file"])
    end
    cfg["base_config"] = joinpath(source, "best_config.json")
    raw["search"]["checkpoint_dir"] = joinpath(output, "checkpoints")
    fit = mktempdir() do directory
        path = joinpath(directory, "replay.toml")
        open(io -> TOML.print(io, raw), path, "w")
        load_fit_config(path)
    end
    evaluator = fit.evaluator
    MTA._daily_reporting(evaluator) == "episodes-v1" || error("Use the episode-aware launcher")
    values = Dict(Symbol(k) => Float64(v) for (k,v) in result["values"])
    for seed in seeds
        rendered = render_candidate(evaluator, values, horizon, seed)
        rendered == merge(best, Dict("params_seed" => seed)) ||
            error("Rendered candidate differs from the saved winner beyond its seed")
    end
    println("Daily reporting episodes-v1, horizon $horizon, seed indices 1:$(length(seeds))")
    println("Saved seeds ", seeds)
    println("New replay directories under ", output)
    task == "--check" && return
    i = parse(Int, task)
    checkbounds(Bool, seeds, i) || error("Expected a one-based replicate index")
    seed = seeds[i]
    score = evaluator(values, horizon, seed)
    isfinite(score) || error("Failed replay. Inspect evaluation.json in the new output directory.")
    println("Seed $seed scored $score")
end

length(ARGS) == 4 || error("Usage: replay_episode_reports.jl FIT_DIR LAUNCHER_DIR OUTPUT_DIR --check|SEED_INDEX")
replay_episode_reports(ARGS...)
