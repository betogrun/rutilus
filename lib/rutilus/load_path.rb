# frozen_string_literal: true

module Rutilus
  # Run the block with `root` on $LOAD_PATH, so an app can `require "app/..."`
  # while it loads, as it can on the Worker host.
  def self.with_load_path(root)
    return yield if $LOAD_PATH.include?(root)

    entry = root.dup
    $LOAD_PATH << entry
    begin
      yield
    ensure
      # Remove only our entry, keeping any the app added itself.
      $LOAD_PATH.delete_if { |path| path.equal?(entry) }
    end
  end
end
