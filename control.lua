-- =============================================
-- Set up variables for tracking copied settings
-- =============================================

local _is_info_copied = false

local _recipe_prototype = nil

local _item_product_prototypes = nil
local _current_product_index = nil

local _quality_name = nil
local _item_flying_text_name = nil

-- Maybe don't need this field, if logic timing between pmls-paste and entity-settings-pasted doesn't matter.
-- >> Can paste onto inserters after later segment always maybe? I might've had to set it up this way because
-- ... the event doesn't fire properly for one of the two cases?
local _last_copied_from = nil

local _paste_variants_tracker = {}


local function clear_copied_info()
  _is_info_copied = false

  _recipe_prototype = nil

  _item_product_prototypes = nil
  _current_product_index = nil

  _quality_name = nil
  _item_flying_text_name = nil

  _last_copied_from = nil
  _paste_variants_tracker = {}
end

-- double underscore to mean "it would be wrong to access this elsewhere"
local __qualities_in_game = nil
local function get_qualities()
  if (__qualities_in_game == nil)
  then
    local quals = {}
    for qual_name, _ in pairs(prototypes.quality) do
      if (qual_name ~= "quality-unknown") then
        table.insert(quals, qual_name)
      end
    end
    __qualities_in_game = quals
  end
  return __qualities_in_game
end

-- ================================
-- Hardcoded Numbers Initialization
-- ================================

local _MAGIC_NUMBER_BUFFER_REQUEST_QUANTITY = 50000
local _MAGIC_NUMBER_STACK_LIMIT_PROGRESSION = {
  [1] = 2,
  [2] = 5,
  [5] = 10,
  [10] = 20,
  [20] = 40,
  [40] = 1 -- allow for looping back around, so fixing a mistake is easy
}

local _LOADER_ENTITY_TYPES = {
  ["loader"] = true,
  ["loader-1x1"] = true,
  ["loader-1x2"] = true
}

-- =================
-- Utility Functions
-- =================

local function create_flying_text(event, text_string, display_position)
  game.players[event.player_index].create_local_flying_text({ text = text_string, position = display_position })
end

local function standardize_vector(vector)
  return ((vector.x and vector.y) and vector) or { x = vector[1], y = vector[2] }
end

local function rotate_vector_from_north(vector, direction)
  if (direction == defines.direction.north)
  then
    return { x = vector.x, y = vector.y }
  end
  if (direction == defines.direction.south)
  then
    return { x = vector.x, y = 0 - vector.y }
  end
  if (direction == defines.direction.east)
  then
    return { x = 0 - vector.y, y = vector.x }
  end
  if (direction == defines.direction.west)
  then
    return { x = vector.y, y = vector.x }
  end

  return nil
end


local function connect_neighbor_if_unconnected(entity_connect_from, entity_connect_to)
  local green_connection = entity_connect_from.get_wire_connector(defines.wire_connector_id.circuit_green)
  local red_connection = entity_connect_from.get_wire_connector(defines.wire_connector_id.circuit_red)

  if (not red_connection and not green_connection)
  then
    -- Handles the only "failure" of this function: No current connection AND no connection can be made.
    if (not entity_connect_to) then return false end

    -- We only auto-connect to containers.
    if (
          entity_connect_to.prototype.type ~= "container"
          and entity_connect_to.prototype.type ~= "logistic-container"
        )
    then
      return false
    end

    local green_connection_point = entity_connect_from.get_wire_connector(defines.wire_connector_id.circuit_green, true)
    green_connection_point.connect_to(entity_connect_to.get_wire_connector(defines.wire_connector_id.circuit_green, true))
  end

  return true
end


