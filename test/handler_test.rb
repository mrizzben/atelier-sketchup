# Plain Ruby test script (no gems required).
require 'json'
require 'fileutils'
require 'tmpdir'

$LOAD_PATH.unshift(File.expand_path('../extension', __dir__))
require 'atelier_bridge'

$failures = []
$count = 0

def check(name)
  $count += 1
  yield
  puts "ok - #{name}"
rescue => e
  $failures << [name, e]
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(6).map { |l| "    #{l}" }.join("\n")
end

StubVec = Struct.new(:x, :y, :z)
StubBounds = Struct.new(:min, :max)
StubLayer = Struct.new(:name)

class StubMaterial
  attr_reader :name
  def initialize(name); @name = name; end
end

class StubDict
  attr_reader :name
  def initialize(name, pairs); @name = name; @pairs = pairs; end
  def each_pair(&b); @pairs.each(&b); end
end

class StubDefinition
  attr_reader :name, :entities
  def initialize(name, entities); @name = name; @entities = entities; end
end

class StubTranslation
  attr_reader :dx, :dy, :dz
  def initialize(dx, dy, dz); @dx = dx; @dy = dy; @dz = dz; end
  def *(other)
    raise 'unsupported transform' unless other.is_a?(StubTranslation)
    StubTranslation.new(@dx + other.dx, @dy + other.dy, @dz + other.dz)
  end
  def apply_point(x, y, z); [x + @dx, y + @dy, z + @dz]; end
end

class StubEntity
  attr_accessor :typename, :persistent_id, :bounds, :layer, :material, :name,
                :definition, :entities, :attribute_dictionaries, :transformation

  def initialize(typename:, persistent_id: 0, bounds: nil, layer: nil, material: nil,
                 name: nil, definition: nil, entities: nil, attribute_dictionaries: nil,
                 transformation: nil)
    @typename = typename
    @persistent_id = persistent_id
    @bounds = bounds
    @layer = layer
    @material = material
    @name = name
    @definition = definition
    @entities = entities
    @attribute_dictionaries = attribute_dictionaries
    @transformation = transformation
  end
end

class StubView
  attr_reader :calls
  attr_accessor :result

  def initialize(result = true)
    @result = result
    @calls = []
  end

  def write_image(**opts)
    @calls << opts
    if @result
      FileUtils.mkdir_p(File.dirname(opts[:filename]))
      File.binwrite(opts[:filename], 'PNGDATA' * 10)
    end
    @result
  end
end

class StubModel
  attr_accessor :entities, :title, :path, :layers, :materials, :pages, :selection, :bounds,
                :active_view, :operation_log, :operation_labels, :save_calls, :saved_to, :save_result

  def initialize(entities:, title: 'Kitchen', path: nil, layers: [], materials: [],
                 pages: [], selection: [], bounds: nil, active_view: StubView.new)
    @entities = entities
    @title = title
    @path = path
    @layers = layers
    @materials = materials
    @pages = pages
    @selection = selection
    @bounds = bounds
    @active_view = active_view
    @operation_log = []
    @operation_labels = []
    @save_calls = []
    @saved_to = nil
    @save_result = true
  end

  def start_operation(label = nil, _flag = nil)
    @operation_log << :start_operation
    @operation_labels << label
    true
  end

  def commit_operation
    @operation_log << :commit_operation
    true
  end

  def abort_operation
    @operation_log << :abort_operation
    true
  end

  def save(path = nil)
    @save_calls << path
    return false unless @save_result
    @saved_to = path || @path
    @path = path if path
    true
  end
end

class StubAdapter
  attr_reader :model
  def initialize(model); @model = model; end
  def active_model; @model; end
  def app_version; '24.0.594'; end
end

def bounds_in(min, max)
  StubBounds.new(StubVec.new(*min), StubVec.new(*max))
end

ZERO = bounds_in([0, 0, 0], [0, 0, 0])

