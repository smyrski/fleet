# typed: false
# frozen_string_literal: true

require "json"
require "rack"

# An in-memory Vault KV v2 engine for specs (`stub_request(:any, /vault.test/).to_rack(kv)`):
# read and write (with check-and-set) under `<mount>/data/`, list and delete under
# `<mount>/metadata/`. Keys are flat, as in Vault: `a/b` and `a/b/c` are separate secrets.
# `before` hooks run a block before a matching request is answered (a latch for
# interleaving specs).
class FakeVaultKv
  CAS_ERROR = "check-and-set parameter did not match the current version"

  def initialize(mount: "secret")
    @mount = mount
    @mutex = Mutex.new
    @secrets = {} # path => { data:, version: }
    @hooks = []
  end

  # Runs `block` (outside the store's lock) before answering a request whose method and
  # path match.
  def before(method, pattern, &block)
    @hooks << [method, pattern, block]
  end

  def put(path, data) = @mutex.synchronize { store(path, data) }
  def get(path) = @mutex.synchronize { @secrets[path]&.fetch(:data) }
  def keys = @mutex.synchronize { @secrets.keys }

  def call(env)
    request = Rack::Request.new(env)
    path = request.path_info.delete_prefix("/v1/#{@mount}/")
    @hooks.each { |method, pattern, block| block.call if method == request.request_method && pattern.match?(path) }
    kind, key = path.split("/", 2)
    @mutex.synchronize { answer(request, kind, key.to_s) }
  end

  private

  def answer(request, kind, key)
    case [request.request_method, kind]
    when %w[GET data] then read(key)
    when %w[PUT data], %w[POST data] then write(key, JSON.parse(request.body.read))
    when %w[GET metadata] then list(key)
    when %w[DELETE metadata] then delete(key)
    else json(404, { "errors" => [] })
    end
  end

  def read(key)
    secret = @secrets[key] or return json(404, { "errors" => [] })
    json(200, { "data" => { "data" => secret[:data], "metadata" => { "version" => secret[:version] } } })
  end

  def write(key, body)
    cas = body.dig("options", "cas")
    return json(400, { "errors" => [CAS_ERROR] }) unless cas.nil? || cas == (@secrets[key]&.fetch(:version) || 0)

    store(key, body.fetch("data"))
    json(200, { "data" => { "version" => @secrets[key][:version] } })
  end

  def delete(key)
    @secrets.delete(key)
    [204, {}, []]
  end

  def store(key, data)
    @secrets[key] = { data: data, version: (@secrets[key]&.fetch(:version) || 0) + 1 }
  end

  def list(key)
    prefix = "#{key}/"
    children = @secrets.keys.select { |k| k.start_with?(prefix) }.map do |k|
      rest = k.delete_prefix(prefix)
      rest.include?("/") ? "#{rest.split('/').first}/" : rest
    end.uniq
    children.empty? ? json(404, { "errors" => [] }) : json(200, { "data" => { "keys" => children } })
  end

  def json(status, body) = [status, { "content-type" => "application/json" }, [JSON.generate(body)]]
end
