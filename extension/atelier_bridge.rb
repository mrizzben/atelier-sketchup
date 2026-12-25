# Atelier Bridge — SketchUp file-drop bridge extension.
# Loads cleanly outside SketchUp so the handler can be unit tested with stubs.
require 'json'
require 'fileutils'
require 'tmpdir'

module AtelierBridge
  VERSION = '1.0.0'
  TOOLS = %w[
    model.summary
    entities.list
    entity.inspect
    script.run
    view.screenshot
    model.save
  ].freeze

  class AgentError < StandardError; end
  class NoActiveModelError < AgentError; end

  # Reads a SketchUp-model-like object (or stub) without touching the live model.
  class ModelReader
    def initialize(model, max_entities: 50_000)
      @model = model
      @max_entities = max_entities
    end

    def summary
      counts = { 'entities' => 0, 'faces' => 0, 'edges' => 0, 'groups' => 0, 'instances' => 0 }
      truncated = each_node(0) do |_id, ent|
        counts['entities'] += 1
        case ent.typename
        when 'Face' then counts['faces'] += 1
        when 'Edge' then counts['edges'] += 1
        when 'Group' then counts['groups'] += 1
        when 'ComponentInstance' then counts['instances'] += 1
        end
      end
      counts.merge(
        'tags' => @model.layers.length,
        'materials' => @model.materials.length,
        'pages' => @model.pages.length,
        'selection' => @model.selection.length,
        'bounds_mm' => bounds_mm(@model.bounds),
        'title' => @model.title,
        'path' => @model.path,
        'truncated' => truncated
      )
    end

    def list(filters = {})
      filters ||= {}
      type_filter = filters['type']
      tag_filter = filters['tag']
      depth_limit = int_or(filters['depth'], 1)
      offset = [int_or(filters['offset'], 0), 0].max
      limit = [[int_or(filters['limit'], 50), 0].max, 500].min

      rows = []
      truncated = each_node(depth_limit) do |id, ent, _depth, shared, _def_name|
        next if type_filter && ent.typename != type_filter
        next if tag_filter && tag_of(ent) != tag_filter
        rows << row_for(id, ent, shared)
      end
      { 'rows' => rows[offset, limit] || [], 'total' => rows.length, 'truncated' => truncated }
    end

    def inspect_entity(id)
      found = nil
      truncated = each_node(0) do |nid, ent, _depth, shared, def_name|
        found = [ent, shared, def_name] if nid == id
      end
      unless found
        msg = "entity not found: #{id.inspect}"
        msg += ' (traversal truncated at guard)' if truncated
        raise AgentError, msg
      end
      ent, shared, def_name = found
      {
        'id' => id,
        'type' => ent.typename,
        'name' => name_of(ent),
        'tag' => tag_of(ent),
        'material' => material_name(ent),
        'bounds_mm' => bounds_mm(ent.respond_to?(:bounds) ? ent.bounds : nil),
        'shared' => shared,
        'definition_name' => own_definition_name(ent) || def_name,
        'children' => child_counts(ent),
        'attribute_dictionaries' => dictionaries_of(ent)
      }
    end

    # Yields id path, entity, depth (1 = root), shared flag and enclosing definition name.
    # Returns true when the traversal guard stopped the walk.
    def each_node(depth_limit = 0, &block)
      state = { visited: 0, truncated: false }
      walk(@model.entities, nil, 1, false, nil, [], depth_limit, state, &block)
      state[:truncated]
    end

    private

    def walk(entities, prefix, depth, shared, def_name, active_defs, depth_limit, state, &block)
      return unless entities
      entities.each do |ent|
        if state[:visited] >= @max_entities
          state[:truncated] = true
          return
        end
        state[:visited] += 1
        id = prefix ? "#{prefix}/#{ent.persistent_id}" : ent.persistent_id.to_s
        block.call(id, ent, depth, shared, def_name)

        type = ent.typename
        next unless type == 'Group' || type == 'ComponentInstance'
        next if depth_limit > 0 && depth >= depth_limit

        if type == 'ComponentInstance'
          definition = ent.respond_to?(:definition) ? ent.definition : nil
          next unless definition
          next if active_defs.include?(definition)
          walk(definition.entities, id, depth + 1, true, definition.name,
               active_defs + [definition], depth_limit, state, &block)
        else
          walk(ent.entities, id, depth + 1, shared, def_name, active_defs, depth_limit, state, &block)
        end
        return if state[:truncated]
      end
    end

    def int_or(value, default)
      return default if value.nil?
      Integer(value)
    rescue ArgumentError, TypeError
      raise AgentError, "expected integer, got #{value.inspect}"
    end

    def row_for(id, ent, shared)
      {
        'id' => id,
        'type' => ent.typename,
        'name' => name_of(ent),
        'tag' => tag_of(ent),
        'bounds_mm' => bounds_mm(ent.respond_to?(:bounds) ? ent.bounds : nil),
        'shared' => shared
      }
    end

    def name_of(ent)
      ent.respond_to?(:name) ? ent.name : nil
    end

    def tag_of(ent)
      ent.respond_to?(:layer) && ent.layer ? ent.layer.name : nil
    end

    def material_name(ent)
      ent.respond_to?(:material) && ent.material ? ent.material.name : nil
    end

    def own_definition_name(ent)
      return nil unless ent.respond_to?(:definition)
      ent.definition && ent.definition.respond_to?(:name) ? ent.definition.name : nil
    end

    def child_entities(ent)
      if ent.typename == 'ComponentInstance' && ent.respond_to?(:definition) && ent.definition
        ent.definition.entities
      elsif ent.respond_to?(:entities)
        ent.entities
      end
    end

    def child_counts(ent)
      counts = { 'entities' => 0, 'faces' => 0, 'edges' => 0, 'groups' => 0, 'instances' => 0 }
      children = child_entities(ent) || []
      children.each do |child|
        counts['entities'] += 1
        case child.typename
        when 'Face' then counts['faces'] += 1
        when 'Edge' then counts['edges'] += 1
        when 'Group' then counts['groups'] += 1
        when 'ComponentInstance' then counts['instances'] += 1
        end
      end
      counts
    end

    def dictionaries_of(ent)
      list = ent.respond_to?(:attribute_dictionaries) ? ent.attribute_dictionaries : nil
      return {} unless list
      out = {}
      list.each do |dict|
        break if out.size >= 10
        pairs = {}
        dict.each_pair { |k, v| pairs[k.to_s] = v.to_s[0, 1000] }
        out[dict.name.to_s] = pairs
      end
      out
    end

    def bounds_mm(bounds)
      unless bounds
        return { 'min' => [0.0, 0.0, 0.0], 'max' => [0.0, 0.0, 0.0], 'size' => [0.0, 0.0, 0.0] }
      end
      mn = [bounds.min.x, bounds.min.y, bounds.min.z].map { |v| (v * 25.4).round(1) }
      mx = [bounds.max.x, bounds.max.y, bounds.max.z].map { |v| (v * 25.4).round(1) }
      size = mx.zip(mn).map { |a, b| (a - b).round(1) }
      { 'min' => mn, 'max' => mx, 'size' => size }
    end
  end

  class Handler
    def initialize(adapter:, max_entities: 50_000)
      @adapter = adapter
      @max_entities = max_entities
    end

    def handle(request)
      id = request.is_a?(Hash) ? request['id'] : nil
      begin
        tool = request.is_a?(Hash) ? request['tool'] : nil
        args = request.is_a?(Hash) && !request['args'].nil? ? request['args'] : {}
        raise AgentError, 'args must be an object' unless args.is_a?(Hash)
        result = dispatch(tool, args)
        { 'id' => id, 'ok' => true, 'result' => result }
      rescue AgentError => e
        { 'id' => id, 'ok' => false, 'error' => e.message }
      rescue => e
        { 'id' => id, 'ok' => false, 'error' => "#{e.class}: #{e.message}" }
      end
    end

    private

    def dispatch(tool, args)
      case tool
      when 'model.summary'
        reader.summary.merge('sketchup_version' => @adapter.app_version)
      when 'entities.list'
        reader.list(args)
      when 'entity.inspect'
        reader.inspect_entity(args['id'])
      else
        raise AgentError, "unknown tool: #{tool.inspect}; valid tools: #{TOOLS.join(', ')}"
      end
    end

    def reader
      model = @adapter.active_model
      raise NoActiveModelError, 'No active SketchUp model is open' unless model
      ModelReader.new(model, max_entities: @max_entities)
    end
  end
end