def build_fixture(model_overrides = {})
  door_def_face = StubEntity.new(typename: 'Face', persistent_id: 201, bounds: ZERO, layer: StubLayer.new('A-Wall'))
  door_def = StubDefinition.new('DoorDef', [door_def_face])

  wall_child = StubEntity.new(typename: 'Face', persistent_id: 103, bounds: ZERO)
  dicts = (1..11).map { |i| StubDict.new("Dict#{i}", { 'note' => 'v' * 2000 }) }
  group = StubEntity.new(
    typename: 'Group', persistent_id: 10, name: 'Wall',
    layer: StubLayer.new('A-Wall'), material: StubMaterial.new('Wood'),
    bounds: bounds_in([0, 0, 0], [50, 50, 10]),
    entities: [wall_child], attribute_dictionaries: dicts
  )
  face1 = StubEntity.new(typename: 'Face', persistent_id: 1, bounds: ZERO)
  face2 = StubEntity.new(typename: 'Face', persistent_id: 2, bounds: ZERO)
  door11 = StubEntity.new(typename: 'ComponentInstance', persistent_id: 11, name: 'Door',
                          definition: door_def, bounds: ZERO)
  door12 = StubEntity.new(typename: 'ComponentInstance', persistent_id: 12, name: 'Door',
                          definition: door_def, bounds: ZERO)

  model = StubModel.new(
    entities: [face1, face2, group, door11, door12],
    title: '厨房', path: 'C:\\Users\\José\\plan.skp',
    layers: [StubLayer.new('A-Wall'), StubLayer.new('厨房')],
    materials: [StubMaterial.new('Wood'), StubMaterial.new('Glass')],
    pages: [Object.new],
    selection: [face1],
    bounds: bounds_in([0, 0, 0], [100, 100, 10])
  )
  model_overrides.each { |k, v| model.send("#{k}=", v) }
  model
end

def handle(model, tool, args = {}, max_entities: 50_000, id: 'req-1')
  adapter = model.nil? ? StubAdapter.new(nil) : StubAdapter.new(model)
  handler = AtelierBridge::Handler.new(adapter: adapter, max_entities: max_entities)
  handler.handle({ 'id' => id, 'tool' => tool, 'args' => args })
end

# --- Task 2: read tools ---

check('unknown tool returns ok:false') do
  res = handle(build_fixture, 'nope', {})
  raise unless res['id'] == 'req-1' && res['ok'] == false && res['error'].include?('unknown tool')
end

check('no active model returns ok:false mentioning SketchUp') do
  adapter = Object.new
  def adapter.active_model; raise AtelierBridge::NoActiveModelError, 'No active SketchUp model is open'; end
  def adapter.app_version; '24.0'; end
  res = AtelierBridge::Handler.new(adapter: adapter).handle({ 'id' => 'x', 'tool' => 'model.summary', 'args' => {} })
  raise unless res['ok'] == false && res['error'] =~ /SketchUp model/i
end

check('model.summary counts, bounds, utf-8 round trip') do
  res = handle(build_fixture, 'model.summary')
  raise "not ok: #{res.inspect}" unless res['ok']
  r = res['result']
  expected = { 'entities' => 8, 'faces' => 5, 'edges' => 0, 'groups' => 1, 'instances' => 2,
               'tags' => 2, 'materials' => 2, 'pages' => 1, 'selection' => 1, 'truncated' => false }
  expected.each { |k, v| raise "#{k}: #{r[k].inspect} != #{v}" unless r[k] == v }
  raise 'bounds' unless r['bounds_mm'] == {
    'min' => [0.0, 0.0, 0.0], 'max' => [2540.0, 2540.0, 254.0], 'size' => [2540.0, 2540.0, 254.0]
  }
  raise 'version' unless r['sketchup_version'] == '24.0.594'
  round = JSON.parse(JSON.generate(r))
  raise 'title utf8' unless round['title'] == '厨房'
  raise 'path utf8' unless round['path'] == 'C:\\Users\\José\\plan.skp'
