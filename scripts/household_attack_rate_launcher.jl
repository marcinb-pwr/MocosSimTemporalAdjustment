using JSON
using MocosSimLauncher
import MocosSim

include(joinpath(@__DIR__, "..", "src", "launcher_command.jl"))
include(joinpath(@__DIR__, "..", "src", "household_attack_rate.jl"))

struct HouseholdAttackRateOutput <: MocosSimLauncher.Output
    path::String
    horizon::Int
    trajectories::Vector{Union{Nothing,NamedTuple}}
end

function MocosSimLauncher.pushtrajectory!(output::HouseholdAttackRateOutput, trajectory_id::Integer,
                                         write_lock::Base.AbstractLock, state::MocosSim.SimState,
                                         params::MocosSim.SimParams, ::MocosSimLauncher.DetectionCallback)
    if MocosSim.time(state) < output.horizon && !isempty(state.queue)
        error("Simulation stopped before the household attack rate horizon with events remaining")
    end
    episodes = ((time=Float64(MocosSim.time(event)), subject=MocosSim.subject(event), source=MocosSim.source(event))
                for event in state.forest.infections)
    result = _household_attack_rates(episodes, MocosSim.numindividuals(state),
        person -> MocosSim.householdof(params, person), person -> MocosSim.age(params, person), output.horizon)
    lock(write_lock) do
        output.trajectories[trajectory_id] = (; trajectory_id, result.households, result.care_units)
    end
    nothing
end

function MocosSimLauncher.aftertrajectories(output::HouseholdAttackRateOutput, ::MocosSim.SimParams)
    # A missing row indicates a trajectory failure that the launcher reports.
    all(!isnothing, output.trajectories) || return nothing
    summary = (; method=HOUSEHOLD_ATTACK_RATE_METHOD, horizon=output.horizon,
        followup_days=HOUSEHOLD_FOLLOWUP_DAYS, last_infection_cutoff=output.horizon - HOUSEHOLD_FOLLOWUP_DAYS,
        output.trajectories)
    mktemp(dirname(output.path)) do temporary, io
        JSON.print(io, summary, 2)
        println(io)
        close(io)
        Base.Filesystem.rename(temporary, output.path)
    end
    nothing
end

function main(args)
    option = findfirst(==(HOUSEHOLD_ATTACK_RATE_OPTION), args)
    option !== nothing && 1 < option < length(args) ||
        error("Usage: household_attack_rate_launcher.jl CONFIG --output-household-attack-rate PATH [launcher options]")
    hasmethod(MocosSimLauncher.launch, Tuple{Vector{String}}, (:extra_outputs,)) ||
        error("Household summaries require MocosSimLauncher with the extra_outputs launch option")
    config = JSON.parsefile(first(args))
    path = abspath(args[option + 1])
    output = HouseholdAttackRateOutput(path, config["stop_simulation_time"],
        Vector{Union{Nothing,NamedTuple}}(nothing, config["num_trajectories"]))
    launcher_args = copy(args)
    deleteat!(launcher_args, option:option+1)
    MocosSimLauncher.launch(launcher_args; extra_outputs=[output])
end

main(ARGS)
