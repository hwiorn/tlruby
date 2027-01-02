# frozen_string_literal: true

require "test_helper"
require "support/fake_llm"
require "async"
require "tlruby/llm/http"

class HttpTest < Minitest::Test
  OK = FakeLLM.raw("data: ok\n\n")

  def post(http, url, body = "{}")
    text = +""
    http.post(URI("#{url}/v1/messages"), { "content-type" => "application/json" }, body) do |response|
      response.read_body { |piece| text << piece }
    end
    text
  end

  def with_http(cert_store: nil)
    http = TLRuby::LLM::HTTP.new(cert_store: cert_store)
    begin
      yield http
    ensure
      http.close
    end
  end

  # A short key is what a local server is given in place of one, often a word.
  def test_only_a_key_long_enough_to_be_a_secret_is_blanked
    redact = ->(text, key) { TLRuby::LLM::HTTP.redact(text, key) }

    ["ollama", "lm-studio", "abcdefghijk", ""].each do |key|
      text = "the ollama server at lm-studio refused abcdefghijk"

      assert_equal text, redact.call(text, key), key
    end
    assert_equal "refused [redacted] twice: [redacted]",
                 redact.call("refused abcdefghijkl twice: abcdefgh", "abcdefghijkl")
  end

  def test_the_next_request_uses_the_same_connection
    FakeLLM.run(OK) do |url, server|
      with_http do |http|
        2.times { assert_equal "data: ok\n\n", post(http, url) }
      end

      assert_equal [1, 1], server.requests.map(&:connection)
    end
  end

  def test_the_second_request_opens_no_new_tls_connection
    FakeLLM.run(OK, tls: true) do |url, server|
      with_http(cert_store: server.cert_store) do |http|
        2.times { assert_equal "data: ok\n\n", post(http, url) }
      end

      assert_equal 1, server.connections
      assert_equal 2, server.requests.size
    end
  end

  def test_each_origin_has_its_own_connection
    FakeLLM.run(OK) do |first_url, first|
      FakeLLM.run(OK) do |second_url, second|
        with_http { |http| 2.times { [first_url, second_url].each { |url| post(http, url) } } }

        assert_equal [1, 1], [first.connections, second.connections]
      end
    end
  end

  def test_a_connection_the_server_closed_while_idle_is_replaced_and_the_request_sent_once
    [[false, :close], [true, :close], [true, :sever]].each do |tls, finish|
      FakeLLM.run(FakeLLM.raw("data: first\n\n", finish: finish), OK, tls: tls) do |url, server|
        with_http(cert_store: server.cert_store) do |http|
          post(http, url, "one")
          sleep 0.05 # the close reaches the client while the connection is idle

          assert_equal "data: ok\n\n", post(http, url, "two")
        end

        assert_equal %w[one two], server.requests.map(&:body), "tls: #{tls}, #{finish}"
        assert_equal 2, server.connections, "tls: #{tls}, #{finish}"
      end
    end
  end

  def test_a_request_dropped_without_an_answer_is_sent_again_once_and_only_from_a_kept_connection
    FakeLLM.run(OK, FakeLLM.raw(finish: :drop), OK, FakeLLM.raw(finish: :drop), FakeLLM.raw(finish: :drop)) do |url, server|
      with_http do |http|
        post(http, url, "one")
        assert_equal "data: ok\n\n", post(http, url, "two")
        assert_raises(EOFError) { post(http, url, "three") }
      end
      assert_equal %w[one two two three three], server.requests.map(&:body)
    end

    FakeLLM.run(FakeLLM.raw(finish: :drop)) do |url, server|
      with_http { |http| assert_raises(EOFError) { post(http, url, "one") } }
      assert_equal 1, server.requests.size
    end
  end

  def test_a_request_is_not_sent_again_after_a_response_byte
    FakeLLM.run(OK, FakeLLM.raw("data: half", finish: :truncate), OK) do |url, server|
      with_http do |http|
        post(http, url, "one")
        assert_raises(EOFError) { post(http, url, "two") }

        assert_equal "data: ok\n\n", post(http, url, "three")
      end

      assert_equal %w[one two three], server.requests.map(&:body)
      assert_equal [1, 1, 2], server.requests.map(&:connection)
    end
  end

  def test_a_cancelled_connection_is_not_used_again
    FakeLLM.run(FakeLLM.raw("data: first\n\n", finish: :hang), OK) do |url, server|
      with_http do |http|
        Sync do |task|
          received = false
          reading = task.async do
            http.post(URI("#{url}/v1/messages"), {}, "{}") do |response|
              response.read_body { received = true }
            end
          end
          task.sleep(0.01) until received
          reading.stop

          assert_equal "data: ok\n\n", post(http, url)
        end
      end

      assert_equal [1, 2], server.requests.map(&:connection)
    end
  end

  def test_a_connection_abandoned_mid_response_is_not_used_again
    FakeLLM.run(FakeLLM.raw("data: first\n\n", finish: :hang), OK) do |url, server|
      with_http do |http|
        assert_raises(RuntimeError) do
          http.post(URI("#{url}/v1/messages"), {}, "{}") do |response|
            response.read_body { raise "enough" }
          end
        end

        assert_equal "data: ok\n\n", post(http, url)
      end

      assert_equal [1, 2], server.requests.map(&:connection)
    end
  end

  def test_a_bad_tls_certificate_is_raised_not_hidden
    FakeLLM.run(OK, tls: true) do |url, server|
      with_http do |http|
        error = assert_raises(OpenSSL::SSL::SSLError) { post(http, url) }

        assert_includes error.message, "certificate verify failed"
      end

      assert_empty server.requests
    end
  end

  def test_a_url_without_a_host_is_refused
    with_http do |http|
      ["localhost:8080", "http://"].each do |base|
        error = assert_raises(ArgumentError) { post(http, base) }

        assert_equal "no host in the URL #{URI("#{base}/v1/messages")}", error.message
      end
    end
  end

  def test_closing_drops_the_idle_connections
    FakeLLM.run(OK) do |url, server|
      with_http do |http|
        post(http, url)
        http.close
        post(http, url)
      end

      assert_equal 2, server.connections
    end
  end
end