local function set_enable_condition(event, entity, circuit_condition_comparator)
  -- https://lua-api.factorio.com/latest/classes/LuaGenericOnOffControlBehavior.html
  local circuit_settings = entity.get_or_create_control_behavior()
  local enable_condition = circuit_settings.circuit_condition

  local current_product_proto = _item_product_prototypes[_current_product_index]

  local stacks_to_limit = 1
  if (enable_condition and enable_condition.first_signal)
  then
    local name_matches = (enable_condition.first_signal.name == current_product_proto.name)
    local qual_matches = (enable_condition.first_signal.quality == nil or enable_condition.first_signal.quality == _quality_name)

    if (name_matches and qual_matches)
    then
      local current_stacks = math.floor(enable_condition.constant / current_product_proto.stack_size)
      stacks_to_limit = _MAGIC_NUMBER_STACK_LIMIT_PROGRESSION[current_stacks] or 1
    end
  end
  local circuit_limit_value = stacks_to_limit * current_product_proto.stack_size

  -- Set the value
  circuit_settings.circuit_enable_disable = true
  circuit_settings.circuit_condition = {
    first_signal = { type = "item", name = current_product_proto.name, quality = _quality_name },
    comparator = circuit_condition_comparator,
    constant = circuit_limit_value
  }

  local floating_text = _item_flying_text_name .. " " .. circuit_condition_comparator .. " " .. circuit_limit_value
  create_flying_text(event, floating_text, entity.position)
end

local function format_flying_text_item_name(item_name, quality_name)
  local quality_name_part = quality_name and (",quality=" .. quality_name) or ""
  return "[item=" .. item_name .. quality_name_part .. "]"
end

local function recipe_has_ingredients(recipe_prototype)
  local ingredients = recipe_prototype.ingredients
  if (ingredients == nil) then return false end
  return #ingredients > 0
end

local function clear_logi_point_sections(logi_point)
  for i = logi_point.sections_count, 1, -1 do
    logi_point.remove_section(i)
  end
end

local function goto_next_paste_variant_number(paste_type_name, max_variants)
  if (not _paste_variants_tracker[paste_type_name])
  then
    _paste_variants_tracker[paste_type_name] = 0
  end

  local next_variant_index = _paste_variants_tracker[paste_type_name] + 1
  next_variant_index = (next_variant_index > max_variants) and 1 or next_variant_index
  _paste_variants_tracker[paste_type_name] = next_variant_index
  return next_variant_index
end

-- signal_details is an array of { name="", type="<item/fluid>" }. Optionally include "amount" as field for each object.
local function set_logi_point_section_signals(signal_details, section, quality_to_set, override_amount)
  local index = 1
  for _, ingred in ipairs(signal_details) do
    section.set_slot(index, {
      min = override_amount or ingred.amount or 1,
      value = { type = ingred.type, name = ingred.name, quality = quality_to_set }
    })
    index = index + 1
  end
end

-- Logistic points were beautifully set up in 2.0, applies ...
-- ... to combinators and logistic chests both!
local function set_logistic_point_values(logi_point, ingreds_or_products, optional_params)
  optional_params = optional_params or {}
  local quals = optional_params.qualities or { _quality_name }
  local mult = optional_params.multiplier or 1
  local override_amount = optional_params.override_amount

  for _, qual_name in ipairs(quals) do
    local qual_section = logi_point.add_section()
    set_logi_point_section_signals(ingreds_or_products, qual_section, qual_name, override_amount)
    qual_section.multiplier = mult
  end
end


-- ===============
-- Main Logic Here
-- ===============

