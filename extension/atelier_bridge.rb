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

  class ScriptFailed < AgentError
    attr_reader :backtrace_lines
    def initialize(message, backtrace_lines)
      super(message)
      @backtrace_lines = backtrace_lines
    end
  end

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
      cutoff = offset + limit
      truncated = each_node(depth_limit, stop_when: -> { rows.length >= cutoff }) do |id, ent, _depth, shared, _def_name, transform|
        next if type_filter && ent.typename != type_filter
        next if tag_filter && tag_of(ent) != tag_filter
        rows << row_for(id, ent, shared, transform)
      end
      { 'rows' => rows[offset, limit] || [], 'truncated' => truncated }
    end

    def inspect_entity(id)
      found = nil
      truncated = each_node(0, stop_when: -> { !found.nil? }) do |nid, ent, _depth, shared, def_name, transform|
        found = [ent, shared, def_name, transform] if nid == id
      end
      unless found
        msg = "entity not found: #{id.inspect}"
        msg += ' (traversal truncated at guard)' if truncated
        raise AgentError, msg
      end
      ent, shared, def_name, transform = found
      {
        'id' => id,
        'type' => ent.typename,
        'name' => name_of(ent),
        'tag' => tag_of(ent),
        'material' => material_name(ent),
        'bounds_mm' => bounds_mm(ent.respond_to?(:bounds) ? ent.bounds : nil, transform),
        'shared' => shared,
        'definition_name' => own_definition_name(ent) || def_name,
        'children' => child_counts(ent),
        'attribute_dictionaries' => dictionaries_of(ent)
      }
    end

    # Counts entities visited recursively (instance-expanded), capped at the guard.
    def entity_count
      state = { count: 0 }
      count_walk(@model.entities, state)
      state[:count]
    end

    # Yields id path, entity, depth (1 = root), shared flag, enclosing definition
    # name and accumulated parent-frame transform. Returns true when the traversal
    # guard stopped the walk.
    def each_node(depth_limit = 0, stop_when: nil, &block)
      state = { visited: 0, truncated: false, stop_when: stop_when }
      walk(@model.entities, nil, 1, false, nil, [], depth_limit, state, nil, &block)
      state[:truncated]
    end

    private

    def count_walk(entities, state)
      return unless entities
      entities.each do |ent|
        return if state[:count] >= @max_entities
        state[:count] += 1
        next unless ent.respond_to?(:typename)
        if ent.typename == 'Group' && ent.respond_to?(:entities)
          count_walk(ent.entities, state)
        elsif ent.typename == 'ComponentInstance' && ent.respond_to?(:definition) && ent.definition
          count_walk(ent.definition.entities, state)
        end
      end
    end

    def walk(entities, prefix, depth, shared, def_name, active_defs, depth_limit, state, transform, &block)
      return unless entities
      entities.each do |ent|
        stop_when = state[:stop_when]
        return if stop_when && stop_when.call
        if state[:visited] >= @max_entities
          state[:truncated] = true
          return
        end
        state[:visited] += 1
        id = prefix ? "#{prefix}/#{ent.persistent_id}" : ent.persistent_id.to_s
        block.call(id, ent, depth, shared, def_name, transform)
        stop_when = state[:stop_when]
        return if stop_when && stop_when.call

        type = ent.typename
        next unless type == 'Group' || type == 'ComponentInstance'
        next if depth_limit > 0 && depth >= depth_limit
        child_transform = compose_transform(transform, transformation_of(ent))

        if type == 'ComponentInstance'
          definition = ent.respond_to?(:definition) ? ent.definition : nil
          next unless definition
          next if active_defs.include?(definition)
          walk(definition.entities, id, depth + 1, true, definition.name,
               active_defs + [definition], depth_limit, state, child_transform, &block)
        else
          walk(ent.entities, id, depth + 1, shared, def_name, active_defs, depth_limit, state, child_transform, &block)
        end
        return if state[:truncated]
      end
    end

    def transformation_of(ent)
      ent.respond_to?(:transformation) ? ent.transformation : nil
    end

    def compose_transform(parent, local)
      return parent if local.nil?
      return local if parent.nil?
      parent * local
    end

    def transform_point(transform, x, y, z)
      return [x, y, z] if transform.nil?
      if defined?(Geom::Point3d)
        p = Geom::Point3d.new(x, y, z).transform(transform)
        [p.x, p.y, p.z]
      elsif transform.respond_to?(:apply_point)
        transform.apply_point(x, y, z)
      else
        [x, y, z]
      end
    end

    def int_or(value, default)
      return default if value.nil?
      Integer(value)
    rescue ArgumentError, TypeError
      raise AgentError, "expected integer, got #{value.inspect}"
    end

    def row_for(id, ent, shared, transform = nil)
      {
        'id' => id,
        'type' => ent.typename,
        'name' => name_of(ent),
        'tag' => tag_of(ent),
        'bounds_mm' => bounds_mm(ent.respond_to?(:bounds) ? ent.bounds : nil, transform),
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

    def bounds_mm(bounds, transform = nil)
      unless bounds
        return { 'min' => [0.0, 0.0, 0.0], 'max' => [0.0, 0.0, 0.0], 'size' => [0.0, 0.0, 0.0] }
      end
      if transform
        xs = []
        ys = []
        zs = []
        [bounds.min.x, bounds.max.x].each do |x|
          [bounds.min.y, bounds.max.y].each do |y|
            [bounds.min.z, bounds.max.z].each do |z|
              px, py, pz = transform_point(transform, x, y, z)
              xs << px
              ys << py
              zs << pz
            end
          end
        end
        mn = [xs.min, ys.min, zs.min].map { |v| (v * 25.4).round(1) }
        mx = [xs.max, ys.max, zs.max].map { |v| (v * 25.4).round(1) }
      else
        mn = [bounds.min.x, bounds.min.y, bounds.min.z].map { |v| (v * 25.4).round(1) }
        mx = [bounds.max.x, bounds.max.y, bounds.max.z].map { |v| (v * 25.4).round(1) }
      end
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
      rescue ScriptFailed => e
        { 'id' => id, 'ok' => false, 'error' => e.message, 'backtrace' => e.backtrace_lines }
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
      when 'script.run'
        run_script(active_model, args)
      when 'model.save'
        save_model(active_model, args)
      when 'view.screenshot'
        screenshot(active_model, args)
      else
        raise AgentError, "unknown tool: #{tool.inspect}; valid tools: #{TOOLS.join(', ')}"
      end
    end

    def active_model
      model = @adapter.active_model
      raise NoActiveModelError, 'No active SketchUp model is open' unless model
      model
    end

    def reader
      ModelReader.new(active_model, max_entities: @max_entities)
    end

    def run_script(model, args)
      code = args['ruby']
      raise AgentError, 'missing "ruby" script' unless code.is_a?(String) && !code.strip.empty?
      label = args['label'].is_a?(String) && !args['label'].empty? ? args['label'] : 'Atelier'
      size_before = ModelReader.new(model, max_entities: @max_entities).entity_count
      model.start_operation(label, true)
      begin
        value = eval_script(model, code)
      rescue Exception => e
        model.abort_operation
        lines = (e.backtrace || []).first(5)
        raise ScriptFailed.new("#{e.class}: #{e.message}", lines)
      end
      model.commit_operation
      size_after = ModelReader.new(model, max_entities: @max_entities).entity_count
      { 'value' => value.inspect[0, 2000], 'entitiesDelta' => size_after - size_before }
    end

    def eval_script(model, code)
      eval(code, binding, '(atelier)', 1)
    end

    def save_model(model, args)
      path = args['path']
      current = model.path
      untitled = current.nil? || current.to_s.empty?
      if path.nil? || path.to_s.empty?
        raise AgentError, 'model is untitled; pass a "path" to save' if untitled
        raise AgentError, 'model.save returned false' unless model.save
        return { 'saved' => true, 'path' => current }
      end
      expanded = File.expand_path(path)
      if !untitled && expanded != File.expand_path(current)
        raise AgentError, "refusing to save: model already has path #{current}; save to that path or omit path"
      end
      ok = untitled ? model.save(path) : model.save
      raise AgentError, 'model.save returned false' unless ok
      { 'saved' => true, 'path' => path }
    end

    def screenshot(model, args)
      path = args['path']
      raise AgentError, 'missing "path" for screenshot' unless path.is_a?(String) && !path.empty?
      width = int_arg(args['width'], 1200, 'width')
      height = int_arg(args['height'], 800, 'height')
      expanded = File.expand_path(path)
      ok = model.active_view.write_image(
        filename: expanded, width: width, height: height, antialias: true, transparent: false
      )
      raise AgentError, 'view.write_image returned false' unless ok
      raise AgentError, "screenshot file was not written: #{expanded}" unless File.exist?(expanded)
      { 'path' => expanded, 'bytes' => File.size(expanded) }
    end

    def int_arg(value, default, name)
      return default if value.nil?
      Integer(value)
    rescue ArgumentError, TypeError
      raise AgentError, "invalid #{name}: #{value.inspect}"
    end
  end

  module_function

  # Write tmp next to target, unlink target if present (Windows rename), rename.
  def atomic_write(path, text)
    FileUtils.mkdir_p(File.dirname(path))
    tmp = "#{path}.#{Process.pid}.#{rand(16**6).to_s(16).rjust(6, '0')}.tmp"
    File.open(tmp, 'wb') { |f| f.write(text) }
    begin
      File.rename(tmp, path)
    rescue SystemCallError
      # Windows rename cannot replace an existing file.
      File.unlink(path) if File.exist?(path)
      File.rename(tmp, path)
    end
  end

  def read_json(path)
    return nil unless File.exist?(path)
    JSON.parse(File.read(path, encoding: 'UTF-8'))
  rescue StandardError
    nil
  end

  # Owns the inbox while its heartbeat is fresh; a second SketchUp instance stays passive.
  class Poller
    def initialize(home:, adapter:, handler: nil, pid: Process.pid,
                   now: -> { (Time.now.to_f * 1000).to_i }, poll_limit: 20, stale_ms: 3000)
      @home = home
      @adapter = adapter
      @handler = handler || Handler.new(adapter: adapter)
      @pid = pid
      @now = now
      @poll_limit = poll_limit
      @stale_ms = stale_ms
    end

    def tick!
      inbox = File.join(@home, 'inbox')
      outbox = File.join(@home, 'outbox')
      FileUtils.mkdir_p(inbox)
      FileUtils.mkdir_p(outbox)
      lock_path = File.join(@home, 'bridge.lock')
      status_path = File.join(@home, 'status.json')

      lock = AtelierBridge.read_json(lock_path)
      status = AtelierBridge.read_json(status_path)
      owned = lock.is_a?(Hash) && lock['pid'] == @pid
      now = @now.call
      stale = status.is_a?(Hash) && status['updatedAt'].is_a?(Numeric) &&
              now - status['updatedAt'] > @stale_ms
      invalid = !status.is_a?(Hash) || !status['updatedAt'].is_a?(Numeric)
      other_owner_lock = lock.is_a?(Hash) && lock['pid'] != @pid
      # A missing/unparseable status while another owner holds the lock is most
      # likely a heartbeat rename window; stay passive and re-check next tick.
      return :passive unless owned || stale || (invalid && !other_owner_lock)

      AtelierBridge.atomic_write(lock_path, JSON.generate({ 'pid' => @pid, 'startedAt' => now })) unless owned
      model = begin
        @adapter.active_model
      rescue StandardError
        nil
      end
      heartbeat = {
        'version' => VERSION,
        'pid' => @pid,
        'modelTitle' => model ? model.title : nil,
        'modelPath' => model ? model.path : nil,
        'updatedAt' => now
      }
      AtelierBridge.atomic_write(status_path, JSON.generate(heartbeat))

      Dir.glob(File.join(inbox, '*.json')).sort.first(@poll_limit).each do |file|
        process_file(file, outbox)
      end
      :active
    end

    private

    def process_file(file, outbox)
      base = File.basename(file, '.json')
      req = begin
        JSON.parse(File.read(file, encoding: 'UTF-8'))
      rescue StandardError => e
        respond(outbox, base, 'id' => base, 'ok' => false, 'error' => "malformed request JSON: #{e.message}")
        delete_file(file)
        return
      end

      unless req.is_a?(Hash)
        respond(outbox, base, 'id' => base, 'ok' => false, 'error' => 'request must be a JSON object')
        delete_file(file)
        return
      end

      id = req['id'].is_a?(String) && !req['id'].empty? ? req['id'] : base
      expires = req['expiresAt']
      if expires.is_a?(Numeric) && expires < @now.call
        respond(outbox, id, 'id' => id, 'ok' => false, 'error' => 'request expired before execution')
        delete_file(file)
        return
      end

      res = begin
        @handler.handle(req)
      rescue StandardError => e
        { 'id' => id, 'ok' => false, 'error' => "#{e.class}: #{e.message}" }
      end
      respond(outbox, id, res)
    rescue StandardError => e
      begin
        respond(outbox, base, 'id' => base, 'ok' => false, 'error' => "poller error: #{e.class}: #{e.message}")
      rescue StandardError
        nil
      end
    ensure
      delete_file(file)
    end

    def respond(outbox, id, envelope)
      safe = id.to_s.gsub(/[^A-Za-z0-9._-]/, '_')
      AtelierBridge.atomic_write(File.join(outbox, "#{safe}.json"), JSON.generate(envelope))
    end

    def delete_file(file)
      File.unlink(file) if File.exist?(file)
    rescue StandardError
      nil
    end
  end

  class SketchupAdapter
    def active_model
      model = Sketchup.active_model
      raise NoActiveModelError, 'No active SketchUp model is open' unless model
      model
    end

    def app_version
      Sketchup.version
    end
  end

  def start!(home: nil)
    @state_home = home || File.join(ENV['USERPROFILE'] || ENV['HOME'] || Dir.home, '.atelier-sketchup')
    @adapter = SketchupAdapter.new
    start_timer!
    register_menu!
  end

  def restart!
    @adapter = SketchupAdapter.new
    start_timer!
  end

  def start_timer!
    UI.stop_timer(@timer_id) if @timer_id && UI.respond_to?(:stop_timer)
    @poller = Poller.new(home: @state_home, adapter: @adapter)
    @timer_id = UI.start_timer(0.15, true) do
      begin
        @poller.tick!
      rescue StandardError => e
        warn "AtelierBridge: #{e.class}: #{e.message}"
      end
    end
  end

  def register_menu!
    return unless defined?(UI) && UI.respond_to?(:menu)
    sub = UI.menu('Extensions').add_submenu('Atelier Bridge')
    sub.add_item('Restart') do
      begin
        restart!
      rescue StandardError => e
        warn "AtelierBridge: #{e.class}: #{e.message}"
      end
    end
  end
end

AtelierBridge.start! if defined?(Sketchup)
