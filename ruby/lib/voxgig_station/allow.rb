# frozen_string_literal: true

# The allowlist, as station enforces it (design station.md 16, the `allow`
# corpus section): the keys a generated SDK checks against its own
# `allow.op`.
#
# A port of typescript/src/allow.ts, which is canonical.

require_relative 'error'

module VoxgigStation
  RAW_OPS = %w[direct graphql].freeze

  module_function

  def allow_check(policy, op = nil, method = nil)
    return 'ok' unless policy.is_a?(Hash)

    if !op.nil? && policy['op'].is_a?(Array)
      admitted = allow_entries(policy['op'])
      return 'station_op_allow' unless op_keys(op).any? { |key| admitted.include?(key.upcase) }
    end
    if !method.nil? && policy['method'].is_a?(Array) &&
       !allow_entries(policy['method']).include?(method.to_s.upcase)
      return 'station_method_allow'
    end
    'ok'
  end

  # The keys an operation is admitted by, most specific first. Raw access
  # is admitted by its own name alone.
  def op_keys(op)
    entity = op['entity']
    name = op['name']
    return [name] if entity.nil? && RAW_OPS.include?(name)

    keys = []
    unless entity.nil?
      base = entity + '.' + name
      keys << (base + ':' + op['action']) unless op['action'].nil?
      keys << base
    end
    keys + [name, '*']
  end

  # The operation a context names, if it names one. The generated Ruby
  # SDKs name their absent entity '_'.
  def op_of(ctx)
    op = allow_field(ctx, :op)
    name = allow_field(op, :name)
    return nil unless allow_named(name)

    req = allow_field(ctx, 'data' == allow_field(op, :input) ? :reqdata : :reqmatch)
    action = req.is_a?(Hash) ? req['$action'] : nil
    out = { 'name' => name }
    entity = allow_field(op, :entity)
    out['entity'] = entity if allow_named(entity)
    out['action'] = action if action.is_a?(String) && '' != action
    out
  end

  def allow_refusal(code, plugin, op = nil, method = nil)
    if 'station_op_allow' == code
      return StationError.new(code, 'operation "' + op_keys(op)[0] +
        '" denied by the allow.op policy of plugin "' + plugin + '"')
    end
    StationError.new(code, 'method "' + method.to_s.upcase +
      '" denied by the allow.method policy of plugin "' + plugin + '"')
  end

  def allow_entries(list)
    list.select { |e| e.is_a?(String) }.map { |e| e.strip.upcase }.reject(&:empty?)
  end

  # A context's parts are methods on the SDK's objects; a test may hand a hash.
  def allow_field(obj, key)
    return nil if obj.nil?
    return obj[key.to_s] if obj.is_a?(Hash)

    obj.respond_to?(key) ? obj.public_send(key) : nil
  end

  def allow_named(value)
    value.is_a?(String) && '' != value && '_' != value
  end
end
