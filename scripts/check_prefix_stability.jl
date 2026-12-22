using CodecZlib
using JLD2
using JSON
include(joinpath(@__DIR__, "..", "src", "episode_checks.jl"))

length(ARGS) == 2 ||
    error("Usage: julia --project=. scripts/check_prefix_stability.jl SHORT_RUN_DIR LONG_RUN_DIR")

short_dir, long_dir = ARGS
short = JSON.parsefile(joinpath(short_dir, "config_candidate.json"))
long = JSON.parsefile(joinpath(long_dir, "config_candidate.json"))
short_day = Int(pop!(short, "stop_simulation_time"))
long_day = Int(pop!(long, "stop_simulation_time"))
0 < short_day < long_day || error("Provide the shorter run first")
short == long || error("The two configurations must match apart from stop_simulation_time")

daily_keys(group) = sort!(filter(k -> startswith(k, "daily_"), collect(keys(group))))
comparisons = map(1:Int(short["num_trajectories"])) do trajectory
    jldopen(joinpath(short_dir, "output_daily.jld2"), "r") do short_file
        jldopen(joinpath(long_dir, "output_daily.jld2"), "r") do long_file
            short_group = short_file[string(trajectory)]
            long_group = long_file[string(trajectory)]
            metrics = daily_keys(short_group)
            all(in(metrics), ("daily_infections", "daily_detections", "daily_deaths", "daily_hospitalizations")) ||
                error("Missing core daily series")
            metrics == daily_keys(long_group) || error("Daily series differ between runs. Check launcher revisions.")
            if "daily_reinfections" in metrics
                _check_episode_series(short_group, short_day)
                _check_episode_series(long_group, long_day)
            end
            Dict(metric => begin
                earlier = short_group[metric]
                later = long_group[metric]
                length(earlier) >= short_day && length(later) >= long_day ||
                    error("Incomplete output for $metric in trajectory $trajectory")
                a = view(earlier, 1:short_day)
                b = view(later, 1:short_day)
                changes = findall(a .!= b)
                Dict("first_changed_day" => isempty(changes) ? nothing : first(changes),
                     "changed_days" => length(changes), "short_total" => sum(a), "long_prefix_total" => sum(b))
            end for metric in metrics)
        end
    end
end
stable = all(comparison["changed_days"] == 0 for row in comparisons for comparison in values(row))
JSON.print(stdout, Dict("short_horizon" => short_day, "long_horizon" => long_day, "seed" => short["params_seed"],
                        "stable" => stable, "trajectories" => comparisons), 2)
println()
exit(stable ? 0 : 1)
