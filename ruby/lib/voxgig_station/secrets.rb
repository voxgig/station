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
      # Values hoisted by adopt() from resident options apikey
      # (design station.md 3.1).
      @overrides = {}
      @cache = {}
      @refreshes = 0
      # Every value this broker ever held, for the exact-value scrub.
      @held = []
      @mutex = Mutex.new
    end

    def hoist(instance, value)
      @mutex.synchronize do
        @overrides[instance] = value
        @held << value
      end
    end

    def hoisted?(instance)
      @mutex.synchronize { @overrides.key?(instance) }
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
    def value(instance, name)
      refreshes = @mutex.synchronize do
        override = @overrides[instance]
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

      @mutex.synchronize do
        @cache[name] = value if refreshes == @refreshes
        @held << value
      end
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
