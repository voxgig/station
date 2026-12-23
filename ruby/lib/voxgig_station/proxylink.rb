# frozen_string_literal: true

# The link to the local proxy, a port of ProxyLink in typescript/src/attach.ts.
# One mutex stands in for the canonical's single thread; a warning waits for
# its release, as the event it emits comes back through the buffer's tap. Each
# call has a connection of its own, not Net::HTTP's, so its deadline holds the
# one socket the answer is read from, and the wire carries no unnamed header.

require 'io/wait'
require 'json'
require 'openssl'
require 'securerandom'
require 'socket'

begin
  require 'net/http/status'
rescue LoadError
  nil
end

require_relative 'attach'

module VoxgigStation
  # A body read as it goes. Every way of reading it passes one funnel, which
  # counts what it hands over, and its end, an error or close settles it,
  # once. A read pulls from the source only when it needs bytes.
  class StreamBody
    CHUNK = 65_536

    # An IO-like body the SDK's own transport handed over.
    class Inner
      def initialize(io)
        @io = io
      end

      def pull(max)
        @io.respond_to?(:readpartial) ? @io.readpartial(max) : @io.read(max)
      rescue EOFError
        nil
      end

      # Closing an IO ends a read another thread is waiting in.
      def cut
        if @io.is_a?(StreamBody)
          @io.cut
        elsif @io.respond_to?(:close)
          @io.close
        end
      end

      def close
        @io.close if @io.respond_to?(:close)
      end
    end

    def initialize(source, &settled)
      @source = source
      @settled = settled
      @reading = Mutex.new
      @mu = Mutex.new
      @buf = ''.b
      @ended = false
      @cut = false
      @closed = false
      @count = 0
      @done = false
    end

    def read(length = nil, outbuf = nil)
      raise ArgumentError, "negative length #{length} given" if !length.nil? && length.negative?

      into(outbuf, reading { length.nil? ? rest : some(length) })
    end

    def readpartial(maxlen, outbuf = nil)
      data = reading { maxlen.zero? ? ''.b : take(maxlen) }
      raise EOFError, 'end of file reached' if data.nil?

      into(outbuf, data)
    end
    alias sysread readpartial

    def gets(*args, chomp: false)
      sep, limit = line_args(args)
      got = reading { line(sep, limit) }
      chomp && !got.nil? && !sep.nil? ? got.chomp(sep.empty? ? "\n\n" : sep) : got
    end

    def readline(*args, **opts)
      gets(*args, **opts) || raise(EOFError, 'end of file reached')
    end

    def each_line(*args, **opts)
      return enum_for(:each_line, *args, **opts) unless block_given?

      while (got = gets(*args, **opts))
        yield got
      end
      self
    end
    alias each each_line

    def readlines(*args, **opts)
      each_line(*args, **opts).to_a
    end

    def getbyte
      reading { take(1) }&.getbyte(0)
    end

    def readbyte
      getbyte || raise(EOFError, 'end of file reached')
    end

    def each_byte
      return enum_for(:each_byte) unless block_given?

      while (byte = getbyte)
        yield byte
      end
      self
    end

    # As Net::HTTPResponse#read_body: the pieces as they arrive, or the rest.
    def read_body(dest = nil)
      unless block_given?
        data = read
        return dest.nil? ? data : dest << data
      end
      while (piece = reading { take(CHUNK) })
        yield piece
      end
      nil
    end

    def eof?
      reading { @buf.empty? && !fill }
    end
    alias eof eof?

    # A read waiting on the source ends first, so the close can take its turn.
    def close
      cut
      @reading.synchronize { @closed = true }
      finish
      release
      nil
    end

    def closed?
      @closed
    end

    def cut
      @cut = true
      @source.cut if @source.respond_to?(:cut)
    rescue StandardError
      nil
    end

    # Settles the event now, with the bytes handed over so far.
    def finish
      count = @mu.synchronize do
        next nil if @done

        @done = true
        @count
      end
      @settled&.call(count) unless count.nil?
    end

    private

    def reading
      @reading.synchronize do
        raise IOError, 'closed stream' if @closed

        yield
      end
    end

    def rest
      all = ''.b
      while (piece = take(CHUNK))
        all << piece
      end
      all
    end

    def some(length)
      return ''.b if length.zero?

      got = ''.b
      while got.bytesize < length
        piece = take(length - got.bytesize)
        break if piece.nil?

        got << piece
      end
      got.empty? ? nil : got
    end

    def line(sep, limit)
      return ''.b if 0 == limit
      return(limit.nil? ? (@buf.empty? && !fill ? nil : rest) : some(limit)) if sep.nil?

      sep = (sep.empty? ? "\n\n" : sep).b
      loop do
        at = @buf.index(sep)
        n = at.nil? ? nil : at + sep.bytesize
        n = limit if !limit.nil? && (n.nil? ? @buf.bytesize >= limit : n > limit)
        return deliver(n) unless n.nil?
        next if fill

        return @buf.empty? ? nil : deliver(@buf.bytesize)
      end
    end

    def line_args(args)
      case args.length
      when 0 then [$/ || "\n", nil]
      when 1 then args[0].is_a?(Integer) ? [$/ || "\n", args[0]] : [args[0], nil]
      else [args[0], args[1]]
      end
    end

    def take(max)
      return nil if @buf.empty? && !fill

      deliver([max, @buf.bytesize].min)
    end

    def deliver(size)
      data = @buf.slice!(0, size)
      @mu.synchronize { @count += data.bytesize }
      finish if @ended && @buf.empty?
      data
    end

    def fill
      return false if @ended

      begin
        piece = @source.pull(CHUNK)
      rescue StandardError
        finish
        release
        raise IOError, 'closed stream' if @cut

        raise
      end
      if @cut
        finish
        release
        raise IOError, 'closed stream'
      end
      unless piece.nil? || piece.empty?
        @buf << piece.b
        return true
      end
      @ended = true
      finish if @buf.empty?
      release
      false
    end

    def release
      @source.close if @source.respond_to?(:close)
    rescue StandardError
      nil
    end

    def into(outbuf, data)
      return data if outbuf.nil?

      outbuf.replace(data || '')
      data.nil? ? nil : outbuf
    end
  end

  class ProxyLink
    # The deadline passed before the answer was whole.
    class TimedOut < StandardError
      def initialize(msg = 'timed out')
        super
      end
    end

    # The answer ended before its framing said it would.
    class CutShort < StandardError
      def initialize(msg = 'answer cut short')
        super
      end
    end

    class Broken < StandardError; end

    Session = Struct.new(:id, :ref, :instance, :binding, :at, :poll) do
      def unfollow
        poll&.cancel
        self.poll = nil
      end
    end

    # A held long-poll: its exchange watches for a cancel, as for a caller's.
    class Poll
      def initialize
        @cancelled = false
      end

      def cancel
        @cancelled = true
      end

      def cancelled?
        @cancelled
      end
    end

    # Refused before a byte left the process, so a direct send cannot repeat it.
    UNDELIVERED = [Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH,
                   Errno::EADDRNOTAVAIL].freeze

    PHRASES = defined?(Net::HTTP::STATUS_CODES) ? Net::HTTP::STATUS_CODES : {}.freeze

    TIMEOUTS = [TimedOut, Errno::ETIMEDOUT, (IO::TimeoutError if defined?(IO::TimeoutError))].compact.freeze

    def self.mono
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def self.signalled?(signal)
      signal.respond_to?(:call) && true == signal.call
    rescue StandardError
      false
    end

    class Pending
      def initialize
        @mu = Mutex.new
        @cv = ConditionVariable.new
        @done = false
        @value = nil
      end

      def settle(value)
        @mu.synchronize do
          next if @done

          @value = value
          @done = true
          @cv.broadcast
        end
      end

      def wait
        @mu.synchronize do
          @cv.wait(@mu) until @done
          @value
        end
      end

      def within(ms, otherwise)
        stop = ProxyLink.mono + ms / 1000.0
        @mu.synchronize do
          until @done
            left = stop - ProxyLink.mono
            break if left <= 0

            @cv.wait(@mu, left)
          end
          @done ? @value : otherwise
        end
      end
    end

    # Shutting the held socket down is what ends a read already blocked on
    # it; the exchange that owns the socket closes it.
    class Deadline
      POLL = 0.02

      def initialize(timeout, signal)
        @at = ProxyLink.mono + timeout / 1000.0
        @signal = signal
        @mu = Mutex.new
        @cv = ConditionVariable.new
        @sock = nil
        @fired = false
        @aborted = false
        @stopped = false
        Thread.new { watch }
      end

      def left
        @at - ProxyLink.mono
      end

      def fired?
        @mu.synchronize { @fired }
      end

      def hold(sock)
        late = @mu.synchronize do
          @sock = sock
          @fired || @aborted
        end
        return unless late

        Deadline.shut(sock)
        raise TimedOut
      end

      def stop
        @mu.synchronize do
          @stopped = true
          @cv.signal
        end
      end

      def self.shut(sock)
        sock.shutdown(Socket::SHUT_RDWR)
      rescue StandardError
        nil
      end

      private

      def watch
        Thread.current.report_on_exception = false
        sock = @mu.synchronize do
          until @stopped
            # Read once a turn: a wait of a time read later could be negative.
            rest = left
            if rest <= 0
              @fired = true
              break @sock
            end
            if ProxyLink.signalled?(@signal)
              @aborted = true
              break @sock
            end
            @cv.wait(@mu, @signal.nil? ? rest : [rest, POLL].min)
          end
        end
        Deadline.shut(sock) unless sock.nil?
      end
    end

    # One call: its own connection, the request, and the answer's framing.
    class Exchange
      HEAD_MAX = 65_536
      READ = 16_384

      attr_reader :status, :pairs, :deadline

      def self.start(base, tls, method, path, headers, body, timeout, signal = nil)
        ex = new(timeout, signal)
        ex.guard do
          ex.send_request(base, tls, method, path, headers, body)
          ex.read_head(method)
        end
        ex
      end

      def initialize(timeout, signal)
        @deadline = Deadline.new(timeout, signal)
        @idle = timeout / 1000.0
        @tcp = nil
        @sock = nil
        @buf = ''.b
        @framing = :close
        @left = 0
        @done = false
        @status = 0
        @pairs = []
      end

      # A failure closes the connection; one after the deadline fired is a timeout.
      def guard
        yield
      rescue StandardError
        close
        raise TimedOut if @deadline.fired?

        raise
      end

      def send_request(base, tls, method, path, headers, body)
        left = @deadline.left
        raise TimedOut unless left.positive?

        @tcp = Socket.tcp(base.hostname, base.port, connect_timeout: left, resolv_timeout: left)
        @deadline.hold(@tcp)
        @sock = 'https' == base.scheme ? secure(base, tls) : @tcp
        @sock.write(request(base, method, path, headers, body))
      end

      def read_head(method)
        loop do
          at = @buf.index("\r\n\r\n".b)
          if at.nil?
            raise Broken, 'answer head too long' if @buf.bytesize > HEAD_MAX
            raise CutShort unless fill

            next
          end
          parse(@buf.slice!(0, at + 4))
          break unless @status.between?(100, 199)
        end
        frame(method)
      end

      # The next bytes of the body, or nil at its end.
      def pull(max)
        guard do
          next nil if @done

          data = case @framing
                 when :length then take([max, @left].min).tap { |got| @left -= got.bytesize }
                 when :chunked then chunk(max)
                 else @buf.empty? && !fill ? nil : @buf.slice!(0, max)
                 end
          close if data.nil? || (:length == @framing && @left.zero?)
          raise TimedOut if data.nil? && @deadline.fired?

          data
        end
      end

      def read_whole
        out = ''.b
        while (data = pull(READ))
          out << data
        end
        out
      ensure
        close
      end

      def cut
        Deadline.shut(@tcp) unless @tcp.nil?
      end

      def close
        @done = true
        @deadline.stop
        [@sock, @tcp].each do |sock|
          sock&.close
        rescue StandardError
          nil
        end
      end

      def closed?
        @done && (@tcp.nil? || @tcp.closed?)
      end

      private

      def secure(base, tls)
        ssl = OpenSSL::SSL::SSLSocket.new(@tcp, tls)
        ssl.sync_close = true
        ssl.hostname = base.hostname unless base.hostname.match?(/\A[\d.]+\z|:/)
        ssl.connect
        ssl.post_connection_check(base.hostname)
        ssl
      end

      def request(base, method, path, headers, body)
        host = base.host.to_s
        host += ':' + base.port.to_s if base.port != base.default_port
        lines = ["#{method} #{base.path.to_s.sub(%r{/+\z}, '')}#{path} HTTP/1.1", "host: #{host}"]
        headers.each { |name, value| lines << field(name).b + ': '.b + field(value).b }
        lines << 'content-length: ' + body.bytesize.to_s unless body.nil?
        lines << 'connection: close'
        (lines.map(&:b).join("\r\n") + "\r\n\r\n").b + body.to_s.b
      end

      def field(text)
        text = text.to_s
        raise ArgumentError, 'a header holds a line break' if text.b.match?(/[\r\n\0]/n)

        text
      end

      def parse(head)
        lines = head.split("\r\n".b)
        found = %r{\AHTTP/\d\.\d (\d{3})}n.match(lines.shift.to_s)
        raise Broken, 'not an HTTP answer' if found.nil?

        @status = found[1].to_i
        @pairs = []
        lines.each do |one|
          name, value = one.split(':'.b, 2)
          raise Broken, 'a malformed header' if value.nil? || name.strip.empty?

          @pairs << text(name.strip) << text(value.strip)
        end
      end

      def text(bytes)
        utf8 = bytes.dup.force_encoding(Encoding::UTF_8)
        utf8.valid_encoding? ? utf8 : bytes
      end

      def frame(method)
        coding = Attach.header(@pairs, 'transfer-encoding')
        length = Attach.header(@pairs, 'content-length')
        if 'HEAD' == method || [204, 304].include?(@status)
          close
        elsif !coding.nil? && 'chunked' == coding.downcase.split(',').last.to_s.strip
          @framing = :chunked
          @left = nil
        elsif !length.nil?
          raise Broken, 'a malformed content-length' unless length.b.match?(/\A\d+\z/n)

          @framing = :length
          @left = length.to_i
          close if @left.zero?
        end
      end

      def chunk(max)
        if @left.nil? || @left.zero?
          crlf unless @left.nil?
          size = crlf.split(';'.b, 2).first.strip
          raise Broken, 'a malformed chunk size' unless size.match?(/\A\h+\z/n)

          @left = size.to_i(16)
          if @left.zero?
            loop { break if crlf.empty? }
            return nil
          end
        end
        data = take([max, @left].min)
        @left -= data.bytesize
        data
      end

      def crlf
        loop do
          at = @buf.index("\r\n".b)
          return @buf.slice!(0, at + 2)[0, at] unless at.nil?
          raise Broken, 'answer line too long' if @buf.bytesize > HEAD_MAX
          raise CutShort unless fill
        end
      end

      def take(max)
        raise CutShort if @buf.empty? && !fill

        @buf.slice!(0, max)
      end

      # A relayed body outlives the deadline, so each read has a bound too.
      def fill
        loop do
          got = @sock.read_nonblock(READ, exception: false)
          return false if got.nil?
          unless got.is_a?(Symbol)
            @buf << got
            return true
          end
          ready = :wait_writable == got ? @tcp.wait_writable(@idle) : @tcp.wait_readable(@idle)
          raise TimedOut if ready.nil?
        end
      end
    end

    attr_reader :url

    def initialize(proxy, warn, app = '')
      @mu = Mutex.new
      @warns = []
      @warn = warn
      @app = app
      @mode = 'require' == proxy ? 'require' : 'auto'
      @state = 'probing'
      @cause = ''
      @probing = nil
      @ever = false
      @next_probe = 0.0
      @backoff = Attach::BACKOFF_MIN
      @known = {}
      @sessions = {}
      @registering = {}
      @queue = []
      @drops = 0
      @flushing = nil
      @closing = false
      @flush_timer = nil
      @beat = nil
      @beat_every = 0
      @tls = nil

      locked do
        @token = Attach.read_token
        start = Attach.opening(proxy, ENV.fetch('VOXGIG_STATION_URL', nil), !@token.nil?)
        @url = 'off' == start['link'] ? '' : start['url']
        @base = Attach.http_base(@url)
        if 'off' == start['link']
          @state = 'closed'
        elsif 'solo' == start['link']
          solo_locked(start['cause'])
        else
          probe_locked
        end
      end
    end

    # The state route() reads; a probe that outlived its wait counts as
    # failed once settled.
    def link_state(settled = false)
      locked do
        next 'solo' if 'closed' == @state || (settled && 'probing' == @state)

        @state
      end
    end

    def attached?
      locked { 'attached' == @state }
    end

    def current_cause
      locked { @cause }
    end

    # Attached within the wait? A probe that already failed answers at once.
    def attached(wait)
      probing = nil
      now = locked do
        maybe_reprobe_locked
        probing = @probing
        'attached' == @state
      end
      return true if now
      return false if probing.nil?

      true == probing.within(wait, false)
    end

    # An instance to register once attached; registering starts now if it is.
    def bind(ref, descriptor, instance = nil)
      locked do
        @known[ref] = { 'descriptor' => descriptor, 'instance' => instance.nil? ? ref : instance }
        session_start_locked(ref) if 'attached' == @state
      end
    end

    # A lost proxy is probed again, with backoff, without making anyone wait.
    def poke
      locked { maybe_reprobe_locked }
    end

    def session(ref, wait = Attach::ATTACH_WAIT)
      registering = nil
      have = locked do
        found = @sessions[ref]
        registering = session_start_locked(ref) if found.nil?
        found
      end
      have.nil? ? registering.within(wait, nil) : have
    end

    # A fresh session and grant: a grant renews only by re-registering.
    def renew(ref)
      old = locked do
        gone = @sessions.delete(ref)
        gone&.unfollow
        gone
      end
      spawn { end_session(old.id) } unless old.nil?
      session(ref)
    end

    def ageing(sess)
      ttl = sess.binding['grantTtlSeconds']
      !ttl.nil? && ttl.positive? && ProxyLink.mono - sess.at > ttl * 2 / 3.0
    end

    # Lost after attaching (station.md 14): solo now, and probe again with backoff.
    def lose(cause)
      locked { lose_locked(cause) }
    end

    def queue_event(event, ref)
      locked do
        next if 'closed' == @state
        next if 'solo' == @state && !Attach.reprobes(@mode, @ever)

        line = event_line(event)
        next if line.nil?

        @queue << [line, ref]
        while @queue.length > Attach::QUEUE_MAX
          @queue.shift
          @drops += 1
        end
        schedule_flush_locked
      end
    end

    def status
      locked do
        out = { 'url' => @url, 'state' => @state }
        out['cause'] = @cause unless '' == @cause
        out['sessions'] = @sessions.values.map do |sess|
          { 'instance' => sess.ref, 'state' => sess.binding['state'],
            'resolve' => sess.binding['resolve'] }
        end.sort_by { |row| row['instance'] }
        out['events'] = { 'queued' => @queue.length, 'dropped' => @drops }
        out
      end
    end

    def close
      was = locked do
        next nil if 'closed' == @state

        @closing = true
        stop_timers_locked
        @sessions.each_value(&:unfollow)
        @state
      end
      return if was.nil?

      if 'attached' == was
        done = Pending.new
        spawn do
          flush
          registering = locked { @registering.values }
          each_session { |sid| end_session(sid) }
          # A registration still in flight ends its own session.
          registering.each(&:wait)
        ensure
          done.settle(true)
        end
        done.within(Attach::CLOSE_WAIT, false)
      end
      locked do
        @state = 'closed'
        @sessions = {}
      end
    end

    # One operation through POST /v1/forward. The outcome is one of
    # {'response', 'status'}, {'refused', 'message'}, {'lost', 'message'},
    # {'aborted'} by the caller's signal, or {'failed'} reading a relayed body.
    def forward(sess, corr, env, grant: nil, redact: nil, credential: nil, signal: nil, streams: false)
      return { 'aborted' => true } if ProxyLink.signalled?(signal)

      begin
        body = VoxgigStation.json_text(env)
      rescue StandardError => e
        return { 'failed' => e }
      end
      headers = Attach.forward_headers(sess.id, sess.instance, corr, grant, redact, credential)
      begin
        ex = start_exchange('POST', '/v1/forward', headers, body, Attach::FORWARD_TIMEOUT, signal)
      rescue StandardError => e
        return unanswered(e, signal)
      end

      raw = ex.pairs
      if Attach.header(raw, 'station-status').nil?
        begin
          text = ex.read_whole
        rescue StandardError => e
          return unanswered(e, signal)
        end
        answer = Attach.answer_of(raw, text)
        return answer unless answer.key?('lost')

        return { 'lost' => { 'delivered' => true },
                 'message' => 'proxy answered ' + ex.status.to_s + ' without an upstream status' }
      end

      # A relayed body may outlast the deadline.
      ex.deadline.stop
      answer = Attach.answer_of(raw, nil)
      if answer.key?('refused')
        ex.close
        return answer
      end
      status = answer['response']['status']
      upheaders = header_map(answer['response']['headers'])
      if answer['response']['empty']
        ex.close
        return { 'response' => fetched(status, upheaders, nil), 'status' => status }
      end
      if streams && status < 400
        return { 'status' => status,
                 'response' => { 'status' => status, 'statusText' => phrase(status),
                                 'headers' => upheaders, 'body' => StreamBody.new(ex) } }
      end
      begin
        text = ex.read_whole
      rescue StandardError => e
        return { 'aborted' => true } if ProxyLink.signalled?(signal)

        return { 'failed' => e }
      end
      { 'response' => fetched(status, upheaders, text), 'status' => status }
    end

    private

    def locked
      warns = []
      begin
        @mu.synchronize do
          yield
        ensure
          warns = @warns
          @warns = []
        end
      ensure
        warns.each { |cause| @warn.call(cause) }
      end
    end

    def spawn
      Thread.new do
        Thread.current.report_on_exception = false
        yield
      rescue StandardError
        nil
      end
    end

    def parallel(calls)
      return calls[0].call if 1 == calls.length

      calls.map { |call| spawn { call.call } }.each(&:join)
    end

    def lose_locked(cause)
      return unless 'attached' == @state

      @sessions.each_value(&:unfollow)
      @sessions = {}
      @registering = {}
      solo_locked(cause)
    end

    def session_start_locked(ref)
      registering = @registering[ref]
      return registering unless registering.nil?

      registering = Pending.new
      @registering[ref] = registering
      spawn do
        sess = nil
        begin
          sess = register(ref, registering)
        ensure
          locked { settled_locked(ref, registering) }
          registering.settle(sess)
        end
      end
      registering
    end

    def settled_locked(ref, registering)
      @registering.delete(ref) if @registering[ref].equal?(registering)
    end

    def solo_locked(cause)
      @state = 'solo'
      @cause = cause
      stop_timers_locked
      if Attach.reprobes(@mode, @ever)
        @next_probe = ProxyLink.mono + @backoff / 1000.0
        @backoff = Attach.next_backoff(@backoff)
      end
      @warns << cause
    end

    def maybe_reprobe_locked
      return if 'solo' != @state || @base.nil?
      return if !Attach.reprobes(@mode, @ever) || ProxyLink.mono < @next_probe

      # A proxy started since the last probe may have written the token, or a new one.
      @token = Attach.read_token
      return failed_locked('not found') if @token.nil?

      @state = 'probing'
      probe_locked
    end

    # Nothing the far end sends may break the probe: nobody waits on it under auto.
    def probe_locked
      probing = Pending.new
      @probing = probing
      token = @token
      spawn do
        ok = false
        begin
          ok = probe_once(token)
        rescue StandardError => e
          ok = locked { failed_locked('not found: ' + describe(e)) }
        ensure
          probing.settle(ok)
        end
      end
    end

    def probe_once(token)
      nonce = SecureRandom.hex(32)
      probe = Attach.probe_request(token, nonce)
      begin
        status, raw, body = ask(probe['method'], probe['path'], probe['headers'], nil, Attach::PROBE_TIMEOUT)
      rescue StandardError => e
        cause = Attach.verdict(token, nonce, nil)['cause']
        cause += ': ' + describe(e) unless undelivered?(e)
        return locked { failed_locked(cause) }
      end
      answer = Attach.verdict(token, nonce, { 'status' => status, 'body' => body,
                                              'proof' => Attach.header(raw, 'station-proof') })
      locked do
        next failed_locked(answer['cause']) if 'solo' == answer['link']
        next false if 'closed' == @state || @closing

        @state = 'attached'
        @cause = ''
        @ever = true
        @backoff = Attach::BACKOFF_MIN
        @known.each_key { |ref| session_start_locked(ref) }
        start_beat_locked
        schedule_flush_locked
        true
      end
    end

    def failed_locked(cause)
      solo_locked(cause) unless 'closed' == @state
      false
    end

    def register(ref, registering)
      attached, probing = locked { ['attached' == @state, @probing] }
      return nil if !attached && (probing.nil? || true != probing.wait)

      known = locked { @known[ref] }
      return nil if known.nil?

      begin
        body = VoxgigStation.json_text({
                                         'descriptor' => known['descriptor'],
                                         'process' => { 'pid' => Process.pid, 'lang' => 'ruby', 'app' => @app },
                                         'instance' => known['instance'],
                                       })
      rescue StandardError
        return nil
      end
      begin
        status, _raw, text = ask('POST', '/v1/register', { 'content-type' => 'application/json' },
                                  body, Attach::CALL_TIMEOUT)
      rescue StandardError => e
        lose('lost: ' + describe(e))
        return nil
      end
      parsed = parse_json(text)
      sid = parsed.is_a?(Hash) ? parsed['session'] : nil
      if 200 != status || !sid.is_a?(String)
        failure = Attach.wire_error(text)
        lose('register refused: ' + (failure.nil? ? 'status ' + status.to_s : failure['code']))
        return nil
      end
      own = []
      made = locked do
        if 'attached' != @state || @closing
          own = take_own_locked(ref) if 'attached' == @state
          next nil
        end

        sess = Session.new(sid, ref, known['instance'], binding_of(parsed['binding']), ProxyLink.mono)
        @sessions[ref] = sess
        # Settled with the session it publishes, so a renewal from here on
        # registers afresh.
        settled_locked(ref, registering)
        start_beat_locked
        schedule_flush_locked
        follow_locked(sess)
        sess
      end
      if made.nil?
        post(sid, own) unless own.empty?
        end_session(sid)
      end
      made
    end

    # Held open while the session lives: a version that moves registers the
    # instance again, and a poll that fails waits for the next heartbeat.
    def follow_locked(sess)
      version = sess.binding['version']
      return if @closing || 'attached' != @state || !sess.poll.nil? || version.nil? ||
                !@sessions[sess.ref].equal?(sess)

      poll = Poll.new
      sess.poll = poll
      path = '/v1/policy/' + escaped(sess.instance) + '?version=' + version_text(version)
      spawn do
        answered = nil
        begin
          ex = start_exchange('GET', path, {}, nil, Attach::POLL_TIMEOUT, -> { poll.cancelled? })
          status = ex.status
          parsed = parse_json(ex.read_whole)
          answered = parsed['version'] if 200 == status && parsed.is_a?(Hash) && parsed['version'].is_a?(Numeric)
        rescue StandardError
          nil
        end
        moved = locked do
          sess.poll = nil if sess.poll.equal?(poll)
          next false if answered.nil? || @closing || !@sessions[sess.ref].equal?(sess)
          next true if answered != version

          follow_locked(sess)
          false
        end
        renew(sess.ref) if moved
      end
    end

    def escaped(text)
      text.b.gsub(/[^A-Za-z0-9_.~-]/) { |c| format('%%%02X', c.ord) }
    end

    # As the canonical writes a number into the path.
    def version_text(version)
      VoxgigStation.number_text(version)
    end

    # The events that waited for this instance's session, which a close ends at once.
    def take_own_locked(ref)
      own, @queue = @queue.partition { |_line, r| ref == r }
      own.map(&:first)
    end

    def end_session(sid)
      ask('DELETE', '/v1/session', { 'station-session' => sid }, nil, Attach::CLOSE_WAIT)
    rescue StandardError
      nil
    end

    def schedule_flush_locked
      return if @closing || !@flush_timer.nil? || 'attached' != @state || @queue.empty?

      timer = Object.new
      @flush_timer = timer
      spawn do
        sleep(Attach::FLUSH_DELAY / 1000.0)
        due = locked do
          next false unless @flush_timer.equal?(timer)

          @flush_timer = nil
          true
        end
        flush if due
      end
    end

    # What was queued behind a batch in flight goes once that batch settles.
    def flush
      mine = Pending.new
      loop do
        flushing = locked do
          current = @flushing
          @flushing = mine if current.nil?
          current
        end
        break if flushing.nil?

        flushing.wait
      end

      begin
        send_queued
      ensure
        locked { @flushing = nil }
        mine.settle(nil)
      end
    end

    def send_queued
      batches = locked do
        next nil if 'attached' != @state || @sessions.empty?

        first = @sessions.values.first
        out = {}
        keep = []
        @queue.each do |line, ref|
          sess = first
          unless ref.nil?
            sess = @sessions[ref]
            sess = first if sess.nil? && !@known.key?(ref)
          end
          if sess.nil?
            keep << [line, ref]
            next
          end
          (out[sess.id] ||= []) << line
        end
        @queue = keep
        out
      end
      return if batches.nil? || batches.empty?

      parallel(batches.map { |sid, lines| -> { post(sid, lines) } })
    end

    def post(sid, lines)
      body = lines.empty? ? '' : lines.join("\n") + "\n"
      begin
        status, = ask('POST', '/v1/events',
                       { 'station-session' => sid, 'content-type' => 'application/x-ndjson' },
                       body, Attach::CALL_TIMEOUT)
      rescue StandardError
        locked { @drops += lines.length }
        return
      end
      locked do
        if 404 == status
          @sessions.select { |_ref, sess| sess.id == sid }.each_key do |ref|
            @sessions.delete(ref).unfollow
            session_start_locked(ref)
          end
        end
        @drops += lines.length if 200 != status
      end
    end

    # Every third of the shortest session TTL, so none lapses while idle.
    def start_beat_locked
      return unless 'attached' == @state

      every = 60_000.0
      @sessions.each_value do |sess|
        ttl = sess.binding['ttlSeconds']
        every = [every, ttl * 1000.0 / 3].min if !ttl.nil? && ttl.positive?
      end
      every = [every, 1.0].max
      unless @beat.nil?
        return if every >= @beat_every

        @beat.settle(true)
      end
      @beat_every = every
      stop = Pending.new
      @beat = stop
      spawn do
        until stop.within(every, false)
          locked { @sessions.each_value { |sess| follow_locked(sess) } }
          flush
          each_session { |sid| post(sid, []) }
        end
      end
    end

    def stop_timers_locked
      @flush_timer = nil
      return if @beat.nil?

      @beat.settle(true)
      @beat = nil
    end

    def each_session(&blk)
      ids = locked { @sessions.values.map(&:id) }
      parallel(ids.map { |sid| -> { blk.call(sid) } }) unless ids.empty?
    end

    # One call to the proxy, read whole within the timeout.
    def ask(method, path, headers, body, timeout)
      ex = start_exchange(method, path, headers, body, timeout)
      [ex.status, ex.pairs, ex.read_whole]
    end

    # The proxy is reached directly, whatever the environment's proxy
    # settings, and its redirects are its answers.
    def start_exchange(method, path, headers, body, timeout, signal = nil)
      base, token, tls = locked do
        if !@base.nil? && 'https' == @base.scheme && @tls.nil?
          @tls = OpenSSL::SSL::SSLContext.new
          @tls.set_params(verify_mode: OpenSSL::SSL::VERIFY_PEER)
        end
        [@base, @token, @tls]
      end
      raise IOError, 'no proxy URL' if base.nil?

      Exchange.start(base, tls, method, path, Attach.wire_headers(token || '', path, headers),
                     body, timeout, signal)
    end

    def binding_of(raw)
      fields = raw.is_a?(Hash) ? raw : {}
      {
        'state' => fields['state'].is_a?(String) ? fields['state'] : '',
        'resolve' => fields['resolve'].is_a?(String) ? fields['resolve'] : 'library',
        'ttlSeconds' => fields['ttlSeconds'].is_a?(Numeric) ? fields['ttlSeconds'] : nil,
        'grantTtlSeconds' => fields['grantTtlSeconds'].is_a?(Numeric) ? fields['grantTtlSeconds'] : nil,
        'grant' => fields['grant'].is_a?(String) ? fields['grant'] : nil,
        'carries' => fields['carries'],
        'version' => fields['version'].is_a?(Numeric) ? fields['version'] : nil,
      }
    end

    # The answer as the SDK's own fetcher shapes one it read whole.
    def fetched(status, headers, raw)
      parsed = nil
      unreadable = false
      unless raw.nil? || raw.strip.empty?
        begin
          parsed = JSON.parse(raw)
        rescue StandardError
          unreadable = true
        end
      end
      { 'status' => status, 'statusText' => phrase(status), 'headers' => headers,
        'json' => -> { parsed }, 'body' => raw, 'unreadable' => unreadable }
    end

    def phrase(status)
      PHRASES[status] || (status < 400 ? 'OK' : 'Error')
    end

    def header_map(pairs)
      out = {}
      pairs.each do |name, value|
        out[name] = out.key?(name) ? out[name] + ', ' + value : value
      end
      out
    end

    def parse_json(bytes)
      VoxgigStation.parse_json(Attach.utf8(bytes))
    rescue JSON::ParserError
      nil
    end

    # An event is not lost for its text: bytes no encoding reads go as U+FFFD.
    def event_line(event)
      VoxgigStation.json_text(event)
    rescue StandardError
      begin
        VoxgigStation.json_text(scrubbed(event))
      rescue StandardError
        nil
      end
    end

    def scrubbed(value)
      case value
      when String then value.dup.force_encoding(Encoding::UTF_8).scrub
      when Hash then value.to_h { |key, one| [scrubbed(key), scrubbed(one)] }
      when Array then value.map { |one| scrubbed(one) }
      else value
      end
    end

    def unanswered(err, signal)
      return { 'aborted' => true } if ProxyLink.signalled?(signal)

      { 'lost' => { 'delivered' => !undelivered?(err) }, 'message' => describe(err) }
    end

    def undelivered?(err)
      err.is_a?(SocketError) || UNDELIVERED.any? { |kind| err.is_a?(kind) }
    end

    # Node's code for a socket error where there is one, as the canonical gives.
    def describe(err)
      case err
      when *TIMEOUTS then 'timed out'
      when CutShort then 'answer cut short'
      when SocketError then 'ENOTFOUND'
      when OpenSSL::SSL::SSLError then err.message
      when SystemCallError then err.class.name.split('::').last
      else err.message.to_s.empty? ? err.class.name : err.message
      end
    end
  end
end
