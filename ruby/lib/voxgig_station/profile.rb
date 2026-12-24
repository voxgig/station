# frozen_string_literal: true

# station.json lookup and profile resolution (design station.md 3.5).
#
# A port of typescript/src/profile.ts, which is canonical.

require 'json'

require 'voxgig_plugin'

require_relative 'error'
require_relative 'descriptor'
require_relative 'shape'

module VoxgigStation
  module_function

  # station.json lookup: cwd upward to the repo root, then
  # ~/.voxgig/station.json (design station.md 3.5). A repo root is where
  # .git lives; with no repo the walk stops at the filesystem root.
  def find_config_file(from = nil)
    dir = File.expand_path(from || Dir.pwd)
    loop do
      candidate = File.join(dir, 'station.json')
      return candidate if File.exist?(candidate)

      at_repo_root = File.exist?(File.join(dir, '.git'))
      parent = File.dirname(dir)
      break if at_repo_root || parent == dir

      dir = parent
    end
    home = File.join(Dir.home, '.voxgig', 'station.json')
    File.exist?(home) ? home : nil
  end

  def load_config(from = nil)
    file = find_config_file(from)
    return nil if file.nil?

    # RFC 8259 8.1: the text is UTF-8. A byte order mark stays in the
    # text, where the JSON parse refuses it.
    text = File.binread(file).force_encoding(Encoding::UTF_8)
    unless text.valid_encoding?
      raise StationError.new('station_config_invalid', "station.json at #{file} is not UTF-8")
    end

    parse_config(text, file)
  end

  # A file that is not JSON is a CONFIG error, not a raw parse error
  # escaping open(). Decoders disagree about an unpaired surrogate escape,
  # which I-JSON forbids, so the text is scanned before it is decoded.
  def parse_config(text, file = nil)
    where = 'station.json' + (file.nil? ? '' : ' at ' + file)
    literal = unpaired_surrogate(text)
    unless literal.nil?
      raise StationError.new('station_config_invalid',
        where + ' has an unpaired surrogate escape in ' + literal)
    end

    begin
      parse_json(text)
    rescue JSON::ParserError => e
      raise StationError.new('station_config_invalid',
        where + ' is not valid JSON: ' + e.message.to_s)
    end
  end

  # No slash outside a string, and none but JSON's escapes inside one:
  # ruby's JSON.parse skips a comment, and reads any escape.
  JSON_TEXT = %r{\A(?:[^"/]++|"(?:[^"\\]++|\\(?:["\\/bfnrt]|u\h{4}))*+")*+\z}.freeze

  # An escaped pair, an escaped surrogate with no partner, or another escape.
  ESCAPED = /\\(?:u[dD][89abAB]\h{2}\\u[dD][c-fC-F]\h{2}|(u[dD][89a-fA-F]\h{2})|.)/m.freeze

  # A surrogate with no partner has no UTF-8 form and reads as U+FFFD.
  def parse_json(text)
    parsed = JSON.parse(text.gsub(ESCAPED) { $1 ? '\ufffd' : $& })
    return parsed if JSON_TEXT.match?(text.b)

    raise JSON::ParserError, 'a comment, or an escape JSON does not define'
  end

  # The first closed string literal, quotes included, holding a \u escape
  # for a surrogate that is not half of an escaped pair. Read by byte: no
  # byte of a multibyte character is a quote or a backslash.
  def unpaired_surrogate(text)
    start = nil
    unpaired = false
    i = 0
    while i < text.bytesize
      byte = text.getbyte(i)
      if start.nil?
        if 0x22 == byte
          start = i
          unpaired = false
        end
      elsif 0x22 == byte
        return text.byteslice(start, i + 1 - start) if unpaired

        start = nil
      elsif 0x5C == byte
        unit = escaped_unit(text, i)
        if high_surrogate?(unit) && low_surrogate?(escaped_unit(text, i + 6))
          i += 11
        elsif high_surrogate?(unit) || low_surrogate?(unit)
          unpaired = true
          i += 5
        else
          i += 1
        end
      end
      i += 1
    end
    nil
  end

  def escaped_unit(text, at)
    return -1 unless 0x5C == text.getbyte(at) && 0x75 == text.getbyte(at + 1)

    digits = text.byteslice(at + 2, 4).to_s.b
    digits.match?(/\A\h{4}\z/) ? digits.to_i(16) : -1
  end

  def high_surrogate?(unit)
    unit.between?(0xD800, 0xDBFF)
  end

  def low_surrogate?(unit)
    unit.between?(0xDC00, 0xDFFF)
  end

  # Which side of the review boundary the config came from
  # (design station.md 6.3).
  #
  # `package` and `export` are honoured only from REPO-SCOPED config,
  # because a user-level file is outside the repo's review boundary and a
  # `package` key arriving from it names code to require. Everything else
  # in a user-level config still applies - this narrows one key rather
  # than distrusting the file.
  def config_scope(from = nil)
    file = find_config_file(from)
    return 'none' if file.nil?

    home = File.join(Dir.home, '.voxgig', 'station.json')
    file == home ? 'user' : 'repo'
  end

  # Profile selection: VOXGIG_STATION_PROFILE, else the open() option,
  # else 'default' (design station.md 3.5 - env vars rank above
  # station.json but below open() opts; profile NAME selection follows
  # the same order with open() opts winning).
  def select_profile(opt_profile = nil)
    return opt_profile if !opt_profile.nil? && '' != opt_profile

    env = ENV.fetch('VOXGIG_STATION_PROFILE', nil)
    return env if !env.nil? && '' != env

    'default'
  end

  # The api half of a ref is the substring before the first `$`, and an
  # untagged ref IS an api slug (design 3.4). LEXICAL, and that is the
  # point: under the old free-form identity which api an instance used
  # was itself a merged value, so a port that got the phasing wrong
  # silently picked another api's defaults.
  def refapi(ref)
    ref = ref.to_s
    at = ref.index('$')
    at.nil? ? ref : ref[0...at]
  end

  # §3.3: a block merges shallow, one key at a time, and plugin merges
  # maps deeply unless the shape says otherwise. So every map-valued block
  # key replaces, and a test holds this list to the grammar.
  BLOCK_SHAPE = {
    'options' => { '$MERGE' => 'replace' },
    'policy' => { '$MERGE' => 'replace' },
    'agent' => { '$MERGE' => 'replace' },
    'feature' => { '$MERGE' => 'replace' },
  }.freeze

  def ladder_blocks(src)
    return nil unless src.is_a?(Hash)

    src.each_with_object({}) { |(k, v), out| out[k] = { 'options' => v } if v.is_a?(Hash) }
  end

  def sortedkeys(*maps)
    keys = []
    maps.each do |m|
      keys.concat(m.keys) if m.is_a?(Hash)
    end
    keys.uniq.sort
  end

  # Merge the base profile ('default') with the selected overlay, on
  # plugin's option ladder: each `api` block is a definition default and
  # each `sdk` block an instance, in the base and then in the overlay.
  #
  # Design 3.3's total order for the two block levels, lowest first:
  #
  #   base.api[<api>] + base.sdk[<ref>] + overlay.api[<api>] + overlay.sdk[<ref>]
  #
  # PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE FLAT
  # LEFT-TO-RIGHT MERGE. It must not be reorganized into "collapse each
  # namespace, then put instance over api" - that lets every instance
  # value beat every api value, so a production `api.stripe.policy` would
  # fail to override a default profile's `sdk.stripe$test.policy`,
  # silently keeping the wider allowlist in production.
  #
  # `secrets.providers` replaces wholesale, never merges (3.5, 5.2).
  def resolve_profile(config, profile_name)
    profiles = config.is_a?(Hash) && config['profiles'].is_a?(Hash) ? config['profiles'] : {}
    base = profiles['default'].is_a?(Hash) ? profiles['default'] : {}
    overlay = 'default' == profile_name ? {} : (profiles[profile_name].is_a?(Hash) ? profiles[profile_name] : {})

    providers = (providers_of(overlay) || providers_of(base) || [{ 'kind' => 'env' }])
                .map { |provider| text_values(provider) }

    # Plugin raises its own error on a key outside the ref grammar, and a
    # profile resolved without validation must still refuse it as station.
    faults = check_keys(config)
    raise StationError.new('station_instance_api', faults.join('; ')) unless faults.empty?

    pname = 'default' == profile_name ? '' : profile_name
    ladder = lambda do |ref, instances|
      VoxgigPlugin.resolve_options(
        'ref' => ref,
        'shape' => BLOCK_SHAPE,
        'profile' => pname,
        'doc' => {
          'default' => ladder_blocks(base['api']),
          'instance' => instances ? ladder_blocks(base['sdk']) : nil,
          'profile' => { pname => {
            'default' => ladder_blocks(overlay['api']),
            'instance' => instances ? ladder_blocks(overlay['sdk']) : nil,
          } },
        },
      )
    rescue VoxgigPlugin::PluginError => e
      raise StationError.new('station_instance_api', e.message), cause: nil
    end

    # The api-level defaults in effect for this profile. A REPORT, not an
    # input to the instance merge below.
    api = {}
    sortedkeys(base['api'], overlay['api']).each do |slug|
      api[slug] = ladder.call(slug, false)
    end

    # An api block declares no instance of its own (3.1), so the ref set
    # comes from the two `sdk` maps alone.
    sdk = {}
    sortedkeys(base['sdk'], overlay['sdk']).each do |ref|
      merged = ladder.call(ref, true)

      # Defaults are applied ONCE, to the fully merged instance. Had the
      # overlay block carried a synthesized `active` into the merge, a
      # one-key environment override would silently re-enable an
      # integration the base declared inactive.
      # BLOCK_DEFAULTS is shape.rb's table, read here at the SECOND of
      # its two moments (design 4.2): validate_config applies it BEFORE,
      # to every block, because a block with no present keys is an open
      # map; the resolver applies it AFTER, to the merged instance,
      # because an absent key must stay absent through the merge.
      BLOCK_DEFAULTS.each do |k, mk|
        merged[k] = mk.call unless merged.key?(k)
      end

      sdk[ref] = merged
    end

    checksecrets(sdk, profile_name)

    { 'name' => profile_name, 'providers' => providers, 'api' => api, 'sdk' => sdk }
  end

  # A configured secret name sekreto would reject is caught at profile
  # load, not first request (14 station_secret_name) - and then the
  # RESOLVED names are checked for uniqueness, because envtoken is lossy:
  # it collapses any run of non-alphanumerics to `_`, so `stripe$test`
  # and an untagged instance of a `stripe-test` api both derive
  # `stripe_test.apikey` and would silently share one credential.
  #
  # Two instances that EXPLICITLY name one secret are not a collision -
  # that is the shared-key case the api-level `secret` exists for. Both
  # positions count, the second derived as `.secret` (5.1).
  def checksecrets(sdk, profile_name)
    refs = sdk.keys.sort

    refs.each do |ref|
      secret = sdk[ref]['secret']
      check_secret(secret, 'profile "' + profile_name + '" sdk "' + ref + '": ') unless secret.nil?
    end

    # Every first name before any second, so a collision of first names
    # reads the same whatever the second names hold.
    seen = {}
    SECRET_ORDINALS.each_index do |index|
      refs.each do |ref|
        written = written_secret(sdk[ref]['secret'], index)
        derived = written.nil?
        name = written || secretname_default(ref, index)

        prior = seen[name]
        if !prior.nil? && (derived || prior[:derived])
          message = if prior[:ref] == ref
                      'profile "' + profile_name + '": instance "' + ref + '" resolves ' \
                        'both its credentials to secret name "' + name + '", so they ' \
                        'would be one value; name the second explicitly too, as a list (§5.1)'
                    else
                      'profile "' + profile_name + '": instances ' + credential_at(prior) +
                        ' and ' + credential_at(ref: ref, index: index) +
                        ' both resolve to secret name "' + name + '", so they would share ' \
                        'one credential; name it explicitly on each, or at the api level ' \
                        'to share it deliberately (§5.1)'
                    end
          raise StationError.new('station_secret_collision', message)
        end
        seen[name] = { ref: ref, index: index, derived: derived } if prior.nil?
      end
    end
  end

  def credential_at(at)
    '"' + at[:ref] + '"' + (at[:index].zero? ? '' : ' (second credential)')
  end

  def providers_of(profile)
    secrets = profile.is_a?(Hash) ? profile['secrets'] : nil
    return nil unless secrets.is_a?(Hash)

    p = secrets['providers']
    p.is_a?(Array) ? p : nil
  end

  # sekreto's memory store hands a value on as the config holds it, and a
  # credential is text. A nil is no value, and stays one.
  def text_values(provider)
    held = provider.is_a?(Hash) ? provider['values'] : nil
    return provider if !held.is_a?(Hash) || held.each_value.all? { |v| v.nil? || v.is_a?(String) }

    provider.merge('values' => held.transform_values { |v| v.nil? ? nil : string_text(v) })
  end

  # The block that governs an instance: its own, else its api's.
  def block_of(profile, ref)
    block = profile['sdk'][ref]
    block.nil? ? profile['api'][refapi(ref)] : block
  end

  # 3.5 for a named instance: the block's `options`, then its `base`
  # (steps 3-6), under the caller's options (step 9), per top-level key.
  def instance_options(block, opts = nil)
    block = {} unless block.is_a?(Hash)
    out = block['options'].is_a?(Hash) ? block['options'].dup : {}
    out['base'] = block['base'] unless block['base'].nil?
    out.merge(opts.is_a?(Hash) ? opts : {})
  end
end