end

check('traversal guard truncates at max_entities') do
  res = handle(build_fixture, 'model.summary', {}, max_entities: 3)
  r = res['result']
  visited = r['entities'] + 0
  raise "truncated false" unless r['truncated'] == true
  raise "entities #{r['entities']} > 3" if r['entities'] > 3
  raise "faces #{r['faces']}" if r['faces'] + r['edges'] + r['groups'] + r['instances'] > r['entities']
end

check('entities.list depth 1 returns root rows') do
  res = handle(build_fixture, 'entities.list', {})
  raise res.inspect unless res['ok']
  rows = res['result']['rows']
  raise "ids #{rows.map { |x| x['id'] }.inspect}" unless rows.map { |x| x['id'] } == %w[1 2 10 11 12]
  rows.each do |row|
    raise "keys #{row.keys.inspect}" unless row.keys.sort == %w[bounds_mm id name shared tag type]
    raise "shared #{row['shared']}" unless row['shared'] == false
  end
  g = rows.find { |x| x['id'] == '10' }
  raise g.inspect unless g['type'] == 'Group' && g['name'] == 'Wall' && g['tag'] == 'A-Wall'
  raise g['bounds_mm'].inspect unless g['bounds_mm'] == {
    'min' => [0.0, 0.0, 0.0], 'max' => [1270.0, 1270.0, 254.0], 'size' => [1270.0, 1270.0, 254.0]
  }
end

check('entities.list depth 2 descends with shared flags') do
  res = handle(build_fixture, 'entities.list', { 'depth' => 2 })
  rows = res['result']['rows']
  ids = rows.map { |x| x['id'] }
  raise ids.inspect unless ids == %w[1 2 10 10/103 11 11/201 12 12/201]
  shared = rows.each_with_object({}) { |row, h| h[row['id']] = row['shared'] }
  raise shared.inspect unless shared['10/103'] == false && shared['11/201'] == true && shared['12/201'] == true
  raise rows.inspect unless rows.find { |x| x['id'] == '11/201' }['type'] == 'Face'
end

check('entities.list filters, slicing, cap and depth 0') do
  res = handle(build_fixture, 'entities.list', { 'type' => 'Group' })
  rows = res['result']['rows']
  raise rows.inspect unless rows.length == 1 && rows[0]['id'] == '10'

  res = handle(build_fixture, 'entities.list', { 'tag' => 'A-Wall' })
  rows = res['result']['rows']
  raise rows.inspect unless rows.map { |x| x['id'] } == ['10']

  res = handle(build_fixture, 'entities.list', { 'limit' => 1, 'offset' => 1 })
  rows = res['result']['rows']
  raise rows.inspect unless rows.length == 1 && rows[0]['id'] == '2'

  res = handle(build_fixture, 'entities.list', { 'limit' => 9999 })
  rows = res['result']['rows']
  raise rows.inspect unless rows.length <= 500 && rows.length == 5

  res = handle(build_fixture, 'entities.list', { 'depth' => 0 })
  raise unless res['result']['rows'].length == 8
end

check('entity.inspect group, shared child and unknown id') do
  res = handle(build_fixture, 'entity.inspect', { 'id' => '10' })
  raise res.inspect unless res['ok']
  e = res['result']
  raise e.inspect unless e['type'] == 'Group' && e['name'] == 'Wall' && e['tag'] == 'A-Wall'
  raise e.inspect unless e['material'] == 'Wood' && e['shared'] == false
  raise e['bounds_mm'].inspect unless e['bounds_mm']['max'] == [1270.0, 1270.0, 254.0]
  raise e['children'].inspect unless e['children']['entities'] == 1 && e['children']['faces'] == 1
  dicts = e['attribute_dictionaries']
  raise "dict count #{dicts.length}" unless dicts.length == 10
  dicts.each_value { |pairs| raise "value cap" unless pairs['note'].length == 1000 }

  res = handle(build_fixture, 'entity.inspect', { 'id' => '11/201' })
  raise res.inspect unless res['ok']
  e = res['result']
  raise e.inspect unless e['shared'] == true && e['definition_name'] == 'DoorDef' && e['type'] == 'Face'

  res = handle(build_fixture, 'entity.inspect', { 'id' => '999' })
  raise res.inspect unless res['ok'] == false && res['error'].include?('999')
