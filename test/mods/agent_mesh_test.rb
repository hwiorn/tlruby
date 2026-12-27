# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/kernel"
require "tlruby/mods/agent_mesh"

class AgentMeshModTest < Minitest::Test
  def test_dm_and_broadcast_delivery
    kernel = TLRuby::Kernel.new
    mod = TLRuby::Mods::AgentMesh.new(enabled: true)
    kernel.load(mod)
    assert_same mod, kernel.service("agent_mesh")

    mod.register("worker-1", workspace: "/repo/a")
    mod.register("worker-2", workspace: "/repo/a")
    mod.register("worker-3", workspace: "/repo/a")

    dm = mod.send_dm(from: "worker-1", to: "worker-2", body: "touched foo.rb", workspace: "/repo/a")
    assert dm[:ok]
    bc = mod.broadcast(from: "worker-1", body: "tests green", workspace: "/repo/a")
    assert_equal 2, bc[:delivered]

    w2 = mod.drain("worker-2")
    assert_equal %i[dm broadcast], w2.map(&:kind)
    assert_equal ["touched foo.rb", "tests green"], w2.map(&:body)
    assert_empty mod.drain("worker-2")
    assert_equal 3, mod.stats[:sent]
  end

  def test_workspace_isolation_and_size_cap
    mod = TLRuby::Mods::AgentMesh.new(enabled: true, max_body_bytes: 16, max_mailbox: 2)
    mod.register("a", workspace: "/repo/a")
    mod.register("b", workspace: "/repo/b")

    refute mod.send_dm(from: "a", to: "b", body: "hi", workspace: "/repo/a")[:ok]
    refute mod.send_dm(from: "a", to: "a", body: "x" * 32, workspace: "/repo/a")[:ok]
  end

  def test_unknown_recipient_returns_error
    mod = TLRuby::Mods::AgentMesh.new(enabled: true)
    mod.register("a", workspace: "/repo/a")
    mod.unregister("a")
    res = mod.send_dm(from: "b", to: "a", body: "hi", workspace: "/repo/a")
    refute res[:ok]
    assert_includes res[:error], "unknown"
  end
end
