# frozen_string_literal: true

require "test_helper"
require "support/homes"
require "tlruby/executable_trust"
require "tlruby/tools/policy"

class ExecutableTrustTest < Minitest::Test
  include Homes

  def setup
    super
    @folder = File.join(@home, ".tlruby", "agent")
    @path = File.join(@folder, "executable-trust.json")
    @trust = TLRuby::ExecutableTrust.new(home: @home, agent_dir: @folder)
    @input = { kind: :mcp, identity: "private-identity", digest: Digest::SHA256.hexdigest("first") }
  end

  def test_exact_scope_and_replacement_only_on_explicit_yes
    refute @trust.resolve(@cwd, **@input).trusted?
    refute @trust.resolve(@cwd, **@input) { :no }.trusted?
    refute_path_exists @path
    assert @trust.resolve(@cwd, **@input) { |scope| scope.root == @cwd }.trusted?
    assert_equal 0o600, File.stat(@path).mode & 0o777
    refute_includes File.read(@path), @input[:identity]
    assert @trust.resolve(@cwd, **@input).trusted?
    refute @trust.resolve(@home, **@input).trusted?
    refute @trust.resolve(@cwd, **@input.merge(kind: :hook)).trusted?
    refute @trust.resolve(@cwd, **@input.merge(identity: "other")).trusted?
    revised = @input.merge(digest: Digest::SHA256.hexdigest("second"))
    refute @trust.resolve(@cwd, **revised).trusted?
    assert @trust.resolve(@cwd, **revised) { true }.trusted?
    refute @trust.resolve(@cwd, **@input).trusted?
  end

  def test_an_executable_grant_is_protected_from_model_writes
    policy = TLRuby::Tools::Policy.new(cwd: @cwd, folder: @folder, session_id: "test")
    assert policy.forbidden?(@path)
    assert policy.forbidden?("#{@path}.lock")
  end

  def test_bad_file_or_link_never_reaches_a_grant
    put(".tlruby/agent/executable-trust.json", "{", mode: 0o600)
    result = @trust.resolve(@cwd, **@input) { flunk }
    refute result.trusted?
    refute_empty result.notices
    File.delete(@path)
    outside = put("external", "{}", mode: 0o600)
    File.symlink(outside, @path)
    refute @trust.resolve(@cwd, **@input) { true }.trusted?
    assert_equal "{}", File.read(outside)
  end

  def test_a_truncated_or_ambiguous_record_cannot_approve
    assert @trust.resolve(@cwd, **@input) { true }.trusted?
    saved = File.read(@path)
    [saved + " " * 1_048_577 + "invalid", "{#{saved[1...-1]},#{saved[1...-1]}}"].each do |value|
      File.write(@path, value)
      answer = @trust.resolve(@cwd, **@input) { flunk }
      refute answer.trusted?
      refute_empty answer.notices
    end
  end

  def test_concurrent_grants_keep_other_identities
    identities = %w[first second third fourth]
    written = identities.map do |name|
      Thread.new { @trust.resolve(@cwd, **@input.merge(identity: name)) { true }.trusted? }
    end
    assert written.all?(&:value)
    identities.each { |name| assert @trust.resolve(@cwd, **@input.merge(identity: name)).trusted? }
  end
end
