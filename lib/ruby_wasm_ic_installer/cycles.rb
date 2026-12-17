# frozen_string_literal: true

module RubyWasmIcInstaller
  # Whether the canister can pay for a whole install before the first call
  # is made. Every `install_put` and `install_commit` is an ingress message
  # the canister pays for on arrival; one that finds it out of cycles is
  # refused, and the calls before it are paid for and left half-sent. So
  # `install` reads the canister's balance (`icp canister status --json`,
  # which needs a controller) and refuses before sending when the plan's
  # estimated cost, plus what must stay above the freezing threshold, is
  # more than the canister has.
  #
  # The fees are the IC's for a 13-node application subnet (cycle-costs
  # reference, read 18 December 2026): 5,000,000 per update message,
  # 1,200,000 per ingress message, 2,000 per ingress byte, 1 per Wasm32
  # instruction. How many instructions the canister half spends per byte is
  # not measured: INSTRUCTIONS_PER_BYTE and INSTRUCTIONS_PER_CALL are
  # generous guesses, so the estimate errs high.
  module Cycles
    PER_CALL = 5_000_000 + 1_200_000
    PER_BYTE = 2_000
    INSTRUCTIONS_PER_BYTE = 500
    INSTRUCTIONS_PER_CALL = 50_000_000

    # The canister's balance as `icp canister status --json` reports it.
    Status = Struct.new(:cycles, :idle_cycles_burned_per_day, :freezing_threshold, keyword_init: true) do
      # The cycles the canister must keep: a call that would take its
      # balance below this is refused.
      def reserve = idle_cycles_burned_per_day * freezing_threshold / 86_400
    end

    module_function

    # The estimated cost, in cycles, of making `steps` (Plan::Step) calls.
    def estimate(steps)
      steps.sum { PER_CALL + INSTRUCTIONS_PER_CALL + ((PER_BYTE + INSTRUCTIONS_PER_BYTE) * _1.args.bytesize) }
    end

    # [lines, shortfall]: what to report, and the cycles missing (0 when the
    # canister has enough). `status` nil: the balance couldn't be read.
    def check(status, steps)
      cost = estimate(steps)
      bytes = steps.sum { _1.args.bytesize }
      plan = "#{steps.size} calls, #{fmt(bytes)} bytes"
      unless status
        return [["cycles: not checked: icp canister status gave no balance (a controller can read it); " \
                 "this install's calls cost about #{fmt(cost)} (#{plan})"], 0]
      end

      need = cost + status.reserve
      short = [need - status.cycles, 0].max
      line = "cycles: the canister has #{fmt(status.cycles)}; this install's calls cost about #{fmt(cost)} " \
             "(#{plan}), and #{fmt(status.reserve)} must stay above its freezing threshold"
      [[line], short]
    end

    # 1234567 => "1_234_567", as icp-cli writes cycles.
    def fmt(n) = n.to_i.to_s.reverse.scan(/\d{1,3}/).join("_").reverse

    # A cycles figure icp-cli wrote (Candid nats come with `_` separators).
    def parse(value)
      text = value.to_s.delete("_")
      text.match?(/\A\d+\z/) ? Integer(text) : nil
    end
  end
end