end

check('entities.list handles non-ASCII tag and zero-size bounds') do
  ent = StubEntity.new(typename: 'Face', persistent_id: 7, layer: StubLayer.new('厨房'),
                       bounds: bounds_in([5, 5, 5], [5, 5, 5]))
  model = StubModel.new(entities: [ent], title: '厨房', layers: [StubLayer.new('厨房')],
                        bounds: bounds_in([0, 0, 0], [0, 0, 0]))
  res = handle(model, 'entities.list', { 'tag' => '厨房' })
  raise res.inspect unless res['ok']
  rows = res['result']['rows']
  raise rows.inspect unless rows.length == 1 && rows[0]['tag'] == '厨房'
  parsed = JSON.parse(JSON.generate(res['result']))
  raise unless parsed['rows'][0]['tag'] == '厨房'
  raise unless parsed['rows'][0]['bounds_mm']['size'] == [0.0, 0.0, 0.0]
end

# --- Task 3: write tools ---

check('script.run success commits with label and reports delta') do
  model = build_fixture
  res = handle(model, 'script.run', { 'ruby' => "model.entities << :new_entity; 'ok'" })
  raise res.inspect unless res['ok']
  raise res['result'].inspect unless res['result']['value'] == '"ok"' && res['result']['entitiesDelta'] == 1
  raise model.operation_log.inspect unless model.operation_log == [:start_operation, :commit_operation]
  raise model.operation_labels.inspect unless model.operation_labels == ['Atelier']

  model2 = build_fixture
  res = handle(model2, 'script.run', { 'ruby' => "model.entities << :new_entity; 'ok'", 'label' => 'Add wall' })
  raise res.inspect unless res['ok']
  raise model2.operation_labels.inspect unless model2.operation_labels == ['Add wall']
end

check('script.run failure aborts and caps backtrace') do
  model = build_fixture
  res = handle(model, 'script.run', { 'ruby' => "raise 'boom'" })
  raise res.inspect unless res['ok'] == false && res['error'].include?('boom')
  raise res.inspect unless res['backtrace'].is_a?(Array) && res['backtrace'].length <= 5 && !res['backtrace'].empty?
  raise model.operation_log.inspect unless model.operation_log == [:start_operation, :abort_operation]
end

check('script.run caps value at 2000 and rejects missing ruby') do
  model = build_fixture
  res = handle(model, 'script.run', { 'ruby' => "'x' * 5000" })
  raise res.inspect unless res['ok'] && res['result']['value'].length == 2000

  model = build_fixture
  res = handle(model, 'script.run', {})
  raise res.inspect unless res['ok'] == false
  res = handle(model, 'script.run', { 'ruby' => '   ' })
  raise res.inspect unless res['ok'] == false && model.operation_log.empty?
end

check('script.run binding exposes model') do
  res = handle(build_fixture, 'script.run', { 'ruby' => 'model.title' })
  raise res.inspect unless res['ok'] && res['result']['value'].include?('厨房')
end

