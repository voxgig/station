# frozen_string_literal: true

# RUN: ruby test/bytes_test.rb
#
# typescript/test/event.test.ts's 'http-event bytes', against the bodies an
# rb SDK's transport returns: text it has read in full, or an IO-like body
# it has not. python/tests/test_bytes.py is the suite this one ports.

require 'socket'
require 'stringio'

require_relative 'attachkit'

# Each part its own read; a whole read takes what is left.
class Chunks
  attr_reader :closed

  def initialize(parts)
    @parts = parts.map(&:b)
    @closed = false
  end

  def read(size = nil)
    if @parts.empty?
      return size.nil? ? ''.b : nil
    end
    if size.nil?
      out = @parts.join
      @parts = []
      return out
    end
    out = @parts[0].byteslice(0, size)
    rest = @parts[0].byteslice(size..).to_s
    rest.empty? ? @parts.shift : @parts[0] = rest
    out
  end

  def close
    @closed = true
  end
end

def answering(answer)
  seen = [0]
  lambda do |_fctx, _fullurl, _fetchdef|
    seen[0] += 1
    [answer.call(seen[0]), nil]
  end
end

# n x's then 10n y's, each part its own read.
def numbered(num)
  { 'status' => 500 + num, 'headers' => {}, 'body' => Chunks.new(['x' * num, 'y' * (10 * num)]) }
end

def read_all(body)
  out = ''.b
  while (data = body.read(64))
    break if data.empty?

    out << data
  end
  out
end

def read_once(body)
  body.readpartial(64)
end

