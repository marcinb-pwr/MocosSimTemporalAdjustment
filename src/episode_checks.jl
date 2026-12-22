"""Verify daily episode identities before fitting, including recovered Slurm workers."""
function _check_episode_series(group, horizon)
    function counts(key)
        haskey(group, key) || error("Missing $key in episode report. Re-run the trajectory with the pinned launcher.")
        values = group[key]
        values isa AbstractVector{<:Integer} && length(values) >= horizon ||
            error("Incomplete or invalid episode series $key")
        data = view(values, 1:horizon)
        all(>=(0), data) || error("Negative count in $key")
        data
    end
    ages = ("00_04", "05_14", "15_34", "35_59", "60_79", "80_plus")
    variants = ("chinese", "british", "delta", "omicron")
    infections = counts("daily_infections")
    repeated = counts("daily_reinfections")
    counts("daily_first_infections") + repeated == infections ||
        error("First infections and reinfections do not add up to daily infections")
    fields = (("infections","infections"), ("reinfections","reinfections"),
              ("detections","detections"), ("deaths","deaths"),
              ("hospitalizations","hospitalization_admissions"), ("hospital_releases","hospitalization_releases"))
    for (name, age_key) in fields
        total = counts("daily_$name")
        sum(counts("daily_age_$(age)_$age_key") for age in ages) == total ||
            error("Age totals differ for daily_$name")
        sum(counts("daily_variant_$(name)_$variant") for variant in variants) == total ||
            error("Variant totals differ for daily_$name")
        if name in ("detections", "deaths")
            counts("daily_age_total_$name") == total || error("Age total alias differs for daily_$name")
        end
    end
    for variant in variants
        events = counts("daily_variant_infections_$variant")
        all(counts("daily_variant_reinfections_$variant") .<= events) ||
            error("More reinfections than infections with $variant")
        cumulative = cumsum(events)
        for metric in ("detections", "deaths")
            all(cumsum(counts("daily_variant_$(metric)_$variant")) .<= cumulative) ||
                error("Cumulative $metric exceed infections with $variant")
        end
    end
    nothing
end
