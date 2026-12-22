const HOUSEHOLD_ATTACK_RATE_OPTION = "--output-household-attack-rate"
const HOUSEHOLD_ATTACK_RATE_FILE = "household_attack_rate.json"

function _candidate_launcher_command(directory, julia_bin, project_dir, advanced_cli;
                                     threads, compiled_modules, write_summary, write_household_attack_rate)
    if write_household_attack_rate && advanced_cli == joinpath(project_dir, "advanced_cli.jl")
        advanced_cli = normpath(joinpath(@__DIR__, "..", "scripts", "household_attack_rate_launcher.jl"))
    end
    args = String[julia_bin, "--startup-file=no", "--project=$project_dir", "--threads=$threads"]
    compiled_modules || push!(args, "--compiled-modules=no")
    append!(args, [advanced_cli, joinpath(directory, "config_candidate.json"),
                   "--output-daily", joinpath(directory, "output_daily.jld2")])
    write_summary && append!(args, ["--output-summary", joinpath(directory, "summary.jld2")])
    write_household_attack_rate &&
        append!(args, [HOUSEHOLD_ATTACK_RATE_OPTION, joinpath(directory, HOUSEHOLD_ATTACK_RATE_FILE)])
    Cmd(Cmd(args); dir=project_dir)
end
