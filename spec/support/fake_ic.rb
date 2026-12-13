# frozen_string_literal: true

# A stand-in for the builder's wrapper gem, IC, as the canister half sees it
# on a canister (ADR-0060): IC::DATA_DIR, IC.caller with controller?, and
# IC.refuse raising IC::Refusal, which descends from Exception, and, as from
# builder 0.17.0, IC.sha256 (whole String in, 32 binary bytes out). Tests
# choose whether the caller is a controller, and whether the module hashes.
require "digest"

module IC
  DATA_DIR = "/data-is-set-per-example"

  class Refusal < Exception; end # rubocop:disable Lint/InheritException

  Caller = Struct.new(:controller) do
    def controller? = controller
  end

  class << self
    attr_writer :controller

    def caller = Caller.new(@controller.nil? || @controller)
    def refuse(reason) = raise(Refusal, reason)

    # IC.sha256 exists, as on a 0.17.0 module, or not, as before it.
    def hashes!(on = true)
      if on
        define_singleton_method(:sha256) { |s| Digest::SHA256.digest(s) }
      elsif singleton_class.method_defined?(:sha256)
        singleton_class.remove_method(:sha256)
      end
    end
  end
end

IC.hashes!
