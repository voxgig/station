# frozen_string_literal: true

# The secret broker (design station.md 5): sekreto resolves, station
# places. The broker holds resolved values privately - they never enter
# options, events, or captures; the SDK sees only the placeholder.
#
# A port of typescript/src/secrets.ts, which is canonical.

require 'voxgig_sekreto'
require 'voxgig_sekreto/plugins'

require_relative 'error'

module VoxgigStation
  HEXPAIR_RE = /\A[0-9A-Fa-f]{2}\z/.freeze

  module_function

  # Keyed by INSTANCE (design station.md 7.2). Two live instances of one
  # api MUST have distinct placeholders or the injection seam cannot tell
  # which credential a header wants. For an untagged instance this is the
  # api slug, so the single-instance case is unchanged.
  def placeholder_for(name)
    '[station:' + name.to_s + ']'
  end

  # A Basic credential's one value: the Base64 of the first, a colon and the second.
  def basic_composite(first, second)
    [first + ':' + second].pack('m0')
  end

  # Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX.
  def encode_query_value(value)
    value.to_s.b.gsub(/[^A-Za-z0-9\-._~]/n) { |c| format('%%%02X', c.ord) }
      .force_encoding(Encoding::UTF_8)
  end

  def query_match_at(text, at, stop, placeholder)
    i = at
    placeholder.each_char do |ch|
      if i < stop && text[i] == ch
        i += 1
      elsif i + 3 <= stop && '%' == text[i] && HEXPAIR_RE.match?(text[i + 1, 2]) &&
            text[i + 1, 2].to_i(16) == ch.ord
        i += 3
      else
        return -1
      end
    end
    i - at
  end

  # The placeholder becomes the value in header values and in the URL query,
  # where an SDK percent-encodes it (any hex case) and the value is encoded in
  # turn. The path and fragment are never touched; the headers are a copy.
  def substitute(url, headers, placeholder, value)
    out = headers.is_a?(Hash) ? headers.dup : {}
    return { 'url' => url, 'headers' => out } if '' == placeholder

    out.each do |h, v|
      out[h] = v.split(placeholder, -1).join(value) if v.is_a?(String) && v.include?(placeholder)
    end

    q = url.index('?')
    hash_at = url.index('#')
    return { 'url' => url, 'headers' => out } if q.nil? || (!hash_at.nil? && hash_at < q)

    stop = hash_at.nil? ? url.length : hash_at
    encoded = encode_query_value(value)
    query = +''
    i = q + 1
    while i < stop
      n = query_match_at(url, i, stop, placeholder)
      if n.positive?
        query << encoded
        i += n
      else
        query << url[i]
        i += 1
      end
    end
    { 'url' => url[0..q] + query + url[stop..], 'headers' => out }
  end

  # Whether the placeholder is where `substitute` would find it.
  def holds(url, headers, placeholder)
    return false if '' == placeholder
    return true if headers.is_a?(Hash) && headers.each_value.any? { |v| v.is_a?(String) && v.include?(placeholder) }

    q = url.index('?')
    hash_at = url.index('#')
    return false if q.nil? || (!hash_at.nil? && hash_at < q)

    stop = hash_at.nil? ? url.length : hash_at
    ((q + 1)...stop).any? { |i| query_match_at(url, i, stop, placeholder).positive? }
  end

  # The placeholder where the SDK placed no credential, by the proxy's rules
  # (`fillCredential`): a request that holds one keeps what it holds. The
  # headers are a copy.
  def fill(place, placeholder, url, defurl, headers)
    out = headers.is_a?(Hash) ? headers.dup : {}
    filled = { 'url' => url, 'headers' => out }
    filled['defurl'] = defurl unless defurl.nil?
    if !place.is_a?(Hash) || holds(url, out, placeholder) ||
       (defurl.is_a?(String) && holds(defurl, nil, placeholder))
      return filled
    end

    if 'query' == place['in']
      filled['url'] = fill_query(url, place['name'], placeholder)
      filled['defurl'] = fill_query(defurl, place['name'], placeholder) if defurl.is_a?(String)
      return filled
    end

    if 'cookie' == place['in']
      pair = place['name'] + '=' + placeholder
      at = out.keys.find { |h| 'cookie' == h.to_s.downcase }
      if at.nil?
        out['cookie'] = pair
        return filled
      end
      jar = out[at].is_a?(String) ? out[at] : ''
      return filled if jar.split(';').any? { |c| c.strip.split('=', -1).fetch(0, '') == place['name'] }

      out[at] = '' == jar ? pair : jar + '; ' + pair
      return filled
    end

    name = place['name'].downcase
    same = out.keys.select { |h| name == h.to_s.downcase }
    return filled if same.any? { |h| out[h].is_a?(String) && '' != out[h] }

    same.each { |h| out.delete(h) }
    out[name] = '' == place['prefix'] ? placeholder : place['prefix'] + ' ' + placeholder
    filled
  end

  # A URL holding a parameter of that name, as a form decoder reads it, keeps it.
  def fill_query(url, name, placeholder)
    hash_at = url.index('#')
    stop = hash_at.nil? ? url.length : hash_at
    q = url[0, stop].index('?')
    unless q.nil?
      url[(q + 1)...stop].split('&', -1).each do |pair|
        cut = pair.index('=')
        return url if name == form_decode(cut.nil? ? pair : pair[0, cut])
      end
    end
    sep = if q.nil?
            '?'
          else
            q == stop - 1 ? '' : '&'
          end
    url[0, stop] + sep + encode_query_value(name) + '=' + encode_query_value(placeholder) + url[stop..]
  end

  # A key with a malformed escape names no parameter, as Go's ParseQuery skips it.
  def form_decode(text)
    return nil if text.match?(/%(?![0-9A-Fa-f]{2})/)

    out = text.b.tr('+', ' ').gsub(/%([0-9A-Fa-f]{2})/n) { [Regexp.last_match(1).hex].pack('C') }
    out.force_encoding(Encoding::UTF_8)
    out.valid_encoding? ? out : nil
  end

  # Every form of every value is matched against the original text and the
  # union of the matches redacted, so no replacement can hide another form.
  # Bytes, not characters: indexing a multibyte string by character is linear.
  def redact_values(text, values)
    forms = values.map(&:to_s).reject(&:empty?).flat_map { |v| [v.b, encode_query_value(v).b] }.uniq
    bytes = text.b
    reach = lambda do |at|
      forms.reduce(at) do |stop, form|
        size = form.bytesize
        at + size > stop && bytes.byteslice(at, size) == form ? at + size : stop
      end
    end

    out = String.new(encoding: Encoding::BINARY)
    copied = 0
    at = 0
    while at < bytes.bytesize
      stop = reach.call(at)
      if stop == at
        at += 1
        next
      end
      j = at + 1
      while j < stop
        stop = [stop, reach.call(j)].max
        j += 1
      end
      out << bytes.byteslice(copied, at - copied) << '[redacted]'
      copied = at = stop
    end
    (out << bytes.byteslice(copied, bytes.bytesize - copied)).force_encoding(text.encoding)
  end

  class SecretBroker
    def initialize(providers)
      # Plugins::ALL, because the profile, not station, chooses the chain:
      # sekreto keeps every kind but dotenv/env/file/memory behind a plugin
      # definition the caller passes in, so without it a profile naming
      # hashicorp or minivault fails at open() with "unknown provider kind".
      # The broker's cache is the only one, so refresh reaches a lookup in
      # flight.
      @sekreto = VoxgigSekreto::Sekreto.new('plugins' => VoxgigSekreto::Plugins::ALL,
                                            'providers' => providers, 'cache' => false)
      # Resident credentials construction took out, by instance and
      # position (design station.md 3.6).
      @overrides = {}
      @cache = {}
      @refreshes = 0
      # Every value this broker ever held, for the exact-value scrub.
      @held = []
      @mutex = Mutex.new
    end

    def hoist(instance, value, index = 0)
      @mutex.synchronize do
        held = (@overrides[instance] ||= [])
        held[index] = value
      end
      hold(value)
    end

    def hoisted?(instance, index = 0)
      @mutex.synchronize { !(@overrides[instance] || [])[index].nil? }
    end

    # A value the scrub keeps out of events and errors, never placed.
    def hold(value)
      return unless value.is_a?(String) && '' != value

      @mutex.synchronize { @held << value unless @held.include?(value) }
    end

    # Resolve the value for a plugin's secret name. Misses and store
    # errors keep sekreto's distinction (design station.md 5.2): a miss
    # is station_secret_no_value, a store that could not answer is
    # station_secret_error with sekreto's message intact - and never a
    # retry against a weaker store (sekreto owns the chain).
    # OVERRIDES ARE KEYED BY INSTANCE; THE RESOLUTION CACHE IS KEYED BY
    # SECRET NAME (design station.md 5.3). A hoisted credential belongs
    # to the one instance it was resident in, but a resolved VALUE
    # belongs to the NAME it was resolved for - so several instances
    # sharing one api-level `secret` cost one lookup rather than one
    # each, and every client an auto-tagged create() produces shares the
    # declared instance's entry instead of re-resolving per request.
    #
    # Keying the cache by instance instead is the defect this replaces:
    # at 26 instances over 20 apis it turns one store round-trip into 26.
    def value(instance, name, index = 0)
      refreshes = @mutex.synchronize do
        override = (@overrides[instance] || [])[index]
        return override unless override.nil?

        cached = @cache[name]
        return cached unless cached.nil?

        @refreshes
      end

      begin
        value = @sekreto.get(name)
      rescue StandardError => e
        if e.is_a?(VoxgigSekreto::SekretoError) && e.message.include?('unknown secret')
          raise StationError.new('station_secret_no_value',
            'no store had "' + name + '" for plugin "' + instance.to_s + '"')
        end
        raise StationError.new('station_secret_error', e.message.to_s)
      end

      @mutex.synchronize { @cache[name] = value if refreshes == @refreshes }
      hold(value)
      value
    end

    # Exact-value scrub, deliberately WITHOUT sekreto's four-character
    # readability floor (design station.md 7 as revised): on boundaries
    # where the promise is absolute, every held value is scrubbed
    # whatever its length. sekreto's own redact() runs after, covering
    # values resolved by the underlying instance that station never held;
    # run first, its raw-value replacement could split an encoded form.
    # Held values stay out of inspect, and of pp, which defers to it.
    def inspect
      "#<#{self.class.name}>"
    end

    def scrub(text)
      held = @mutex.synchronize { @held.dup }
      @sekreto.redact(VoxgigStation.redact_values(text.to_s, held))
    end

    # Drop caches so the next resolve asks the stores again (rotation
    # support rides on sekreto's refresh, design station.md 5.3).
    def refresh
      @sekreto.refresh if @sekreto.respond_to?(:refresh)
      @mutex.synchronize do
        @refreshes += 1
        @cache.clear
      end
    end
  end
end
