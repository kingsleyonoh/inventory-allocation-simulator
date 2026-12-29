function _validate_inventory_import_row(store::AbstractTenantAdminStore, tenant_id::UUID, rownum::Int, row::Dict{String,String}; cache::Union{Nothing,ImportLookupCache} = nothing)
    errors = NamedTuple[]
    warehouse = _cached_warehouse_by_code(store, tenant_id, get(row, "warehouse_code", ""), cache)
    sku = _cached_sku_by_code(store, tenant_id, get(row, "sku_code", ""), cache)
    warehouse === nothing && push!(errors, _row_error(rownum, "warehouse_code", "UNKNOWN_WAREHOUSE", "warehouse_code must match a tenant warehouse"))
    sku === nothing && push!(errors, _row_error(rownum, "sku_code", "UNKNOWN_SKU", "sku_code must match a tenant SKU"))
    on_hand = _parse_import_decimal(get(row, "on_hand_units", ""), "on_hand_units", rownum, errors)
    reserved = _parse_import_decimal(get(row, "reserved_units", "0"), "reserved_units", rownum, errors)
    inbound = _parse_import_decimal(get(row, "inbound_units", "0"), "inbound_units", rownum, errors)
    safety = _parse_import_decimal(get(row, "safety_stock_units", "0"), "safety_stock_units", rownum, errors)
    source = strip(get(row, "source", "csv"))
    if !(source in INVENTORY_SOURCES)
        push!(errors, _row_error(rownum, "source", "INVALID_SOURCE", "source must be manual, csv, api, or simulation"))
    end
    return errors, warehouse, sku, on_hand, reserved, inbound, safety, source
end

function _upsert_inventory_from_import!(store::MemoryTenantAdminStore, tenant_id::UUID, warehouse, sku, on_hand, reserved, inbound, safety, source; cache::Union{Nothing,ImportLookupCache} = nothing)::Nothing
    key = (warehouse[:id], sku[:id])
    existing_id = if cache !== nothing
        get(_inventory_index!(store, tenant_id, cache), key, nothing)
    else
        found = nothing
        for row in values(store.inventory_positions)
            if row[:tenant_id] == tenant_id && row[:warehouse_id] == warehouse[:id] && row[:sku_id] == sku[:id]
                found = row[:id]
                break
            end
        end
        found
    end
    id = existing_id === nothing ? uuid4() : existing_id
    store.inventory_positions[id] = Dict{Symbol,Any}(
        :id => id,
        :tenant_id => tenant_id,
        :warehouse_id => warehouse[:id],
        :sku_id => sku[:id],
        :on_hand_units => on_hand,
        :reserved_units => reserved,
        :inbound_units => inbound,
        :safety_stock_units => safety,
        :as_of => now(),
        :source => source,
    )
    cache !== nothing && (_inventory_index!(store, tenant_id, cache)[key] = id)
    return nothing
end

function _upsert_inventory_from_import!(store::SqlTenantAdminStore, tenant_id::UUID, warehouse, sku, on_hand, reserved, inbound, safety, source; cache::Union{Nothing,ImportLookupCache} = nothing)::Nothing
    if cache !== nothing
        _assert_import_cache_tenant!(cache, tenant_id)
        if haskey(warehouse, :code)
            wh_key = uppercase(strip(String(warehouse[:code])))
            cached_wh = get(cache.warehouses, wh_key, nothing)
            if cached_wh === nothing
                cache.warehouses[wh_key] = warehouse
            else
                warehouse = cached_wh
            end
        end
        if haskey(sku, :sku_code)
            sku_key = uppercase(strip(String(sku[:sku_code])))
            cached_sku = get(cache.skus, sku_key, nothing)
            if cached_sku === nothing
                cache.skus[sku_key] = sku
            else
                sku = cached_sku
            end
        end
    end
    LibPQ.execute(store.connection, """
        INSERT INTO inventory_positions (id, tenant_id, warehouse_id, sku_id, on_hand_units, reserved_units, inbound_units, safety_stock_units, as_of, source)
        VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, now(), \$9)
        ON CONFLICT (tenant_id, warehouse_id, sku_id) DO UPDATE SET
            on_hand_units = EXCLUDED.on_hand_units,
            reserved_units = EXCLUDED.reserved_units,
            inbound_units = EXCLUDED.inbound_units,
            safety_stock_units = EXCLUDED.safety_stock_units,
            as_of = EXCLUDED.as_of,
            source = EXCLUDED.source,
            updated_at = now()
    """, [string(uuid4()), string(tenant_id), string(warehouse[:id]), string(sku[:id]), on_hand, reserved, inbound, safety, source])
    return nothing
end
