# frozen_string_literal: true

# What station hands an SDK's constructor (design station.md 3.6, the
# `construct` corpus section). Nothing is written into an SDK's options
# after this.
#
# A port of typescript/src/construct.ts, which is canonical.

module VoxgigStation
  # The names any sdkgen SDK has used for a credential option.
  CREDENTIAL_OPTIONS = %w[apikey token username password secret].freeze

  module_function

  def credential_options(auth)
    return [] unless auth.is_a?(Hash) && auth['active']

    (auth['credential'] || []).map { |c| c['option'] }
  end

  # Auth is switched off where the options' `auth` is nil or not active.
  def switched_off(opts)
    return false unless opts.is_a?(Hash) && opts.key?('auth')

    auth = opts['auth']
    auth.nil? || (auth.is_a?(Hash) && false == auth['active'])
  end

  # The credential options taken out of `opts`, the options without them,
  # and, for a known API key or bearer token, the placeholder at each.
  # `taken` holds every credential option taken out, whatever its value.
  def strip(auth, known, opts, placeholder)
    ids = credential_options(auth)
    signs = auth.is_a?(Hash) && 'hmac' == auth['kind']
    names = if known
              (CREDENTIAL_OPTIONS | ids).sort.reject { |name| signs && ids.include?(name) }
            else
              CREDENTIAL_OPTIONS
            end

    options = opts.is_a?(Hash) ? opts : {}
    taken = {}
    names.each do |name|
      options, had, value = take_out(options, name.split('.'))
      taken[name] = value if had
    end

    calleropts = options
    (CREDENTIAL_OPTIONS + ['key'] + (known ? ids : [])).each do |name|
      calleropts = take_out(calleropts, name.split('.'))[0]
    end

    if known && auth.is_a?(Hash) && auth['active'] && !switched_off(opts) &&
       %w[apikey bearer].include?(auth['kind'])
      ids.each { |id| options = put_in(options, id.split('.'), placeholder) }
    end

    { options: options, calleropts: calleropts, taken: taken }
  end

  def rung_of(auth, switched, resolve = nil)
    return 'none' if !auth.is_a?(Hash) || !auth['active'] || 'hmac' == auth['kind'] || switched

    'proxy' == resolve ? 'R2' : 'R1'
  end

  # What became of the values construction took out, once the instance's
  # auth is known, and which credential options the SDK still holds.
  def classify(auth, taken, options, placeholder, rung)
    ids = credential_options(auth)
    hoisted = {}
    dropped = []
    taken.keys.sort.each do |name|
      value = taken[name]
      next if !value.is_a?(String) || '' == value || placeholder == value

      if 'none' != rung && ids.include?(name)
        hoisted[name] = value
      else
        dropped << name
      end
    end
    kept = ids.select do |id|
      value = option_value(options, id)
      value.is_a?(String) && '' != value && placeholder != value
    end.sort
    { hoisted: hoisted, dropped: dropped, kept: kept }
  end

  # Where the transport wrap puts the placeholder the SDK did not.
  def place_of(auth, opts, rung)
    return false if 'none' == rung || !auth.is_a?(Hash)

    own = opts.is_a?(Hash) && opts['auth'].is_a?(Hash) ? opts['auth'] : {}
    where = (auth['in'].nil? ? 'header' : auth['in']).to_s.downcase
    at = %w[query cookie].include?(where) ? where : 'header'
    name = if construct_nonempty(own['name'])
             own['name']
           else
             construct_nonempty(auth['name']) ? auth['name'] : 'Authorization'
           end
    {
      'in' => at,
      'name' => 'header' == at ? name.downcase : name,
      'prefix' => own['prefix'].is_a?(String) ? own['prefix'] : auth['prefix'].to_s,
    }
  end

  # The whole construction step, as the corpus states it.
  def construct(spec, placeholder)
    auth = spec['auth']
    opts = spec['opts']
    stripped = strip(auth, spec['known'], opts, placeholder)
    rung = rung_of(auth, switched_off(opts), spec['resolve'])
    found = classify(auth, stripped[:taken], stripped[:options], placeholder, rung)
    {
      'calleropts' => stripped[:calleropts],
      'dropped' => found[:dropped],
      'hoisted' => found[:hoisted],
      'kept' => found[:kept],
      'options' => stripped[:options],
      'place' => place_of(auth, stripped[:options], rung),
      'rung' => rung,
    }
  end

  def option_value(options, id)
    id.split('.').reduce(options) do |at, key|
      return nil unless at.is_a?(Hash) && at.key?(key)

      at[key]
    end
  end

  # [map, had, value]: the map without the path, as a copy.
  def take_out(map, keys)
    key, *rest = keys
    return [map, false, nil] unless map.is_a?(Hash) && map.key?(key)
    return [map.except(key), true, map[key]] if rest.empty?

    inner, had, value = take_out(map[key], rest)
    return [map, false, nil] unless had

    out = map.dup
    if inner.is_a?(Hash) && inner.empty?
      out.delete(key)
    else
      out[key] = inner
    end
    [out, true, value]
  end

  def put_in(map, keys, value)
    key, *rest = keys
    base = map.is_a?(Hash) ? map : {}
    base.merge(key => rest.empty? ? value : put_in(base[key], rest, value))
  end

  def construct_nonempty(value)
    value.is_a?(String) && '' != value
  end
end
