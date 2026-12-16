# frozen_string_literal: true

# The library's half of the wire (docs/design/station-attach.md), a port of
# typescript/src/attach.ts, which is canonical. The decisions are pure, so
# the corpus's `degrade`, `envelope` and `redact` sections run them as they
# are; proxylink.rb holds the link itself.

require 'json'
require 'openssl'
require 'uri'

require_relative 'error'
require_relative 'secrets'

module VoxgigStation
  module Attach
    PROTOCOL = '1'
    DEFAULT_URL = 'http://127.0.0.1:8299'

    # Milliseconds, as the canonical's are.
    PROBE_TIMEOUT = 1000
    ATTACH_WAIT = 3000
    CALL_TIMEOUT = 5000
    # The proxy's own upstream timeout is 30s; a relayed body may run past this.
    FORWARD_TIMEOUT = 35_000
    FLUSH_DELAY = 250
    QUEUE_MAX = 1000
    CLOSE_WAIT = 1000
    BACKOFF_MIN = 1000
    BACKOFF_MAX = 30_000
    # The proxy holds a long-poll for 25s by default.
    POLL_TIMEOUT = 35_000

    PROOF_RE = /\A[0-9a-f]{64}\z/.freeze
    DIGITS_RE = /\A[0-9]+\z/.freeze
    GEMSPEC_NAME_RE = /\A\w+\.name\s*=\s*(["'])(.+?)\1\s*\z/.freeze

    module_function

    def token_path
      File.join(Dir.home, '.voxgig', 'station', 'token')
    end

    def proof(token, nonce)
      OpenSSL::HMAC.hexdigest('SHA256', token.to_s.b, nonce.to_s.b)
    end

    # The literal `name` of the nearest gemspec up from the root, within its
    # repository, else the main script's file name. A gemspec is read, never run.
    def app_name(root, main = $PROGRAM_NAME)
      folder = File.expand_path(root.to_s)
      loop do
        name = gemspec_name(folder)
        return name unless name.nil?

        parent = File.dirname(folder)
        break if File.exist?(File.join(folder, '.git')) || parent == folder

        folder = parent
      end
      File.basename(main.to_s)
    end

    # Design 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.
    def discover(proxy, env)
      return proxy if 'auto' != proxy && 'require' != proxy

      !env.nil? && '' != env ? env : DEFAULT_URL
    end

    # station-attach.md 1: where the link starts, before any probe answers.
    def opening(proxy, env, token)
      return { 'link' => 'off' } if 'off' == proxy

      url = discover(proxy, env)
      if http_base(url).nil?
        return { 'link' => 'solo', 'url' => url,
                 'cause' => 'not found: "' + url.to_s + '" is not an http(s) URL' }
      end
      return { 'link' => 'probing', 'url' => url } if token

      { 'link' => 'solo', 'url' => url, 'cause' => 'not found' }
    end

    # station-attach.md 1: the probe carries a nonce for the proof, and no token.
    def probe_request(token, nonce)
      path = '/v1/health?nonce=' + nonce
      { 'method' => 'GET', 'path' => path, 'headers' => wire_headers(token, path, {}) }
    end

    # station-attach.md 1: the link after the probe's answer, or after none.
    def verdict(token, nonce, health)
      return { 'link' => 'solo', 'cause' => 'not found' } if health.nil?
      return { 'link' => 'solo', 'cause' => 'auth failed' } if [401, 403].include?(health['status'])

      failure = wire_error(health['body'])
      if !failure.nil? && 'station_protocol' == failure['code']
        return { 'link' => 'solo', 'cause' => 'protocol ' + PROTOCOL + ' not accepted' }
      end

      got = health['proof']
      got = '' unless got.is_a?(String)
      unless got.b.match?(PROOF_RE) &&
             OpenSSL.fixed_length_secure_compare(got, proof(token, nonce))
        return { 'link' => 'solo', 'cause' => 'proof-of-token failed' }
      end

      { 'link' => 'attached' }
    end

    # station-attach.md 1 and 4: how one operation goes, by the link's state.
    def route(proxy, link, rung, live)
      return { 'then' => live ? 'forward' : 'direct' } if 'attached' == link
      return { 'then' => 'direct' } if 'require' != proxy && !(live && 'R2' == rung)

      'probing' == link ? { 'then' => 'wait' } : { 'raise' => 'station_no_proxy' }
    end

    # station-attach.md 7: an operation the envelope cannot carry.
    def aside(proxy, rung)
      return { 'raise' => 'station_no_proxy' } if strict?(proxy, rung)

      { 'then' => 'direct', 'warn' => true }
    end

    # station-attach.md 5 and 6: what is left to do after a forward that did
    # not answer. The outcome is {'refused' => code} or {'lost' => {'delivered' => bool}}.
    def after(proxy, rung, attempt, outcome)
      strictly = strict?(proxy, rung)
      lost = outcome['lost']
      unless lost.nil?
        return { 'detach' => true, 'raise' => 'station_no_proxy' } if strictly

        return { 'detach' => true, 'then' => true == lost['delivered'] ? 'transport' : 'direct' }
      end
      code = outcome['refused']
      if 0 == attempt && %w[station_no_session station_grant_expired].include?(code)
        return { 'then' => 'renew' }
      end
      return { 'then' => 'transport' } if 'station_upstream' == code
      return { 'raise' => code } if VoxgigStation.known_code?(code)
      if %w[station_forward_invalid station_register_invalid].include?(code)
        return { 'raise' => 'station_protocol' }
      end
      return { 'detach' => true, 'raise' => 'station_no_proxy' } if strictly

      { 'detach' => true, 'then' => 'direct' }
    end

    # station-attach.md 6: under auto, a link that never attached is not probed again.
    def reprobes(proxy, ever)
      true == ever || 'require' == proxy
    end

    def next_backoff(wait)
      [wait * 2, BACKOFF_MAX].min
    end

    # station-attach.md 4 and 7: an attached operation's headers, and what
    # Station-Redact and Station-Credential carry.
    def placed(rung, url, headers, placeholder, value, carries = nil)
      headers = headers.is_a?(Hash) ? headers : {}
      urls = carried(carries, 'url')
      if 'R1' == rung
        sent = VoxgigStation.substitute(url, headers, placeholder, value)
        query = sent['url'] != url
        return { 'gap' => 'url' } if query && !urls

        names = redact_names(sent['headers'].reject { |name, text| text == headers[name] }.keys)
        return { 'headers' => sent['headers'], 'redact' => names, 'credential' => value } if query

        return { 'headers' => sent['headers'], 'redact' => names }
      end
      if 'R2' == rung && !urls &&
         VoxgigStation.substitute(url, nil, placeholder, "\u0000")['url'] != url
        return { 'gap' => 'url' }
      end

      { 'headers' => headers.dup, 'redact' => [] }
    end

    # station-attach.md 4: protocol 1's envelope, or nil for a body it cannot carry.
    def envelope_of(url, method, headers, body, carries = nil)
      sent = envelope_body(body, carried(carries, 'body'))
      return nil if sent.nil?

      {
        'url' => url,
        'method' => (method.nil? || '' == method ? 'GET' : method.to_s).upcase,
        'headers' => envelope_headers(headers.is_a?(Hash) ? headers : {}),
        'body' => sent,
      }
    end

    # station-attach.md 2: does the binding say the proxy carries this?
    def carried(carries, what)
      carries.is_a?(Array) && carries.include?(what)
    end

    # station-attach.md 4: the headers one POST /v1/forward adds.
    def forward_headers(session, instance, corr, grant, redact, credential = nil)
      headers = {
        'station-session' => session,
        'station-plugin' => instance,
        'content-type' => 'application/json',
      }
      headers['station-corr'] = corr if !corr.nil? && '' != corr
      headers['station-grant'] = grant unless grant.nil?
      names = redact_names(redact || [])
      headers['station-redact'] = names.join(', ') unless names.empty?
      headers['station-credential'] = VoxgigStation.encode_query_value(credential) unless credential.nil?
      headers
    end

    # Design 8.1: every call names the protocol, and all but the probe carry the token.
    def wire_headers(token, path, headers)
      out = (headers || {}).dup
      out['station-protocol'] = PROTOCOL
      out['authorization'] = 'Bearer ' + token.to_s unless path.start_with?('/v1/health')
      out
    end

    # station-attach.md 4 and 5: a forward's answer, from its flattened header pairs.
    def answer_of(raw, body)
      status_text = header(raw, 'station-status')
      if status_text.nil?
        failure = wire_error(body)
        return { 'lost' => { 'delivered' => true } } if failure.nil?

        return { 'refused' => failure['code'], 'message' => failure['message'] }
      end
      status = status_text.match?(DIGITS_RE) ? status_text.to_i : 0
      unless status.between?(200, 599)
        return { 'refused' => 'station_upstream',
                 'message' => 'upstream status ' + utf8(status_text) + ' cannot be carried' }
      end

      headers = []
      (0...(raw.length - 1)).step(2) do |i|
        name = raw[i].downcase
        headers << [name['station-up-'.length..], raw[i + 1]] if name.start_with?('station-up-')
      end
      { 'response' => { 'status' => status, 'headers' => headers,
                        'empty' => [204, 205, 304].include?(status) } }
    end

    def read_token
      text = File.read(token_path, mode: 'rb').force_encoding(Encoding::UTF_8)
      return nil unless text.valid_encoding?

      text = text.strip
      '' == text ? nil : text
    rescue SystemCallError, IOError
      nil
    end

    # R2 and `require` never send around the proxy.
    def strict?(proxy, rung)
      'require' == proxy || 'R2' == rung
    end

    def http_base(url)
      return nil unless url.is_a?(String)

      base = URI.parse(url)
      return nil unless base.is_a?(URI::HTTP) && !base.hostname.to_s.empty?
      return nil if !base.port.nil? && base.port > 65_535

      base
    rescue URI::Error, ArgumentError
      nil
    end

    # The proxy reads the names case-insensitively; one spelling and order
    # keeps ports alike.
    def redact_names(names)
      names.map { |name| name.to_s.downcase }.uniq.sort
    end

    # A Ruby string is the bytes the SDK's transport sends: a JSON string when
    # they are UTF-8, a byte order mark kept, else only base64.
    def envelope_body(body, bytes_carried)
      return '' if body.nil?
      return nil unless body.is_a?(String)

      text = body.b.force_encoding(Encoding::UTF_8)
      return text if text.valid_encoding?

      bytes_carried ? { 'base64' => [body.b].pack('m0') } : nil
    end

    # The proxy's client negotiates compression itself and hands back plain bytes.
    def envelope_headers(headers)
      out = {}
      headers.each do |name, value|
        next if value.nil? || 'accept-encoding' == name.to_s.downcase

        out[name.to_s] = value.is_a?(Array) ? value.map { |item| header_text(item) } : header_text(value)
      end
      out
    end

    # What String(value) gives in the canonical, for the values a header holds.
    def header_text(value)
      return value if value.is_a?(String)
      return 'null' if value.nil?
      if value.is_a?(Float) && value.finite? && value == value.floor && value.abs < 1e21
        return value.to_i.to_s
      end

      value.to_s
    end

    def gemspec_name(folder)
      Dir.glob('*.gemspec', base: folder).sort.each do |file|
        text = File.read(File.join(folder, file), mode: 'rb').force_encoding(Encoding::UTF_8)
        next unless text.valid_encoding?

        text.each_line do |line|
          found = GEMSPEC_NAME_RE.match(line.split('#', 2).first.strip)
          return found[2] unless found.nil?
        end
      rescue SystemCallError, IOError
        next
      end
      nil
    end

    def header(raw, name)
      (0...(raw.length - 1)).step(2) do |i|
        return raw[i + 1] if raw[i].downcase == name
      end
      nil
    end

    def utf8(text)
      text.to_s.b.force_encoding(Encoding::UTF_8).scrub
    end

    def wire_error(body)
      return nil if body.nil?

      parsed = JSON.parse(utf8(body))
      failure = parsed.is_a?(Hash) ? parsed['error'] : nil
      return nil unless failure.is_a?(Hash) && failure['code'].is_a?(String)

      message = failure['message']
      { 'code' => failure['code'], 'message' => message.is_a?(String) ? message : '' }
    rescue JSON::ParserError
      nil
    end
  end
end