class BytesTest < Minitest::Test
  def teardown
    @st&.close
  end

  def off_station
    @st = VoxgigStation::Station.new(
      'proxy' => 'off',
      'config' => { 'station' => 1, 'profiles' => { 'default' => { 'secrets' => { 'providers' => [
        { 'kind' => 'memory', 'values' => { 'VAULT_APIKEY' => 'v' } },
      ] } } } }
    )
  end

  def sizes(st)
    http_events(st).map { |e| [e['http']['status'], e['http']['bytes']] }
  end

  def body_of(h, opctx = nil)
    res, err = h.fetch('https://h/x', { 'method' => 'GET' }, opctx)
    assert_nil err
    body = res['body']
    assert body.respond_to?(:read), body.inspect
    body
  end

  def test_bytes_of_a_body_with_no_length_are_counted_as_the_sdk_reads_it
    st = off_station
    h = Harness.new(st, 'vault', answering(lambda do |_n|
      { 'status' => 200, 'headers' => {}, 'body' => Chunks.new(['{"a":', '"café"', '}']) }
    end))

    body = body_of(h)
    assert_equal [], sizes(st), 'not before the body ends'
    sleep(0.2)
    assert_equal '{"a":"café"}', read_all(body).force_encoding(Encoding::UTF_8)
    assert_equal [[200, 13]], sizes(st), 'twelve characters, one of them two bytes'
    took = http_events(st)[0]['http']['durationMs']
    assert_operator took, :<, 150, 'timed to the headers, not the body'
  end

  def test_bytes_of_a_declared_content_length_are_reported_at_once
    st = off_station
    h = Harness.new(st, 'vault', answering(lambda do |_n|
      { 'status' => 201, 'headers' => { 'content-length' => '7' }, 'body' => Chunks.new(['{"a":1}']) }
    end))

    body_of(h)
    assert_equal [[201, 7]], sizes(st), 'the body unread'
  end

  # The rb test feature's mock answers with a list no response carried.
  def test_bytes_of_text_read_in_full_are_its_length_and_the_mocks_are_none
    st = off_station
    h = Harness.new(st, 'vault', answering(lambda do |n|
      1 == n ? { 'status' => 200, 'headers' => {}, 'body' => 'café' } : { 'status' => 200, 'body' => ['not-used'] }
    end))

    2.times do
      _res, err = h.fetch('https://h/x', { 'method' => 'GET' })
      assert_nil err
    end
    assert_equal [[200, 5], [200, 0]], sizes(st), "bytes, not characters; and the mock's body is no response's"
  end

  def test_bytes_are_counted_however_the_sdk_reads_the_body
    st = off_station
    text = "one\ntwo\nthree\nfour\nfive\n"
    h = Harness.new(st, 'vault', answering(->(_n) { { 'status' => 200, 'headers' => {}, 'body' => StringIO.new(text) } }))

    body = body_of(h)
    got = body.gets
    got += body.readpartial(4)
    got += body.read(3)
    got += body.getbyte.chr
    got += body.readline
    assert_equal [], sizes(st), 'not before the end'
    body.each_line { |line| got += line }
    assert_equal text, got
    assert_equal [[200, text.bytesize]], sizes(st)
    assert_nil body.gets, 'the end stays the end'
  end

  def test_bytes_read_in_pieces_or_as_lines_are_counted_at_the_end
    st = off_station
    text = "one\ntwo\n"
    h = Harness.new(st, 'vault', answering(->(_n) { { 'status' => 200, 'headers' => {}, 'body' => StringIO.new(text) } }))

    got = ''.b
    body_of(h).read_body { |piece| got << piece }
    assert_equal text, got
    assert_equal %W[one\n two\n], body_of(h).readlines
    bytes = []
    body_of(h).each_byte { |byte| bytes << byte }
    assert_equal text.bytes, bytes
    assert_equal [[200, 8]] * 3, sizes(st)
  end

  def test_a_whole_read_ends_the_body_and_an_empty_one_does_not
    st = off_station
    h = Harness.new(st, 'vault', answering(method(:numbered)))

    body = body_of(h)
    assert_equal '', body.read(0)
    assert_equal [], sizes(st), 'a read of nothing ends nothing'
    assert_equal 'x' + ('y' * 10), body.read
    assert_equal [[501, 11]], sizes(st), 'at the whole read'
  end

  def test_bytes_of_a_body_left_unread_are_reported_at_the_next_request_or_the_end
    st = off_station
    h = Harness.new(st, 'vault', answering(method(:numbered)))
    opctx = h.op
    h.start(opctx)

    body_of(h, opctx)
    assert_equal [], sizes(st), 'unread'
    second = body_of(h, opctx)
    assert_equal [[501, 0]], sizes(st), 'the next request ends the first'
    read_all(second)
    read_once(body_of(h, opctx))
    assert_equal [[501, 0], [502, 22]], sizes(st), 'the second at its end'

    h.done(opctx, 'note', 'load')
    assert_equal [[501, 0], [502, 22], [503, 3]], sizes(st), 'what was read, nothing ahead of it'
    assert_equal %w[http op], st.events.map { |e| e['kind'] }[-2..], "the response's event goes before its operation's"
  end

  def test_bytes_of_a_body_closed_part_read_are_what_was_read
    st = off_station
    h = Harness.new(st, 'vault', answering(method(:numbered)))
    opctx = h.op
    h.start(opctx)

    body = body_of(h, opctx)
    read_once(body)
    body.close
    assert_equal [[501, 1]], sizes(st), 'at the close'
    assert body.instance_variable_get(:@source).instance_variable_get(:@io).closed, 'the close reaches the body'
    h.done(opctx, 'note', 'load')
    assert_equal [[501, 1]], sizes(st), 'once'
  end

  def test_a_close_ends_a_read_waiting_on_a_socket_body
    st = off_station
    mine, peer = UNIXSocket.pair
    h = Harness.new(st, 'vault', answering(->(_n) { { 'status' => 200, 'headers' => {}, 'body' => mine } }))
    opctx = h.op
    h.start(opctx)

    body = body_of(h, opctx)
    peer.write('abc')
    assert_equal 'abc', read_once(body)
    ended = Queue.new
    reader = Thread.new do
      read_once(body)
      ended << :read
    rescue IOError
      ended << :closed
    end
    waited = Time.now
    Thread.pass until 'sleep' == reader.status || Time.now - waited > 5
    sleep(0.05)
    closer = Thread.new { body.close }
    assert closer.join(5), 'the close waits for no peer'
    assert_equal :closed, ended.pop, 'the waiting read ends'
    assert_equal [[200, 3]], sizes(st), 'what was read by then'
    assert mine.closed?, 'the close reaches the socket'
  ensure
    peer&.close
    reader&.join(5)
  end

  def test_close_reports_every_body_still_unread_inside_an_operation_or_outside
    st = off_station
    h = Harness.new(st, 'vault', answering(method(:numbered)))
    opctx = h.op
    h.start(opctx)

    first = body_of(h)
    second = body_of(h)
    read_once(first)
    assert_equal [], sizes(st), 'outside an operation, the next request ends nothing'
    read_all(second)
    body_of(h, opctx)
    assert_equal [[502, 22]], sizes(st), 'the second at its end'

    st.close
    want = [[502, 22], [501, 1], [503, 0]]
    assert_equal want, sizes(st), 'what was read by then'
    read_all(first)
    h.done(opctx, 'note', 'load')
    assert_equal want, sizes(st), 'each once'
  end
end
