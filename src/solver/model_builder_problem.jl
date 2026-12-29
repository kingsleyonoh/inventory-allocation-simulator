function _solver_context(snapshot, scenarios)::NamedTuple
    policy = _solver_field(snapshot, :policy)
    skus = _active_items(_solver_items(snapshot, :skus))
    inventory = _solver_items(snapshot, :inventory_positions)
    sku_by_id = Dict(_solver_string(item, :id) => item for item in skus)
    active_sku_ids = Set(keys(sku_by_id))
    inv_by_node = Dict(
        (_solver_string(item, :warehouse_id), _solver_string(item, :sku_id)) => item
        for item in inventory if _solver_string(item, :sku_id) in active_sku_ids
    )
    return (
        policy = policy,
        objective = _solver_string(policy, :objective, "balanced"),
        horizon = max(_solver_int(policy, :planning_horizon_days, 1), 1),
        service_level = _solver_float(policy, :service_level_target, 0.95),
        max_cost = _solver_field(policy, :max_transfer_cost_cents, nothing),
        allow_cross_region = _solver_bool(policy, :allow_cross_region, true),
        warehouses = _active_items(_solver_items(snapshot, :warehouses)),
        skus = skus,
        lanes = _active_items(_solver_items(snapshot, :transfer_lanes)),
        demands = _demand_by_node(scenarios),
        sku_by_id = sku_by_id,
        inv_by_node = inv_by_node,
    )
end

function _solver_nodes_and_lanes(ctx)::NamedTuple
    warehouse_by_id = Dict{String,Any}(_solver_string(item, :id) => item for item in ctx.warehouses)
    seen_nodes = Set{Tuple{String,String}}()
    nodes = Tuple{String,String}[]
    sizehint!(nodes, length(ctx.inv_by_node) + length(ctx.demands))
    for key in keys(ctx.inv_by_node)
        if !(key in seen_nodes)
            push!(seen_nodes, key)
            push!(nodes, key)
        end
    end
    for key in keys(ctx.demands)
        if haskey(ctx.sku_by_id, key[2]) && !(key in seen_nodes)
            push!(seen_nodes, key)
            push!(nodes, key)
        end
    end
    blocked_by_region = false
    allowed_lanes = Any[]
    lane_from_ids = String[]
    lane_to_ids = String[]
    lane_costs = Int[]
    lane_capacities = Union{Nothing,Float64}[]
    for lane in ctx.lanes
        from_id = _solver_string(lane, :from_warehouse_id)
        to_id = _solver_string(lane, :to_warehouse_id)
        haskey(warehouse_by_id, from_id) || continue
        haskey(warehouse_by_id, to_id) || continue
        if !ctx.allow_cross_region && _solver_string(warehouse_by_id[from_id], :region) != _solver_string(warehouse_by_id[to_id], :region)
            blocked_by_region = true
            continue
        end
        push!(allowed_lanes, lane)
        push!(lane_from_ids, from_id)
        push!(lane_to_ids, to_id)
        push!(lane_costs, _solver_int(lane, :cost_per_unit_cents))
        raw_cap = _solver_field(lane, :capacity_units_day, nothing)
        push!(lane_capacities, raw_cap === nothing ? nothing : Float64(raw_cap))
    end
    sku_ids = String[_solver_string(sku, :id) for sku in ctx.skus]
    for idx in eachindex(allowed_lanes)
        from_id = lane_from_ids[idx]
        to_id = lane_to_ids[idx]
        for sku_id in sku_ids
            from_node = (from_id, sku_id)
            if !(from_node in seen_nodes)
                push!(seen_nodes, from_node)
                push!(nodes, from_node)
            end
            to_node = (to_id, sku_id)
            if !(to_node in seen_nodes)
                push!(seen_nodes, to_node)
                push!(nodes, to_node)
            end
        end
    end
    return merge(ctx, (
        warehouse_by_id = warehouse_by_id,
        nodes = nodes,
        allowed_lanes = allowed_lanes,
        blocked_by_region = blocked_by_region,
        lane_from_ids = lane_from_ids,
        lane_to_ids = lane_to_ids,
        lane_costs = lane_costs,
        lane_capacities = lane_capacities,
        sku_ids = sku_ids,
    ))
