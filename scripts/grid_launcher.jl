using JSON
using MocosSimLauncher
import MocosSim

include(joinpath(@__DIR__, "..", "src", "household_attack_rate.jl"))

length(ARGS) == 3 && ARGS[2] == "--output-daily" ||
    error("Usage: grid_launcher.jl CONFIG --output-daily OUTPUT")
const GRID_CONFIG = JSON.parsefile(ARGS[1])
const GRID_HORIZON = Int(GRID_CONFIG["stop_simulation_time"])
const GRID_METRICS = joinpath(dirname(ARGS[3]), "grid_metrics.json")
GRID_CONFIG["num_trajectories"] == 1 || error("Grid warmup requires one trajectory per evaluation")

# The pinned launcher passes a function to simulate!. Interpose only in this
# subprocess and invoke the original simulator with the standard callback.
function MocosSim.simulate!(state::MocosSim.SimState, params::MocosSim.SimParams, callback::Function)
    detections = zeros(Int, GRID_HORIZON)
    deaths = zeros(Int, GRID_HORIZON)
    observe = function (event, simstate, simparams)
        time = Float64(MocosSim.time(event))
        if 0 <= time < GRID_HORIZON
            day = floor(Int, time) + 1
            MocosSim.isdetection(event) && (detections[day] += 1)
            if MocosSim.istransmission(event)
                # The launcher defines deaths from the sampled progression.
                # Read it now because recovery or reinfection can overwrite it.
                progression = MocosSim.progressionof(simstate, MocosSim.subject(event))
                if !ismissing(progression.death_time)
                    death_time = time + Float64(progression.death_time)
                    death_time < GRID_HORIZON && (deaths[floor(Int, death_time) + 1] += 1)
                end
            end
        end
        callback(event, simstate, simparams)
    end
    invoke(MocosSim.simulate!, Tuple{MocosSim.SimState,MocosSim.SimParams,Any}, state, params, observe)
    if MocosSim.time(state) < GRID_HORIZON && !isempty(state.queue)
        error("Simulation stopped before the grid horizon with events remaining")
    end

    forest = state.forest.infections
    episodes = ((time=Float64(MocosSim.time(event)), subject=MocosSim.subject(event), source=MocosSim.source(event))
                for event in forest)
    household = _household_attack_rates(episodes, MocosSim.numindividuals(state),
        person -> MocosSim.householdof(params, person), person -> MocosSim.age(params, person),
        GRID_HORIZON)
    infections = count(event -> 0 <= MocosSim.time(event) < GRID_HORIZON, forest)
    open(GRID_METRICS, "w") do io
        JSON.print(io, (; horizon=GRID_HORIZON, infections, detections, deaths,
                        death_times_source="infection_progression", household), 2)
        println(io)
    end
    nothing
end

MocosSimLauncher.launch([ARGS[1]])
isfile(GRID_METRICS) || error("The launcher did not produce grid event counts")
