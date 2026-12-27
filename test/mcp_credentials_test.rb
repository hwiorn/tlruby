# frozen_string_literal: true

require "test_helper"
require "tlruby/mcp/credentials"

class McpCredentialsTest < Minitest::Test
  Failure = TLRuby::MCP::Failure
  URL = "https://fixture.invalid/mcp?tenant=private-identifier"

  def setup
    @folder = Dir.mktmpdir("tlruby-grants")
    @file = File.join(@folder, "mcp-auth.json")
    @access = "opaque-#{SecureRandom.hex(12)}"
    @grants = grants
  end

  def teardown = FileUtils.remove_entry(@folder)

  def grants(folder: @folder, name: "test", url: URL, headers: nil)
    definition = { "url" => url }
    definition["headers"] = headers if headers
    TLRuby::MCP::Credentials.new(name: name, folder: folder, definition: definition)
  end

  def save(store, token, expires: Time.now.to_i + 3600)
    store.save(token, expires_at: expires, expected: store.revision)
  end

  def test_owner_only_grants_are_bound_to_name_resource_headers_and_profile
    assert_nil @grants.token
    save(@grants, @access)
    assert_equal @access, grants.token
    assert_equal 0o600, File.stat(@file).mode & 0o777
    refute_includes File.read(@file), "private-identifier"
    assert_nil grants(name: "other").token
    assert_nil grants(url: "#{URL}-other").token
    assert_nil grants(headers: { "X-Tenant" => "other" }).token
    Dir.mktmpdir("other-profile") { |folder| assert_nil grants(folder: folder).token }

    peer = grants(name: "other")
    save(peer, "sibling-grant")
    @grants.logout
    assert_nil @grants.token
    assert_equal "sibling-grant", peer.token
    refute_includes File.binread(@file), @access
    assert_empty Dir.glob(File.join(@folder, "*.tmp"))
  end

  def test_an_old_exchange_cannot_overwrite_a_newer_login_or_undo_logout
    pending = @grants.revision
    save(grants, @access)
    assert_raises(Failure) { @grants.save("late-grant", expires_at: nil, expected: pending) }
    assert_equal @access, grants.token
    pending = @grants.revision
    grants.logout
    assert_raises(Failure) { @grants.save("late-grant", expires_at: nil, expected: pending) }
    assert_nil grants.token
  end

  def test_logout_cancels_even_a_first_pending_login_without_affecting_another_server
    pending = @grants.revision
    peer = grants(name: "other")
    concurrent = peer.revision
    grants.logout
    assert_raises(Failure) { @grants.save(@access, expires_at: nil, expected: pending) }
    refute @grants.token
    refute_includes File.binread(@file), @access

    peer.save("sibling-grant", expires_at: nil, expected: concurrent)
    assert_equal "sibling-grant", peer.token
    save(@grants, @access)
    assert_equal @access, grants.token
  end

  def test_expired_grants_prompt_for_login_and_tokens_cannot_inject_headers
    save(@grants, @access, expires: Time.now.to_i - 10)
    failure = assert_raises(TLRuby::MCP::LoginRequired) { @grants.token }
    assert_includes failure.message, "mcp login test"
    previous = File.binread(@file)
    ["", "two words", "line\r\nHeader: value", "a" * 10_000].each do |token|
      assert_raises(Failure) { save(@grants, token) }
    end
    assert_equal previous, File.binread(@file)
  end

  def test_insecure_links_or_malformed_files_are_never_read_or_replaced
    save(@grants, @access)
    previous = File.binread(@file)
    File.chmod(0o644, @file)
    assert_raises(Failure) { @grants.token }
    assert_raises(Failure) { @grants.logout }
    assert_equal previous, File.binread(@file)

    File.chmod(0o600, @file)
    other = "#{@file}.real"
    File.rename(@file, other)
    File.symlink(other, @file)
    assert_raises(Failure) { @grants.token }
    assert_raises(Failure) { @grants.logout }
    assert_equal previous, File.binread(other)
    File.unlink(@file)

    ["{", "[]", JSON.generate("test" => { "access_token" => @access })].each do |broken|
      File.write(@file, broken, perm: 0o600)
      assert_raises(Failure) { @grants.token }
      failure = assert_raises(Failure) { @grants.logout }
      refute_includes failure.message, @access
      assert_equal broken, File.binread(@file)
    end
  end

  def test_profile_aliases_and_copies_cannot_borrow_grants
    save(@grants, @access)
    Dir.mktmpdir("other-profile") do |other|
      alias_path = File.join(other, "linked")
      File.symlink(@folder, alias_path)
      assert_raises(Failure) { grants(folder: alias_path).token }
      FileUtils.cp(@file, File.join(other, "mcp-auth.json"))
      assert_nil grants(folder: other).token
    end
  end

  def test_duplicate_grants_are_not_silently_read_or_rewritten
    save(@grants, @access)
    record = JSON.parse(File.binread(@file)).fetch("test")
    broken = %({"test":null,"test":#{JSON.generate(record)}})
    File.write(@file, broken)
    assert_raises(Failure) { @grants.token }
    assert_raises(Failure) { @grants.logout }
    assert_equal broken, File.binread(@file)
  end

  def test_a_busy_grant_lock_preserves_the_original_bytes
    save(@grants, @access)
    previous = File.binread(@file)
    TLRuby::FileLock.hold(@file) do
      error = assert_raises(Failure) { @grants.logout }
      assert_match(/lock|busy/i, error.message)
    end
    assert_equal previous, File.binread(@file)
  end
end
