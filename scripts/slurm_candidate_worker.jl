#!/usr/bin/env julia

using JSON

include(joinpath(@__DIR__, "..", "src", "launcher_command.jl"))

function write_status(path, payload)
    temporary = path * ".tmp"
    open(temporary, "w") do io
        JSON.print(io, payload, 2)
        println(io)
    end
    Base.Filesystem.rename(temporary, path)
end

function main()
    length(ARGS) in (8, 9) ||
        error("expected LIST_FILE JULIA_BIN PROJECT_DIR ADVANCED_CLI TIMEOUT THREADS COMPILED_MODULES WRITE_SUMMARY [WRITE_HOUSEHOLD_ATTACK_RATE]")
    list_file, julia_bin, project_dir, advanced_cli = ARGS[1:4]
    timeout_seconds = parse(Float64, ARGS[5])
    threads = parse(Int, ARGS[6])
    compiled_modules = lowercase(ARGS[7]) == "true"
    write_summary = lowercase(ARGS[8]) == "true"
    write_household_attack_rate = length(ARGS) == 9 && lowercase(ARGS[9]) == "true"
    isfinite(timeout_seconds) && timeout_seconds > 0 || error("timeout must be positive and finite")
    threads > 0 || error("threads must be positive")

    task_id = parse(Int, get(ENV, "SLURM_ARRAY_TASK_ID", "0"))
    entries = readlines(list_file)
    0 <= task_id < length(entries) || error("array task ID is outside candidate list")
    directory = strip(entries[task_id + 1])
    !isempty(directory) || error("candidate directory is empty")
    config_path = joinpath(directory, "config_candidate.json")
    daily_path = joinpath(directory, "output_daily.jld2")
    status_path = joinpath(directory, "worker_status.json")
    stdout_path = joinpath(directory, "stdout.log")
    stderr_path = joinpath(directory, "stderr.log")
    command = _candidate_launcher_command(directory, julia_bin, project_dir, advanced_cli;
        threads, compiled_modules, write_summary, write_household_attack_rate)

    status = Dict{String,Any}("status" => "failed", "timed_out" => false,
        "exit_code" => nothing, "command" => collect(command))
    started = time_ns()
    try
        isfile(config_path) || error("candidate config is missing: $config_path")
        open(stdout_path, "w") do stdout_io
            open(stderr_path, "w") do stderr_io
                process = run(pipeline(command; stdout=stdout_io, stderr=stderr_io); wait=false)
                try
                    timed = timedwait(() -> process_exited(process), timeout_seconds;
                                      pollint=min(0.25, timeout_seconds))
                    if timed == :timed_out
                        status["timed_out"] = true
                        kill(process, Base.SIGKILL)
                    end
                    wait(process)
                    status["exit_code"] = process.exitcode
                    status["termination_signal"] = process.termsignal
                    timed == :timed_out && error("launcher timed out")
                    success(process) || error("launcher exited with code $(process.exitcode)")
                finally
                    if !process_exited(process)
                        kill(process, Base.SIGKILL)
                        wait(process)
                    end
                end
            end
        end
        isfile(daily_path) || error("launcher did not write daily output")
        status["status"] = "completed"
    catch err
        err isa InterruptException && rethrow()
        status["error"] = sprint(showerror, err)
    finally
        status["elapsed_seconds"] = (time_ns() - started) / 1e9
        write_status(status_path, status)
    end
    status["status"] == "completed" || exit(1)
end

main()
