# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "tlruby/mcp"

class McpSettingsTest < Minitest::Test
  def test_invalid_values_are_never_echoed_or_evaluated
    settings = TLRuby::MCP::Settings
    secret = "secret-unsafe"
    assert settings.validate("demo", { "command" => "not-installed", "args" => ["$(false)"] })
    assert settings.validate("demo", { "url" => "http://127.0.0.1:5555/mcp" })
    [{ "url" => "ftp://localhost/#{secret}" }, { "command" => 4 },
     { "url" => "https://#{secret}@host/mcp" }, { "url" => "https://host/", "command" => "test" },
     { "command" => "test", "env" => { "A=B" => secret } }, { "command" => "test", "args" => [nil] },
     { "url" => "https://host/", "headers" => { "Accept" => "#{secret}\r\nnext" } }].each do |bad|
      error = assert_raises(TLRuby::MCP::Failure) { settings.validate("demo", bad) }
      refute_includes error.message, secret
    end
    assert_raises(TLRuby::MCP::Failure) { settings.validate("a__b", { "command" => "test" }) }
  end

  def test_reading_a_document_preserves_siblings_and_refuses_duplicate_keys
    Dir.mktmpdir do |dir|
      path = File.join(dir, "mcp.json")
      settings = TLRuby::MCP::Settings
      assert_equal({ "mcpServers" => {} }, settings.document(path))
      File.write(path, %q({"extra":3,"mcpServers":{"echo":{}}}))
      assert_equal 3, settings.document(path)["extra"]
      assert_equal({ "echo" => {} }, settings.read(path))
      File.write(path, %q({"mcpServers":{"echo":{},"echo":{}}}))
      assert_raises(TLRuby::MCP::Failure) { settings.read(path) }
    end
  end
end
