using MocosSimTemporalAdjustment

usage = "Usage: julia --project=. scripts/search_starting_point.jl START.toml [--wide] [--resume RUN_DIR [--retry-missing]] [--check]"
isempty(ARGS) && error(usage)
flags = ARGS[2:end]
resume_from = nothing
resume_index = findfirst(==("--resume"), flags)
if resume_index !== nothing
    resume_index < length(flags) && !startswith(flags[resume_index+1], "--") || error(usage)
    resume_from = flags[resume_index+1]
    deleteat!(flags, resume_index:resume_index+1)
end
allunique(flags) && all(in(("--wide", "--retry-missing", "--check")), flags) || error(usage)
check = "--check" in flags
result = search_starting_point(ARGS[1]; wide="--wide" in flags, check, resume_from,
                               retry_missing="--retry-missing" in flags)
if !check
    println("Result: ", result.status)
    if result.seed_path !== nothing
        println("Starting configuration: ", result.seed_path)
        result.fit_profile === nothing || println("Fit profile: ", result.fit_profile)
    end
    result.status == "insufficient_pairs" && exit(1)
end