check('model.save rules') do
  model = build_fixture(path: nil)
  res = handle(model, 'model.save', {})
  raise res.inspect unless res['ok'] == false && res['error'] =~ /path/i && model.save_calls.empty?

  dir = Dir.mktmpdir
  target = File.join(dir, 'plan.skp')
  res = handle(model, 'model.save', { 'path' => target })
  raise res.inspect unless res['ok'] && res['result']['saved'] == true
  raise model.save_calls.inspect unless model.save_calls == [target]

  # Saved model: same path -> save() with no args
  model.save_calls.clear
  res = handle(model, 'model.save', { 'path' => model.path })
  raise res.inspect unless res['ok'] && model.save_calls == [nil]

  # Saved model: no path -> save() with no args
  model.save_calls.clear
  res = handle(model, 'model.save', {})
  raise res.inspect unless res['ok'] && model.save_calls == [nil]

  # Saved model: different existing path -> refuse
  other = File.join(dir, 'other.skp')
  File.write(other, 'x')
  model.save_calls.clear
  res = handle(model, 'model.save', { 'path' => other })
  raise res.inspect unless res['ok'] == false && res['error'] =~ /refus/i && model.save_calls.empty?

  # save returning false -> ok:false
  model.save_result = false
  res = handle(model, 'model.save', {})
  raise res.inspect unless res['ok'] == false
end

check('view.screenshot defaults, explicit size, backslash path, errors') do
  dir = Dir.mktmpdir
  path = File.join(dir, 'shot.png')
  model = build_fixture
  res = handle(model, 'view.screenshot', { 'path' => path })
  raise res.inspect unless res['ok']
  raise res['result'].inspect unless res['result']['path'] == path && res['result']['bytes'] == File.size(path)
  call = model.active_view.calls.last
  raise call.inspect unless call == { filename: path, width: 1200, height: 800, antialias: true, transparent: false }

  model2 = build_fixture
  res = handle(model2, 'view.screenshot', { 'path' => path, 'width' => 640, 'height' => 480 })
  raise res.inspect unless res['ok']
  call = model2.active_view.calls.last
  raise call.inspect unless call[:width] == 640 && call[:height] == 480

  # Windows-style path survives on non-Windows (expand relative to a temp cwd)
  win_path = 'C:\\Users\\José\\Día 1\\shot.png'
  model3 = build_fixture
  Dir.chdir(dir) do
    res = handle(model3, 'view.screenshot', { 'path' => win_path })
    raise res.inspect unless res['ok']
    call = model3.active_view.calls.last
    raise call.inspect unless call[:filename].end_with?(win_path)
  end

  res = handle(build_fixture, 'view.screenshot', {})
  raise res.inspect unless res['ok'] == false
  bad = build_fixture
  bad.active_view.result = false
  res = handle(bad, 'view.screenshot', { 'path' => File.join(dir, 'nope.png') })
  raise res.inspect unless res['ok'] == false
end

# --- Task 4: poller ---

class RecordingHandler
  attr_reader :seen
  def initialize(&blk)
    @seen = []
    @blk = blk
  end

  def handle(req)
    @seen << req['id']
    @blk ? @blk.call(req) : { 'id' => req['id'], 'ok' => true, 'result' => { 'ok' => 1 } }
  end
end

MISSING = Object.new

def write_req(home, id, tool = 'model.summary', args = {}, expires_at = MISSING)
  exp = expires_at.equal?(MISSING) ? ((Time.now.to_f * 1000).to_i + 60_000) : expires_at
  req = { 'id' => id, 'tool' => tool, 'args' => args, 'expiresAt' => exp }
  path = File.join(home, 'inbox', "#{id}.json")
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, JSON.generate(req))
  path
end

def outbox_json(home, id)
  JSON.parse(File.read(File.join(home, 'outbox', "#{id}.json")))
end

def now_ms
  (Time.now.to_f * 1000).to_i
end