end

function _region_blocked_with_demand(problem)::Bool
    return isempty(problem.allowed_lanes) && problem.blocked_by_region && any(
        max(get(problem.demands, node, 0.0) - get(problem.available, node, 0.0), 0.0) > 0
        for node in problem.nodes
    )
end

function _solver_stock_maps(nodes, inv_by_node)::NamedTuple
    available = Dict{Tuple{String,String},Float64}()
    safety = Dict{Tuple{String,String},Float64}()
    for node in nodes
        inv = get(inv_by_node, node, nothing)
        available[node] = inv === nothing ? 0.0 : _solver_float(inv, :available_units, _solver_float(inv, :on_hand_units) - _solver_float(inv, :reserved_units) + _solver_float(inv, :inbound_units))
        safety[node] = inv === nothing ? 0.0 : _solver_float(inv, :safety_stock_units)
    end
    return (available = available, safety = safety)
end

function _initialize_solver_model(config::AllocationSolverConfig, lane_sku_keys, nodes)::NamedTuple
    model = Model(HiGHS.Optimizer)
    set_silent(model)
    set_time_limit_sec(model, config.timeout_seconds)
    set_optimizer_attribute(model, "mip_rel_gap", config.max_gap)
    @variable(model, transfer[lane_sku_keys] >= 0)
    @variable(model, unmet[nodes] >= 0)
    return (model = model, transfer = transfer, unmet = unmet)
end

const _EMPTY_LANE_SKU_KEYS = Tuple{Int,String}[]

function _flow_functions(transfer, lane_sku_keys, lane_from_ids::Vector{String}, lane_to_ids::Vector{String}, available)::NamedTuple
    incoming_keys = Dict{Tuple{String,String},Vector{Tuple{Int,String}}}()
    outgoing_keys = Dict{Tuple{String,String},Vector{Tuple{Int,String}}}()
    for key in lane_sku_keys
        idx, sku_id = key
        push!(get!(incoming_keys, (lane_to_ids[idx], sku_id), Tuple{Int,String}[]), key)
        push!(get!(outgoing_keys, (lane_from_ids[idx], sku_id), Tuple{Int,String}[]), key)
    end
    incoming(node) = begin
        keys_for_node = get(incoming_keys, node, _EMPTY_LANE_SKU_KEYS)
        isempty(keys_for_node) && return 0.0
        return sum(transfer[k] for k in keys_for_node)
    end
    outgoing(node) = begin
        keys_for_node = get(outgoing_keys, node, _EMPTY_LANE_SKU_KEYS)
        isempty(keys_for_node) && return 0.0
        return sum(transfer[k] for k in keys_for_node)
    end
    ending(node) = available[node] + incoming(node) - outgoing(node)
    has_incoming(node) = haskey(incoming_keys, node)
    return (incoming = incoming, outgoing = outgoing, ending = ending, has_incoming = has_incoming, incoming_keys = incoming_keys, outgoing_keys = outgoing_keys)
end

function _build_solver_problem(snapshot, scenarios, config::AllocationSolverConfig)::NamedTuple
    ctx = _solver_nodes_and_lanes(_solver_context(snapshot, scenarios))
    stock = _solver_stock_maps(ctx.nodes, ctx.inv_by_node)
    lane_sku_keys = Tuple{Int,String}[]
    sizehint!(lane_sku_keys, length(ctx.allowed_lanes) * length(ctx.sku_ids))
    for i in eachindex(ctx.allowed_lanes)
        for sku_id in ctx.sku_ids
            push!(lane_sku_keys, (i, sku_id))
        end
    end
    variables = _initialize_solver_model(config, lane_sku_keys, ctx.nodes)
    flows = _flow_functions(variables.transfer, lane_sku_keys, ctx.lane_from_ids, ctx.lane_to_ids, stock.available)
    return merge(ctx, stock, variables, (lane_sku_keys = lane_sku_keys, flows = flows))
end

