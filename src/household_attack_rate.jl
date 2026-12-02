const HOUSEHOLD_FOLLOWUP_DAYS = 14
const HOUSEHOLD_ATTACK_RATE_METHOD = "single_introduction"

mutable struct _HouseholdOutbreak
    last_infection::Float64
    contacts::Int
    care_unit::Bool
    introductions::Int
    direct_cases::Int
    later_generation_cases::Int
end

# Events are successful infection episodes in chronological order. Each
# source points to its most recent infection in the transmission forest.
function _household_attack_rates(events, population_size, household_of, age_of, horizon)
    followup_days = HOUSEHOLD_FOLLOWUP_DAYS
    generation = fill(-1, population_size)
    outbreaks = Dict{Int,_HouseholdOutbreak}()
    for event in events
        0 <= event.time < horizon || continue
        household = household_of(event.subject)
        length(household) > 1 || continue
        outbreak = get!(outbreaks, first(household)) do
            care_unit = length(household) >= 10 && all(person -> age_of(person) >= 80, household)
            _HouseholdOutbreak(event.time, length(household) - 1, care_unit, 0, 0, 0)
        end
        outbreak.last_infection = event.time
        if event.source in household
            parent_generation = generation[event.source]
            parent_generation >= 0 || error("Missing infection episode for household source")
            if generation[event.subject] == -1
                outbreak.direct_cases += parent_generation == 0
                outbreak.later_generation_cases += parent_generation > 0
            end
            generation[event.subject] = parent_generation + 1
        else
            outbreak.introductions += 1
            generation[event.subject] = 0
        end
    end

    cutoff = horizon - followup_days
    all_outbreaks = collect(values(outbreaks))
    function summarize(care_units)
        group = filter(outbreak -> outbreak.care_unit == care_units, all_outbreaks)
        closed = filter(outbreak -> outbreak.last_infection <= cutoff, group)
        eligible = filter(outbreak -> outbreak.introductions == 1, closed)
        contacts = sum((outbreak.contacts for outbreak in eligible); init=0)
        direct_cases = sum((outbreak.direct_cases for outbreak in eligible); init=0)
        later_generation_cases = sum((outbreak.later_generation_cases for outbreak in eligible); init=0)
        secondary_cases = direct_cases + later_generation_cases
        households_without_spread = count(outbreak -> outbreak.direct_cases + outbreak.later_generation_cases == 0,
                                          eligible)
        (; households=length(eligible), contacts, secondary_cases, direct_cases, later_generation_cases,
           households_without_spread, excluded_recent_households=length(group) - length(closed),
           excluded_non_single_introductions=length(closed) - length(eligible),
           attack_rate=contacts == 0 ? nothing : secondary_cases / contacts)
    end
    (; households=summarize(false), care_units=summarize(true), method=HOUSEHOLD_ATTACK_RATE_METHOD,
       followup_days, last_infection_cutoff=cutoff)
end