check('poller tick creates status, lock and dirs') do
  home = Dir.mktmpdir
  poller = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(build_fixture), pid: 555)
  raise unless poller.tick! == :active
  status = JSON.parse(File.read(File.join(home, 'status.json')))
  raise status.inspect unless status['version'] == '1.0.0' && status['pid'] == 555
  raise status.inspect unless status['modelTitle'] == '厨房' && status['modelPath'] == 'C:\\Users\\José\\plan.skp'
  raise status.inspect unless status['updatedAt'].is_a?(Integer)
  lock = JSON.parse(File.read(File.join(home, 'bridge.lock')))
  raise lock.inspect unless lock['pid'] == 555 && lock['startedAt'].is_a?(Integer)
  raise unless File.directory?(File.join(home, 'inbox')) && File.directory?(File.join(home, 'outbox'))
end

check('second poller is passive until owner heartbeat is stale') do
  home = Dir.mktmpdir
  owner = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(build_fixture), pid: 111)
  owner.tick!
  write_req(home, 'waiting')
  second = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(build_fixture), pid: 222)
  raise unless second.tick! == :passive
  lock = JSON.parse(File.read(File.join(home, 'bridge.lock')))
  status = JSON.parse(File.read(File.join(home, 'status.json')))
  raise lock.inspect unless lock['pid'] == 111
  raise status.inspect unless status['pid'] == 111
  raise unless Dir.glob(File.join(home, 'outbox', '*.json')).empty?
  raise unless File.exist?(File.join(home, 'inbox', 'waiting.json'))

  # make the owner's status stale
  status['updatedAt'] = now_ms - 4000
  File.write(File.join(home, 'status.json'), JSON.generate(status))
  raise unless second.tick! == :active
  lock = JSON.parse(File.read(File.join(home, 'bridge.lock')))
  status = JSON.parse(File.read(File.join(home, 'status.json')))
  raise lock.inspect unless lock['pid'] == 222
  raise status.inspect unless status['pid'] == 222
  raise unless File.exist?(File.join(home, 'outbox', 'waiting.json'))
end

check('poller processes valid request, deletes it, orders by id, and caps batch at poll_limit') do
  home = Dir.mktmpdir
  poller = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(build_fixture))
  write_req(home, '20260101-000001-aaaaaa', 'model.summary')
  poller.tick!
  res = outbox_json(home, '20260101-000001-aaaaaa')
  raise res.inspect unless res['id'] == '20260101-000001-aaaaaa' && res['ok'] == true && res['result']['entities'] == 8
  raise unless Dir.glob(File.join(home, 'inbox', '*.json')).empty?

  # sorted filename order
  home2 = Dir.mktmpdir
  recorder = RecordingHandler.new
  poller2 = AtelierBridge::Poller.new(home: home2, adapter: StubAdapter.new(build_fixture), handler: recorder)
  ids = %w[20260101-000003-cccccc 20260101-000001-aaaaaa 20260101-000002-bbbbbb]
  ids.each { |id| write_req(home2, id) }
  poller2.tick!
  raise recorder.seen.inspect unless recorder.seen == ids.sort

  # 21 requests -> 20 processed, 1 left
  home3 = Dir.mktmpdir
  recorder3 = RecordingHandler.new
  poller3 = AtelierBridge::Poller.new(home: home3, adapter: StubAdapter.new(build_fixture), handler: recorder3, poll_limit: 20)
  21.times { |i| write_req(home3, format('20260101-0000%02d-aaaaaa', i)) }
  poller3.tick!
  raise recorder3.seen.length.inspect unless recorder3.seen.length == 20
  raise unless Dir.glob(File.join(home3, 'outbox', '*.json')).length == 20
  raise unless Dir.glob(File.join(home3, 'inbox', '*.json')).length == 1
end

check('expired request never reaches handler') do
  home = Dir.mktmpdir
  recorder = RecordingHandler.new
  poller = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(build_fixture), handler: recorder)
  write_req(home, 'old', 'script.run', { 'ruby' => '1' }, now_ms - 1000)
  poller.tick!
  res = outbox_json(home, 'old')
  raise res.inspect unless res['ok'] == false && res['error'] == 'request expired before execution'
  raise unless recorder.seen.empty?
  raise unless Dir.glob(File.join(home, 'inbox', '*.json')).empty?