function _add_lane_capacity_constraints!(problem)
    for (idx, capacity) in enumerate(problem.lane_capacities)
        capacity === nothing && continue
        cap_limit = capacity * problem.horizon
        for sku_id in problem.sku_ids
            @constraint(problem.model, problem.transfer[(idx, sku_id)] <= cap_limit)
        end
    end
end

function _add_node_constraints!(problem)
    for node in problem.nodes
        demand = get(problem.demands, node, 0.0)
        out_expr = problem.flows.outgoing(node)
        end_expr = problem.available[node] + problem.flows.incoming(node) - out_expr
        @constraint(problem.model, out_expr <= max(problem.available[node] - problem.safety[node], 0.0))
        @constraint(problem.model, end_expr + problem.unmet[node] >= demand)
        if problem.flows.has_incoming(node)
            @constraint(problem.model, end_expr >= problem.safety[node])
            @constraint(problem.model, problem.unmet[node] <= (1.0 - problem.service_level) * demand)
        end
    end
end

function _add_warehouse_capacity_constraints!(problem)
    nodes_by_wh = Dict{String,Vector{Tuple{String,String}}}()
    for node in problem.nodes
        push!(get!(nodes_by_wh, node[1], Tuple{String,String}[]), node)
    end
    sku_volumes = Dict{String,Float64}(sku_id => _solver_float(sku, :unit_volume, 1.0) for (sku_id, sku) in problem.sku_by_id)
    for wh in problem.warehouses
        wh_id = _solver_string(wh, :id)
        wh_nodes = get(nodes_by_wh, wh_id, Tuple{String,String}[])
        @constraint(problem.model, sum(problem.flows.ending(node) * get(sku_volumes, node[2], 1.0) for node in wh_nodes; init = 0.0) <= _solver_float(wh, :capacity_units))
    end
end

function _transfer_cost_expr(problem)
    return sum(problem.transfer[(idx, sku_id)] * problem.lane_costs[idx] for (idx, sku_id) in problem.lane_sku_keys; init = 0.0)
end

function _benefit_terms(problem)
    terms = Any[]
    for node in problem.nodes
        sku = get(problem.sku_by_id, node[2], nothing)
        sku === nothing && continue
        shortage_before = max(get(problem.demands, node, 0.0) - problem.available[node], 0.0)
        coef = problem.objective == "maximize_margin" ? _solver_int(sku, :unit_margin_cents) : _objective_benefit_cents(problem.objective, sku, 1)
        push!(terms, coef * (shortage_before - problem.unmet[node]))
    end
    return terms
end

function _set_solver_objective!(problem, transfer_cost_expr)
    holding_costs = Dict{String,Int}(sku_id => _solver_int(sku, :holding_cost_cents, 0) for (sku_id, sku) in problem.sku_by_id)
    holding_expr = sum(
        problem.flows.incoming(node) * get(holding_costs, node[2], 0)
        for node in problem.nodes if problem.flows.has_incoming(node); init = 0.0
    )
    @objective(problem.model, Max, sum(_benefit_terms(problem); init = 0.0) - transfer_cost_expr - holding_expr)
end

function _add_solver_constraints_and_objective!(problem)
    _add_lane_capacity_constraints!(problem)
    _add_node_constraints!(problem)
    _add_warehouse_capacity_constraints!(problem)
    transfer_cost_expr = _transfer_cost_expr(problem)
    problem.max_cost !== nothing && @constraint(problem.model, transfer_cost_expr <= Float64(problem.max_cost))
    _set_solver_objective!(problem, transfer_cost_expr)
end

function _solver_decision(model, config::AllocationSolverConfig)::NamedTuple
    status = string(termination_status(model))
    primal = primal_status(model)
    gap = try
        JuMP.MOI.get(model, JuMP.MOI.RelativeGap())
    catch
        status in _SOLVER_SUCCESS_STATUSES ? 0.0 : nothing
    end
    decision = solver_outcome_decision(status, gap, primal == JuMP.MOI.FEASIBLE_POINT, config.max_gap)
    return (status = status, decision = decision)
end
