# frozen_string_literal: true

# Loaded into tlruby by a test: holds open the point between the start of a
# command and tlruby's handle on it, which a busy machine holds open by itself.
Process.singleton_class.prepend(Module.new do
  def detach(pid)
    sleep 1
    super
  end
end)