end

check('malformed JSON gets error envelope and tick continues') do
  home = Dir.mktmpdir
  poller = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(build_fixture))
  FileUtils.mkdir_p(File.join(home, 'inbox'))
  File.write(File.join(home, 'inbox', 'bad.json'), '{not json')
  write_req(home, 'good')
  poller.tick!
  bad = outbox_json(home, 'bad')
  raise bad.inspect unless bad['id'] == 'bad' && bad['ok'] == false && !bad['error'].to_s.empty?
  good = outbox_json(home, 'good')
  raise good.inspect unless good['ok'] == true
  raise unless Dir.glob(File.join(home, 'inbox', '*.json')).empty?
end

check('handler exception on one request does not stop the loop') do
  home = Dir.mktmpdir
  recorder = RecordingHandler.new do |req|
    raise 'kaboom' if req['id'] == 'boom'
    { 'id' => req['id'], 'ok' => true, 'result' => { 'ok' => 1 } }
  end
  poller = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(build_fixture), handler: recorder)
  write_req(home, 'boom')
  write_req(home, 'fine')
  poller.tick!
  boom = outbox_json(home, 'boom')
  raise boom.inspect unless boom['ok'] == false && boom['error'].include?('kaboom')
  fine = outbox_json(home, 'fine')
  raise fine.inspect unless fine['ok'] == true
end

check('atomic_write and read_json') do
  dir = Dir.mktmpdir
  file = File.join(dir, 'deep', 'state.json')
  AtelierBridge.atomic_write(file, "厨房\n")
  raise unless File.read(file, encoding: 'UTF-8') == "厨房\n"
  AtelierBridge.atomic_write(file, "overwritten\n")
  raise unless File.read(file, encoding: 'UTF-8') == "overwritten\n"
  raise unless Dir.glob(File.join(dir, 'deep', '*')).length == 1
  raise unless AtelierBridge.read_json(File.join(dir, 'missing.json')).nil?
  bad = File.join(dir, 'bad.json')
  File.write(bad, '{nope')
  raise unless AtelierBridge.read_json(bad).nil?
  ok = File.join(dir, 'ok.json')
  File.write(ok, JSON.generate({ 'k' => '厨房' }))
  raise unless AtelierBridge.read_json(ok) == { 'k' => '厨房' }
end

check('poller heartbeat tolerates no active model') do
  home = Dir.mktmpdir
  poller = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(nil))
  raise unless poller.tick! == :active
  status = JSON.parse(File.read(File.join(home, 'status.json')))
  raise status.inspect unless status['modelTitle'].nil? && status['modelPath'].nil?
end

# --- Final review fixes: bounds frames, early stop, missing status, path encoding ---

check('entities.list and inspect report world bounds through group transforms') do
  child = StubEntity.new(typename: 'Face', persistent_id: 103, bounds: ZERO)
  group = StubEntity.new(typename: 'Group', persistent_id: 10,
                         bounds: bounds_in([0, 0, 0], [1, 1, 1]),
                         entities: [child], transformation: StubTranslation.new(10, 0, 0))
  model = StubModel.new(entities: [group], bounds: bounds_in([0, 0, 0], [20, 20, 20]))
  res = handle(model, 'entities.list', { 'depth' => 2 })
  raise res.inspect unless res['ok']
  rows = res['result']['rows']
  g = rows.find { |x| x['id'] == '10' }
  c = rows.find { |x| x['id'] == '10/103' }
  raise g.inspect unless g['bounds_mm']['min'] == [0.0, 0.0, 0.0]
  raise c.inspect unless c['bounds_mm']['min'] == [254.0, 0.0, 0.0] &&
                         c['bounds_mm']['max'] == [254.0, 0.0, 0.0]
  res = handle(model, 'entity.inspect', { 'id' => '10/103' })
  raise res['result'].inspect unless res['ok'] && res['result']['bounds_mm']['min'] == [254.0, 0.0, 0.0]
