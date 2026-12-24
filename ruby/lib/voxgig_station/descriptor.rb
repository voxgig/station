# frozen_string_literal: true

# The descriptor normalizer and canonical serializer (design station.md 4):
# a VIEW over the embedded config every generated SDK carries - never a
# second model. Legacy configs (no main.slug/version/target) get fixed
# sentinels plus a warning.
#
# A port of typescript/src/descriptor.ts, which is canonical. All data is
# string-keyed, matching the generated SDKs' config hashes and the
# conformance corpus.

require 'json'

module VoxgigStation
  module_function

  # The ONLY way to build an env-var token in station, mirroring sdkgen's
  # packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
  # `secretname` corpus section pins the round-trip against sekreto's
  # envkey() and sdkgen's envName() - the one place three grammars meet.
  def envtoken(name)
    name.to_s.upcase.gsub(/[^A-Z0-9]+/, '_').gsub(/\A_+|_+\z/, '')
  end

  # The default sekreto name for a plugin (design station.md 5.1):
  # envtoken(slug) lowercased, plus '.apikey'. sekreto's envkey() then
  # yields exactly the env var the SDK's README documents:
  # gnarly_pets.apikey -> GNARLY_PETS_APIKEY.
  def secretname_default(slug)
    envtoken(slug).downcase + '.apikey'
  end

  # Best-effort slug from a camel name, for SDKs whose embedded config
  # predates main.slug (design station.md 4 legacy sentinels). The hyphen
  # caveat is real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT
  # 'voxgig-solardemo' - callers surface a warning event when this path
  # is taken.
  def legacy_slug(name)
    name.to_s.downcase
  end

  # Normalize a generated SDK's embedded config into descriptor v1
  # (design station.md 4). Returns { descriptor:, warnings: }.
  def descriptor_nonempty(v)
    v.is_a?(String) && '' != v
  end

  # A path parameter is written `:name`, or `{name}` as sdkgen writes it.
  def descriptor_param_of(part)
    return nil unless part.is_a?(String)
    return part[1..] if part.start_with?(':')
    return part[1...-1] if part.start_with?('{') && part.end_with?('}')

    nil
  end

  # A type is a backticked struct sentinel, or a `$ONE` list of them.
  def descriptor_kind_of(type)
    if type.is_a?(String)
      return type.start_with?('`$') && type.end_with?('`') ? type[2...-1] : type
    end
    if type.is_a?(Array) && 2 == type.length && '`$ONE`' == type[0] && type[1].is_a?(Array)
      return type[1].map { |t| descriptor_kind_of(t) }.join('|')
    end

    ''
  end

  def normalize_descriptor(config, active_features = nil)
    warnings = []
    config = {} unless config.is_a?(Hash)
    main = config['main'].is_a?(Hash) ? config['main'] : {}
    options = config['options'].is_a?(Hash) ? config['options'] : {}

    name = string_or_none(main['name'])
    slug = main['slug'].nil? ? '' : string_text(main['slug'])
    if '' == slug
      slug = legacy_slug(name)
      warnings << ('descriptor: legacy config has no main.slug; derived "' +
        slug + '" from the camel name - hyphens in the original name are lost')
    end

    version = main['version'].nil? ? '0.0.0' : string_text(main['version'])
    target = main['target'].nil? ? 'unknown' : string_text(main['target'])

    server = []
    svr = options['server'].is_a?(Hash) ? options['server'] : {}
    svr.keys.sort.each do |k|
      server << { 'name' => k, 'value' => string_text(svr[k]) }
    end

    optauth = options['auth'].is_a?(Hash) ? options['auth'] : {}
    auth = {
      'active' => !options['auth'].nil?,
      'prefix' => string_or_none(optauth['prefix']),
      'secretname' => secretname_default(slug),
    }
    # sdkgen writes these only where they differ from a header named Authorization.
    %w[name in].each do |key|
      auth[key] = optauth[key] if descriptor_nonempty(optauth[key])
    end

    entities = {}
    entdefs = config['entity'].is_a?(Hash) ? config['entity'] : {}
    entdefs.keys.sort.each do |ename|
      e = entdefs[ename].is_a?(Hash) ? entdefs[ename] : {}

      fields = {}
      (e['fields'].is_a?(Array) ? e['fields'] : []).each do |f|
        next unless f.is_a?(Hash) && !f['name'].nil?

        field = { 'kind' => descriptor_nonempty(f['kind']) ? f['kind'] : descriptor_kind_of(f['type']) }
        field['req'] = true if true == f['req']
        fields[string_text(f['name'])] = field
      end

      ops = {}
      opdefs = e['op'].is_a?(Hash) ? e['op'] : {}
      opdefs.keys.sort.each do |opname|
        op = opdefs[opname].is_a?(Hash) ? opdefs[opname] : {}
        points = []
        (op['points'].is_a?(Array) ? op['points'] : []).each do |p|
          next unless p.is_a?(Hash)

          orig = string_or_none(p['orig'])
          point = {
            'method' => string_or_none(p['method']),
            'path' => '' == orig ? string_or_none(p['path']) : orig,
            'params' => (p['parts'].is_a?(Array) ? p['parts'] : [])
              .map { |s| descriptor_param_of(s) }.compact,
          }
          point['select'] = p['select'] unless p['select'].nil?
          points << point
        end
        ops[opname] = { 'points' => points }
      end

      entities[ename] = { 'fields' => fields, 'ops' => ops }
    end

    # The features list gains `options` and `transport`, because it was
    # throwing away what the SDK already embeds: `config.feature[name].
    # options` is the feature's own declared key set WITH TYPED
    # DEFAULTS, which is the schema design station.md 8.5 validates
    # against, and `transport` is the role 8.4 orders by.
    #
    # Both are already inside the SDK; the descriptor stops discarding
    # them. ADDITIVE, so descriptor v1 consumers are unaffected and the
    # `descriptor` corpus section passes unchanged.
    #
    # `transport` is CARRIED rather than inferred: the obvious signal, an
    # empty `hook: {}`, is wrong for station, which both wraps AND
    # dispatches hooks. Absent until sdkgen emits it, and 8.4's role
    # checks degrade to nothing until then rather than guessing.
    features = []
    fdefs = config['feature'].is_a?(Hash) ? config['feature'] : {}
    factive = active_features.is_a?(Hash) ? active_features : {}
    fdefs.keys.sort.each do |fname|
      fdef = fdefs[fname].is_a?(Hash) ? fdefs[fname] : {}
      fopts = factive[fname]
      row = {
        'name' => fname,
        'active' => fopts.is_a?(Hash) && true == fopts['active'],
      }
      row['options'] = fdef['options'] if fdef['options'].is_a?(Hash)
      row['optspec'] = fdef['optspec'] if fdef['optspec'].is_a?(Hash)
      row['strict'] = fdef['strict'] if true == fdef['strict'] || false == fdef['strict']
      transport = fdef['transport'].nil? ? '' : string_text(fdef['transport'])
      row['transport'] = transport unless '' == transport
      features << row
    end

    descriptor = {
      'station' => 1,
      'name' => name,
      'slug' => slug,
      'envtoken' => envtoken(slug),
      'version' => version,
      'target' => target,
      'base' => string_or_none(options['base']),
      'server' => server,
      'auth' => auth,
      'entities' => entities,
      'features' => features,
    }

    { descriptor: descriptor, warnings: warnings }
  end

  # Number::toString's text of the double nearest the number, which
  # JSON.stringify writes for a finite one. Float#to_s's digits are the
  # fewest that read back as the double.
  def number_text(value)
    num = value.to_f
    return 'NaN' if num.nan?
    return num.positive? ? 'Infinity' : '-Infinity' if num.infinite?

    mantissa, exp = num.abs.to_s.split('e')
    whole, frac = mantissa.split('.')
    figures = whole + frac.to_s
    digits = figures.sub(/\A0+/, '')
    point = whole.length + exp.to_i - (figures.length - digits.length)
    digits = digits.sub(/0+\z/, '')
    return '0' if digits.empty?

    sign = num.negative? ? '-' : ''
    k = digits.length
    if k <= point && point <= 21
      sign + digits + ('0' * (point - k))
    elsif 0 < point && point <= 21
      sign + digits[0, point] + '.' + digits[point..]
    elsif -6 < point && point <= 0
      sign + '0.' + ('0' * -point) + digits
    else
      sign + digits[0] + (1 < k ? '.' + digits[1..] : '') + (0 < point ? 'e+' : 'e-') + (point - 1).abs.to_s
    end
  end

  # What String(value) gives in JavaScript, for a value JSON can hold.
  def string_text(value)
    case value
    when nil then 'null'
    when Integer, Float then number_text(value)
    when Array then value.map { |one| one.nil? ? '' : string_text(one) }.join(',')
    when Hash then '[object Object]'
    else value.to_s
    end
  end

  # The text of a field for which 0 and false are none.
  def string_or_none(value)
    [nil, false, 0].include?(value) ? '' : string_text(value)
  end

  # JSON.stringify's text of a string, a byte of no character as U+FFFD.
  def string_json(text)
    JSON.generate(text)
  rescue JSON::GeneratorError, EncodingError
    JSON.generate(text.dup.force_encoding(Encoding::UTF_8).scrub)
  end

  # JSON.stringify's text, each number as the canonical writes it.
  def json_text(value)
    case value
    when Hash
      '{' + value.map { |k, v| string_json(k.to_s) + ':' + json_text(v) }.join(',') + '}'
    when Array
      '[' + value.map { |v| json_text(v) }.join(',') + ']'
    when Integer, Float, String
      canonical_serialize(value)
    else
      JSON.generate(value)
    end
  end

  # Canonical serialization (design station.md 4): UTF-8, object keys
  # sorted bytewise, no insignificant whitespace, minimal JSON escaping.
  # The proxy dedupes registrations by a hash of this, so every language
  # must produce identical bytes - the `canonical` corpus section carries
  # the adversarial cases.
  def canonical_serialize(value)
    case value
    when nil, true, false
      JSON.generate(value)
    when String
      string_json(value)
    when Integer, Float
      value.to_f.finite? ? number_text(value) : 'null'
    when Array
      '[' + value.map { |v| canonical_serialize(v) }.join(',') + ']'
    when Hash
      # Bytewise sort: compare UTF-8 byte sequences (Ruby string
      # comparison is bytewise for same-encoding strings; force binary
      # so mixed encodings cannot change the order).
      keys = value.keys.sort_by { |k| k.to_s.dup.force_encoding(Encoding::BINARY) }
      '{' + keys.map { |k|
        string_json(k.to_s) + ':' + canonical_serialize(value[k])
      }.join(',') + '}'
    else
      'null'
    end
  end
end
