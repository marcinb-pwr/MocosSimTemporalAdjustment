using JSON

length(ARGS) == 2 || error("Usage: julia --project=. scripts/prepare_dec14_balance_start.jl CANDIDATE_46.json CONTROL.json")
source, destination = abspath.(ARGS)
source != destination || error("Write the control to a separate file")

config = JSON.parsefile(source)
severity = config["initial_conditions"]
severity["death_multiplier"] == 1 || error("Expected the candidate 46 death multiplier of 1")
severity["hospitalization_multiplier"] = 1.0

if isfile(destination)
    JSON.parsefile(destination) == config || error("A different control already exists at $destination")
else
    mkpath(dirname(destination))
    mktemp(dirname(destination)) do temporary, io
        JSON.print(io, config, 2)
        println(io)
        close(io)
        mv(temporary, destination)
    end
end

println("Prepared candidate 46 control at $destination")