end

check('entities.list stops once limit is filled and caps at 500') do
  ents = (1..1000).map { |i| StubEntity.new(typename: 'Face', persistent_id: i, bounds: ZERO) }
  model = StubModel.new(entities: ents)
  adapter = StubAdapter.new(model)
  handler = AtelierBridge::Handler.new(adapter: adapter, max_entities: 100)
  res = handler.handle({ 'id' => 'x', 'tool' => 'entities.list', 'args' => { 'limit' => 5 } })
  raise res.inspect unless res['ok']
  raise res['result'].inspect unless res['result']['rows'].length == 5
  raise res['result'].inspect unless res['result']['truncated'] == false

  res = handle(model, 'entities.list', { 'limit' => 9999 })
  raise res['result'].inspect unless res['result']['rows'].length == 500
end

check('model.save untitled passes Windows non-ASCII path raw to SketchUp') do
  model = build_fixture(path: nil)
  win = 'C:\Users\José\Día 1\plan.skp'
  res = handle(model, 'model.save', { 'path' => win })
  raise res.inspect unless res['ok'] && model.save_calls == [win]
end

check('poller keeps UTF-8 and backslash JSON path intact to model.save') do
  home = Dir.mktmpdir
  model = build_fixture(path: nil)
  adapter = StubAdapter.new(model)
  poller = AtelierBridge::Poller.new(home: home, adapter: adapter)
  FileUtils.mkdir_p(File.join(home, 'inbox'))
  raw = '{"id":"winpath","tool":"model.save","args":{"path":"C:\\\\Users\\\\José\\\\Día 1\\\\plan.skp"},"expiresAt":' + (now_ms + 60_000).to_s + '}'
  File.open(File.join(home, 'inbox', 'winpath.json'), 'w:UTF-8') { |f| f.write(raw) }
  poller.tick!
  res = outbox_json(home, 'winpath')
  raise res.inspect unless res['ok'] == true && res['result']['saved'] == true
  raise model.save_calls.inspect unless model.save_calls == ['C:\Users\José\Día 1\plan.skp']
end

check('poller does not steal lock from a live owner during a missing status file') do
  home = Dir.mktmpdir
  FileUtils.mkdir_p(File.join(home, 'inbox'))
  AtelierBridge.atomic_write(File.join(home, 'bridge.lock'),
                             JSON.generate({ 'pid' => 777, 'startedAt' => now_ms }))
  write_req(home, 'queued')
  second = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(build_fixture), pid: 888)
  raise unless second.tick! == :passive
  raise unless Dir.glob(File.join(home, 'outbox', '*.json')).empty?
  raise unless File.exist?(File.join(home, 'inbox', 'queued.json'))

  # No lock and no status at all (fresh start) still acquires.
  fresh = Dir.mktmpdir
  p3 = AtelierBridge::Poller.new(home: fresh, adapter: StubAdapter.new(build_fixture), pid: 888)
  raise unless p3.tick! == :active
end

check('poller preserves lock startedAt while it owns the lock') do
  home = Dir.mktmpdir
  t = now_ms
  poller = AtelierBridge::Poller.new(home: home, adapter: StubAdapter.new(build_fixture),
                                     pid: 999, now: -> { t })
  poller.tick!
  lock1 = AtelierBridge.read_json(File.join(home, 'bridge.lock'))
  t += 500
  poller.tick!
  lock2 = AtelierBridge.read_json(File.join(home, 'bridge.lock'))
  raise lock1.inspect unless lock2['startedAt'] == lock1['startedAt']
end

puts "\n#{$count - $failures.length}/#{$count} passed"
exit($failures.empty? ? 0 : 1)
