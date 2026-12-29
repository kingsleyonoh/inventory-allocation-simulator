function _find_warehouse_by_code(store::MemoryTenantAdminStore, tenant_id::UUID, code::AbstractString)
    wanted = uppercase(strip(String(code)))
    for row in values(store.warehouses)
        row[:tenant_id] == tenant_id && uppercase(String(row[:code])) == wanted && return row
    end
    return nothing
end

function _find_sku_by_code(store::MemoryTenantAdminStore, tenant_id::UUID, code::AbstractString)
    wanted = uppercase(strip(String(code)))
    for row in values(store.skus)
        row[:tenant_id] == tenant_id && uppercase(String(row[:sku_code])) == wanted && return row
    end
    return nothing
end

function _find_warehouse_by_code(store::SqlTenantAdminStore, tenant_id::UUID, code::AbstractString)
    result = LibPQ.execute(store.connection, """
        SELECT id, tenant_id, code, name, region, latitude, longitude, capacity_units, handling_cost_cents, active
        FROM warehouses
        WHERE tenant_id = \$1 AND upper(code) = \$2
        LIMIT 1
    """, [string(tenant_id), uppercase(strip(String(code)))])
    isempty(result) && return nothing
    return _sql_warehouse_row(first(result))
end

function _find_sku_by_code(store::SqlTenantAdminStore, tenant_id::UUID, code::AbstractString)
    result = LibPQ.execute(store.connection, """
        SELECT id, tenant_id, sku_code, name, category, unit_volume, unit_margin_cents, stockout_cost_cents, holding_cost_cents, active
        FROM skus
        WHERE tenant_id = \$1 AND upper(sku_code) = \$2
        LIMIT 1
    """, [string(tenant_id), uppercase(strip(String(code)))])
    isempty(result) && return nothing
    return _sql_sku_row(first(result))
end

mutable struct ImportLookupCache
    tenant_id::UUID
    warehouses::Dict{String,Any}
    skus::Dict{String,Any}
    warehouses_preloaded::Bool
    skus_preloaded::Bool
    inventory_by_key::Union{Nothing,Dict{Tuple{UUID,UUID},UUID}}
    demand_by_key::Union{Nothing,Dict{Tuple{UUID,UUID,Date},UUID}}
    lanes_by_key::Union{Nothing,Dict{Tuple{UUID,UUID},UUID}}
end

ImportLookupCache(tenant_id::UUID) = ImportLookupCache(tenant_id, Dict{String,Any}(), Dict{String,Any}(), false, false, nothing, nothing, nothing)

function _assert_import_cache_tenant!(cache::ImportLookupCache, tenant_id::UUID)::Nothing
    cache.tenant_id == tenant_id || throw(ArgumentError("ImportLookupCache tenant mismatch"))
    return nothing
end

function _preload_import_warehouses!(cache::ImportLookupCache, store::MemoryTenantAdminStore, tenant_id::UUID)::Nothing
    _assert_import_cache_tenant!(cache, tenant_id)
    cache.warehouses_preloaded && return nothing
    for row in values(store.warehouses)
        row[:tenant_id] == tenant_id || continue
        cache.warehouses[uppercase(String(row[:code]))] = row
    end
    cache.warehouses_preloaded = true
    return nothing
end

function _preload_import_warehouses!(cache::ImportLookupCache, ::SqlTenantAdminStore, tenant_id::UUID)::Nothing
    _assert_import_cache_tenant!(cache, tenant_id)
    return nothing
end

function _preload_import_skus!(cache::ImportLookupCache, store::MemoryTenantAdminStore, tenant_id::UUID)::Nothing
    _assert_import_cache_tenant!(cache, tenant_id)
    cache.skus_preloaded && return nothing
    for row in values(store.skus)
        row[:tenant_id] == tenant_id || continue
        cache.skus[uppercase(String(row[:sku_code]))] = row
    end
    cache.skus_preloaded = true
    return nothing
end

function _preload_import_skus!(cache::ImportLookupCache, ::SqlTenantAdminStore, tenant_id::UUID)::Nothing
    _assert_import_cache_tenant!(cache, tenant_id)
    return nothing
end

function _cached_warehouse_by_code(store::AbstractTenantAdminStore, tenant_id::UUID, code::AbstractString, cache::Union{Nothing,ImportLookupCache})
    cache === nothing && return _find_warehouse_by_code(store, tenant_id, code)
    _assert_import_cache_tenant!(cache, tenant_id)
    _preload_import_warehouses!(cache, store, tenant_id)
    wanted = uppercase(strip(String(code)))
    if cache.warehouses_preloaded
        return get(cache.warehouses, wanted, nothing)
    end
    if haskey(cache.warehouses, wanted)
        return cache.warehouses[wanted]
    end
    found = _find_warehouse_by_code(store, tenant_id, wanted)
    cache.warehouses[wanted] = found
    return found
end

function _cached_sku_by_code(store::AbstractTenantAdminStore, tenant_id::UUID, code::AbstractString, cache::Union{Nothing,ImportLookupCache})
    cache === nothing && return _find_sku_by_code(store, tenant_id, code)
    _assert_import_cache_tenant!(cache, tenant_id)
    _preload_import_skus!(cache, store, tenant_id)
    wanted = uppercase(strip(String(code)))
    if cache.skus_preloaded
        return get(cache.skus, wanted, nothing)
    end
    if haskey(cache.skus, wanted)
        return cache.skus[wanted]
    end
    found = _find_sku_by_code(store, tenant_id, wanted)
    cache.skus[wanted] = found
    return found
end

function _inventory_index!(store::MemoryTenantAdminStore, tenant_id::UUID, cache::ImportLookupCache)::Dict{Tuple{UUID,UUID},UUID}
    _assert_import_cache_tenant!(cache, tenant_id)
    if cache.inventory_by_key === nothing
        idx = Dict{Tuple{UUID,UUID},UUID}()
        for row in values(store.inventory_positions)
            row[:tenant_id] == tenant_id && (idx[(row[:warehouse_id], row[:sku_id])] = row[:id])
        end
        cache.inventory_by_key = idx
    end
    return cache.inventory_by_key::Dict{Tuple{UUID,UUID},UUID}
end

function _demand_index!(store::MemoryTenantAdminStore, tenant_id::UUID, cache::ImportLookupCache)::Dict{Tuple{UUID,UUID,Date},UUID}
    _assert_import_cache_tenant!(cache, tenant_id)
    if cache.demand_by_key === nothing
        idx = Dict{Tuple{UUID,UUID,Date},UUID}()
        for row in values(store.demand_history)
            row[:tenant_id] == tenant_id && (idx[(row[:warehouse_id], row[:sku_id], row[:period_start])] = row[:id])
        end
        cache.demand_by_key = idx
    end
    return cache.demand_by_key::Dict{Tuple{UUID,UUID,Date},UUID}
end

function _lane_index!(store::MemoryTenantAdminStore, tenant_id::UUID, cache::ImportLookupCache)::Dict{Tuple{UUID,UUID},UUID}
    _assert_import_cache_tenant!(cache, tenant_id)
    if cache.lanes_by_key === nothing
        idx = Dict{Tuple{UUID,UUID},UUID}()
        for row in values(store.transfer_lanes)
            row[:tenant_id] == tenant_id && (idx[(row[:from_warehouse_id], row[:to_warehouse_id])] = row[:id])
        end
        cache.lanes_by_key = idx
    end
    return cache.lanes_by_key::Dict{Tuple{UUID,UUID},UUID}
end