local function entity_with_recipe_copy_logic(entity, event)
  local copied_recipe_prototype = nil
  local copied_quality_name = nil
  

  -- ===========================
  -- Step 1: Acquire recipe info
  -- ===========================

  -- Start off by trying to get current recipe, most likely to apply.
  -- https://lua-api.factorio.com/stable/classes/LuaEntity.html#get_recipe
  -- Returns "LuaRecipe, LuaQualityPrototype"
  local recipe, quality = entity.get_recipe()
  if (recipe)
  then
    copied_recipe_prototype = recipe.prototype
    copied_quality_name = quality.name
  else
    -- Mainly guards against assemblers which do not have a recipe set.
    -- >> Trying to access "previous_recipe" there will throw error.
    if (entity.type ~= "furnace")
    then
      clear_copied_info()
      return false
    end

    -- Furnaces which finish active crafts store that finished recipe as "previous"...
    -- ... and DON'T have a valid "current" recipe to use.
    -- https://lua-api.factorio.com/stable/classes/LuaEntity.html#previous_recipe
    -- Returns "LuaRecipePrototype, LuaQualityPrototype"
    -- ... (actually returns a pair of union types that resolve to the above, validated through debugging)
    local recipeID_qualID_pair = entity.previous_recipe

    if (recipeID_qualID_pair)
    then
      copied_recipe_prototype = recipeID_qualID_pair.name
      copied_quality_name = recipeID_qualID_pair.quality.name
    else
      -- Couldn't find any usable copy data from this entity.
      clear_copied_info()
      return false
    end
  end


  -- ========================================================
  -- Step 2: Analyze & deduce further information from recipe
  -- ========================================================

  -- Now record the information of the recipe
  local item_products = {}
  for _, product in ipairs(copied_recipe_prototype.products) do
    if (product.type == "item")
    then
      table.insert(item_products, prototypes.item[product.name])
    end
  end

  -- A recipe with no item outputs is not relevant for the...
  -- ... features which this mod provides.
  if (#item_products == 0) then return false end

  -- when re-copying from machine, rotate to next product
  if (_is_info_copied and (copied_recipe_prototype.name == _recipe_prototype.name) and (copied_quality_name == _quality_name))
  then
    -- fmod here is essentially the modulo operator
    -- https://stackoverflow.com/questions/9695697/lua-replacement-for-the-operator
    _current_product_index = math.fmod(_current_product_index, #_item_product_prototypes) + 1
    _item_flying_text_name = format_flying_text_item_name(_item_product_prototypes[_current_product_index].name,
      _quality_name)
    _paste_variants_tracker = {}
    return true
  end


  -- =====================================================
  -- Step 3: Record accumulated information for mod to use
  -- =====================================================

  _is_info_copied = true

  _recipe_prototype = copied_recipe_prototype

  _item_product_prototypes = item_products
  _current_product_index = 1

  _quality_name = copied_quality_name
  _item_flying_text_name = format_flying_text_item_name(_item_product_prototypes[_current_product_index].name, _quality_name)

  _last_copied_from = entity.type
  _paste_variants_tracker = {}

  return true
end



local function inserter_paste_logic(event, inserter)
  -- Defined as nested functions to keep things organized
  local function inserter_get_real_target_positions(inserter_entity)
    -- Inserter pickup/drop vectors need a translation
    -- ... based on the entity's rotation.
    local pickup = standardize_vector(inserter_entity.prototype.inserter_pickup_position)
    local dropoff = standardize_vector(inserter_entity.prototype.inserter_drop_position)

    local ret_pickup = rotate_vector_from_north(pickup, inserter_entity.direction)
    local ret_dropoff = rotate_vector_from_north(dropoff, inserter_entity.direction)

    -- These should only be nil if the inserter has diagonal rotation
    if (not ret_pickup or not ret_dropoff) then return nil end

    local inserter_position = standardize_vector(inserter_entity.position)
    local ret = {
      pickup = {
        inserter_position.x + ret_pickup.x,
        inserter_position.y + ret_pickup.y
      },
      drop = {
        inserter_position.x + ret_dropoff.x,
        inserter_position.y + ret_dropoff.y
      }
    }

    return ret
  end
  local function inserter_get_container(surface, position)
    local at_pickup = surface.find_entities_filtered {
      position = position,
      type = { "container", "logistic-container" }
    }
    return (#at_pickup > 0 and at_pickup[1]) or nil
  end


  -- Clear filters from inserter because it is annoying when dealing with quality
  local num_filters = inserter.filter_slot_count
  if (num_filters and num_filters > 0)
  then
    -- Would be good to have as a mod option. Maybe cycle through potential quality outputs...
    -- ... in a similar way to how I cycle on combinators?

    -- Clear filters on the inserter
    for i = 1, num_filters, 1 do
      inserter.set_filter(i, nil)
    end

    inserter.inserter_filter_mode = "whitelist"
    inserter.use_filters = false
  end

  -- Check #1 - Can I work with this inserter?
  local pickup_drop_positions = inserter_get_real_target_positions(inserter)
  if (not pickup_drop_positions) then return end

  local container_at_pickup = inserter_get_container(inserter.surface, pickup_drop_positions.pickup)
  local container_at_dropoff = inserter_get_container(inserter.surface, pickup_drop_positions.drop)

  local container_to_connect = container_at_pickup or container_at_dropoff
  local circuit_condition_comparator = container_at_pickup and ">" or "<"

  if (not connect_neighbor_if_unconnected(inserter, container_to_connect))
  then
    return
  end

  -- Set the circuit condition
  set_enable_condition(event, inserter, circuit_condition_comparator)
end



local function transport_belt_paste_logic(event, belt)
  -- Defining helper as a nested function to try and keep things organized
  local function belt_get_container(neighbors)
    if (#neighbors == 0) then return nil end

    local loader = nil
    for _, neighbor in ipairs(neighbors) do
      if (_LOADER_ENTITY_TYPES[neighbor.type])
      then
        loader = neighbor
      end
    end

    if (not loader) then return nil end
    return loader.loader_container
  end

  local belt_neighbors = belt.belt_neighbours

  -- TEST belt with no neighbors, or just input/just output
  -- TEST belt with underground in/output (should be fine)

  local output_container_entity = belt_get_container(belt_neighbors["outputs"])
  local input_container_entity = belt_get_container(belt_neighbors["inputs"])

  local container_to_connect = input_container_entity or output_container_entity
  local circuit_condition_comparator = input_container_entity and ">" or "<"

  if (not connect_neighbor_if_unconnected(belt, container_to_connect))
  then
    return
  end


  -- Set the circuit condition
  -- Determine # of stacks for inserter limit
  -- https://lua-api.factorio.com/latest/classes/LuaTransportBeltControlBehavior.html

  set_enable_condition(event, belt, circuit_condition_comparator)
end



-- Setting combinator outputs as ingredients of the recipe
local function combinator_paste_logic(event, combinator)
  if (not _is_info_copied) then return end

  -- Identify next pasting behavior to use
  local max_combinator_paste_variants = 3
  local next_value_set = goto_next_paste_variant_number("combinator", max_combinator_paste_variants)

  -- Set up params for generalized logi point
  local ingredients = (recipe_has_ingredients(_recipe_prototype) and _recipe_prototype.ingredients) or {}
  local inputs_outputs_to_use = {
    [1] = ingredients,
    [2] = ingredients,
    [3] = _recipe_prototype.products
  }
  local params = {}
  if (next_value_set > 1)
  then
    params.qualities = get_qualities()
    params.override_amount = game.players[event.player_index].mod_settings["PasteMoreLogisticSettings-combinator-mult-for-stack-inserters"].value * -1
  end

  -- https://lua-api.factorio.com/stable/classes/LuaConstantCombinatorControlBehavior.html
  local combinator_control_behavior = combinator.get_control_behavior()
  clear_logi_point_sections(combinator_control_behavior)
  set_logistic_point_values(combinator_control_behavior, inputs_outputs_to_use[next_value_set], params)

  -- Text feedback
  local variant_text = "(" .. next_value_set .. "/" .. max_combinator_paste_variants .. ")"
  local text = "[item=constant-combinator]" .. "[virtual-signal=signal-green]" .. variant_text
  create_flying_text(event, text, combinator.position)
end



local function buffer_chest_paste_logic(event, chest)
  if (not _is_info_copied) then return end

  -- Clear blocked slots
  local chest_inventory = chest.get_inventory(defines.inventory.chest)
  chest_inventory.set_bar()

  -- Check for which paste type to do. Also clears existing requests
  local max_buffer_paste_variants = 2
  local next_value_set = goto_next_paste_variant_number("buffer", max_buffer_paste_variants)

  -- Set up params for generalized logi point
  local item_set = { { name = _item_product_prototypes[_current_product_index].name, type = "item" } }
  local params = {
    override_amount = _MAGIC_NUMBER_BUFFER_REQUEST_QUANTITY
  }
  if (next_value_set > 1)
  then
    params.qualities = get_qualities()
  end

  -- Set logistic point values
  local buffer_logistic_point = chest.get_requester_point()
  clear_logi_point_sections(buffer_logistic_point)
  set_logistic_point_values(buffer_logistic_point, item_set, params)

  -- Text for feedback
  local variant_text = "(" .. next_value_set .. "/" .. max_buffer_paste_variants .. ")"
  local qual_text_tag = (
    params.qualities and "[virtual-signal=signal-any-quality]"
    or ("[quality=" .. _quality_name .. "]")
  )
  local item_text_tag = format_flying_text_item_name(_item_product_prototypes[_current_product_index].name)
  local floating_text = "[item=buffer-chest]" .. item_text_tag .. qual_text_tag .. " 50k " .. variant_text
  create_flying_text(event, floating_text, chest.position)
end


-- =================
-- Event Definitions
-- =================

local _VALID_PMLS_COPY_TARGETS = {
  ["assembling-machine"] = entity_with_recipe_copy_logic,
  ["furnace"] = entity_with_recipe_copy_logic


  -- After playing around with it, I've found that copying
  -- ... from containers interferes with the expected NORMAL
  -- ... copy-paste settings capability of containers.
  -- >> Best to keep this mod focused on transferring settings
  -- ... between entities you normally CAN'T transfer.
  -- ["container"] = container_copy_logic,
  -- ["logistic-container"] = container_copy_logic
}


script.on_event("pmls-copy", function(event)
  -- Trying to access a nil entity later throws error, therefore...
  -- ... we have to check for that and potentially clear data here
  -- >> Also, we don't need a "failed" message when player is clicking...
  -- ... empty space, they obv aren't trying to copy anything there
  local entity = game.players[event.player_index].selected
  if (not entity) 
  then
    clear_copied_info()
    return
  end

  local settings_copy_function = _VALID_PMLS_COPY_TARGETS[entity.prototype.type]
  if (not settings_copy_function) 
  then
    -- Trying to copy from something that can't be copied should also clear the data...
    -- ... so as to not interfere with other copying
    clear_copied_info()
    return
  end

  local feedback_text = nil
  local settings_copy_was_successful = settings_copy_function(entity, event)
  if (settings_copy_was_successful)
  then
    local variant_text = "(" .. _current_product_index .. "/" .. #_item_product_prototypes .. ")"
    feedback_text = _item_flying_text_name .. "[virtual-signal=signal-green]" .. variant_text
  else
    feedback_text = "[virtual-signal=signal-red]"
    clear_copied_info()
  end

  -- Give player feedback on their copy attempt
  create_flying_text(event, feedback_text, entity.position)
end)


script.on_event("pmls-paste", function(event)
  if (not _is_info_copied or _current_product_index == nil) then return end

  local entity = game.players[event.player_index].selected
  if (not entity) then return end

  if (_last_copied_from == "furnace") then
    if (entity.prototype.type == "inserter")
    then
      inserter_paste_logic(event, entity)
      return
    end

    -- https://lua-api.factorio.com/latest/classes/LuaEntityPrototype.html#logistic_mode
    local logistic_mode = entity.prototype.logistic_mode
    if (logistic_mode and (logistic_mode == "buffer"))
    then
      buffer_chest_paste_logic(event, entity)
      return
    end
  end

  if (entity.prototype.type == "constant-combinator")
  then
    combinator_paste_logic(event, entity)
    return
  end

  if (entity.prototype.type == "transport-belt")
  then
    transport_belt_paste_logic(event, entity)
    return
  end

  -- https://lua-api.factorio.com/latest/classes/LuaEntityPrototype.html#logistic_mode
  local logistic_mode = entity.prototype.logistic_mode
  if (logistic_mode and (logistic_mode == "storage"))
  then
    entity["storage_filter"] = { name = _item_product_prototypes[_current_product_index].name, quality = _quality_name }

    -- This function is what clears locked slots
    -- https://lua-api.factorio.com/latest/classes/LuaInventory.html#set_bar
    local chest_inventory = entity.get_inventory(defines.inventory.chest)
    chest_inventory.set_bar()

    local text = "[item=storage-chest]" .. _item_flying_text_name
    create_flying_text(event, text, entity.position)
  end
end)


-- https://lua-api.factorio.com/latest/events.html#on_entity_settings_pasted
script.on_event(defines.events.on_entity_settings_pasted, function(event)
  if (not _is_info_copied) then return end


  local entity = game.players[event.player_index].selected
  if (not entity) then return end


  -- last_copied_from check to avoid doing work twice
  if (_last_copied_from ~= "furnace")
  then
    -- This has to be done here rather than in pmls-paste, otherwise...
    -- ... vanilla behavior of inserter filters overwrite the mod's action
    if (entity.prototype.type == "inserter")
    then
      inserter_paste_logic(event, entity)
      return
    end


    -- https://lua-api.factorio.com/latest/classes/LuaEntityPrototype.html#logistic_mode
    local logistic_mode = entity.prototype.logistic_mode
    if (logistic_mode and (logistic_mode == "buffer"))
    then
      buffer_chest_paste_logic(event, entity)
      return
    end
  end
end)
