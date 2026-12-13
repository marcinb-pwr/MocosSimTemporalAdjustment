"""Slurm scheduler resources and polling behavior for candidate-array execution."""
struct SlurmOptions
    submit_command::String
    queue_command::String
    cancel_command::String
    sbatch_args::Vector{String}
    cpus_per_task::Int
    memory::Union{Nothing,String}
    time_limit::Union{Nothing,String}
    poll_interval_seconds::Float64
    wait_timeout_seconds::Float64
    function SlurmOptions(; submit_command::AbstractString="sbatch",
                          queue_command::AbstractString="squeue",
                          cancel_command::AbstractString="scancel",
                          sbatch_args::AbstractVector{<:AbstractString}=String[],
                          cpus_per_task::Int=1,
                          memory::Union{Nothing,AbstractString}=nothing,
                          time_limit::Union{Nothing,AbstractString}=nothing,
                          poll_interval_seconds::Real=10,
                          wait_timeout_seconds::Real=Inf)
        all(!isempty(strip(value)) for value in (submit_command, queue_command, cancel_command)) ||
            throw(ArgumentError("Slurm command names must not be empty"))
        all(!isempty(strip(value)) && !occursin(r"[\r\n]", value) for value in sbatch_args) ||
            throw(ArgumentError("Slurm sbatch_args must be nonempty single-line arguments"))
        reserved = ("--parsable", "--array", "--cpus-per-task", "--mem", "--time",
                    "--export", "--chdir", "--output", "--error")
        any(arg -> any(option -> arg == option || startswith(arg, option * "="), reserved), sbatch_args) &&
            throw(ArgumentError("execution.slurm.sbatch_args cannot override reserved Slurm options"))
        cpus_per_task > 0 || throw(ArgumentError("Slurm cpus_per_task must be positive"))
        memory === nothing || (!isempty(strip(memory)) && !occursin(r"\s", memory)) ||
            throw(ArgumentError("Slurm memory must be a nonempty value without whitespace"))
        time_limit === nothing || (!isempty(strip(time_limit)) && !occursin(r"\s", time_limit)) ||
            throw(ArgumentError("Slurm time_limit must be a nonempty value without whitespace"))
        isfinite(poll_interval_seconds) && poll_interval_seconds > 0 ||
            throw(ArgumentError("Slurm poll_interval_seconds must be finite and positive"))
        !isnan(wait_timeout_seconds) && wait_timeout_seconds > 0 ||
            throw(ArgumentError("Slurm wait_timeout_seconds must be positive"))
        new(String(submit_command), String(queue_command), String(cancel_command), String.(sbatch_args),
            cpus_per_task, memory === nothing ? nothing : String(memory),
            time_limit === nothing ? nothing : String(time_limit),
            Float64(poll_interval_seconds), Float64(wait_timeout_seconds))
    end
end

"""Execution controls, separate from search options so existing checkpoints remain readable.

The local backend uses cooperative tasks that wait on independent launcher
processes; the optimizer itself does not need multiple Julia threads. The Slurm
backend submits candidate/seed evaluations as a throttled array. Results retain
proposal order in either backend.
"""
struct ExecutionOptions
    backend::Symbol
    max_workers::Int
    progress::Bool
    progress_interval_seconds::Float64
    slurm::SlurmOptions
    function ExecutionOptions(; backend::Union{Symbol,AbstractString}=:local,
                              max_workers::Int=1, progress::Bool=false,
                              progress_interval_seconds::Real=30,
                              slurm::SlurmOptions=SlurmOptions())
        backend = Symbol(backend)
        backend in (:local, :slurm) ||
            throw(ArgumentError("execution.backend must be \"local\" or \"slurm\""))
        max_workers > 0 || throw(ArgumentError("max_workers must be positive"))
        isfinite(progress_interval_seconds) && progress_interval_seconds > 0 ||
            throw(ArgumentError("progress_interval_seconds must be finite and positive"))
        if backend == :slurm
            slurm.memory === nothing &&
                throw(ArgumentError("execution.slurm.memory is required when backend = \"slurm\""))
            slurm.time_limit === nothing &&
                throw(ArgumentError("execution.slurm.time_limit is required when backend = \"slurm\""))
        end
        new(backend, max_workers, progress, Float64(progress_interval_seconds), slurm)
    end
end

function _evaluate_candidates(evaluator, proposals, horizon, seeds, execution::ExecutionOptions;
                              round::Int=1, max_rounds::Int=1, regularizer=(v,h)->0.0,
                              min_successful_replicates::Int=length(seeds))
    if execution.backend == :slurm
        return _evaluate_candidates_slurm(evaluator, proposals, horizon, seeds, execution;
            round, max_rounds, regularizer, min_successful_replicates)
    end
    isempty(proposals) && return Candidate[]
    workers = min(execution.max_workers, length(proposals))
    total = length(proposals) * length(seeds)
    started = time()
    completed = Ref(0)
    failed = Ref(0)
    last_report = Ref(started)
    first_error = Ref{Any}(nothing)
    if execution.progress
        println(stderr, "day=$horizon round=$round/$max_rounds workers=$workers ",
                "candidates=$(length(proposals)) runs=$total")
    end
    function on_replicate(score)
        first_error[] === nothing || throw(first_error[])
        completed[] += 1
        isfinite(score) || (failed[] += 1)
        now = time()
        if execution.progress && (completed[] == 1 || completed[] == total ||
                                   now - last_report[] >= execution.progress_interval_seconds)
            elapsed = max(now - started, 0.0)
            remaining = elapsed / completed[] * (total - completed[])
            println(stderr, "day=$horizon round=$round/$max_rounds ",
                    "completed=$(completed[])/$total failed=$(failed[]) ",
                    "elapsed_minutes=$(Base.round(elapsed / 60; digits=1)) ",
                    "eta_minutes=$(Base.round(remaining / 60; digits=1))")
            last_report[] = now
        end
        nothing
    end
    if workers == 1
        return [_evaluate(evaluator, values, horizon, seeds; on_replicate=on_replicate,
                          penalty=regularizer(values,horizon), min_successful_replicates)
                for values in proposals]
    end
    jobs = Channel{Int}(length(proposals))
    for index in eachindex(proposals)
        put!(jobs, index)
    end
    close(jobs)
    results = Vector{Candidate}(undef, length(proposals))
    # @async deliberately keeps scoring/JLD2 access on one scheduler thread.
    # Simulation processes run in parallel while these tasks wait for them.
    tasks = Task[]
    try
        @sync for _ in 1:workers
            task = @async begin
                for index in jobs
                    first_error[] === nothing || break
                    try
                        results[index] = _evaluate(evaluator, proposals[index], horizon, seeds;
                            on_replicate=on_replicate, penalty=regularizer(proposals[index],horizon),
                            min_successful_replicates)
                    catch err
                        if first_error[] === nothing
                            first_error[] = err
                            _cancel_evaluations(evaluator)
                        end
                        break
                    end
                end
            end
            push!(tasks, task)
        end
    catch err
        # In particular, Ctrl-C while waiting for the queue must not orphan simulators.
        first_error[] = err
        _cancel_evaluations(evaluator)
        for task in tasks
            try
                wait(task)
            catch
            end
        end
        rethrow()
    end
    first_error[] === nothing || throw(first_error[])
    results
end
