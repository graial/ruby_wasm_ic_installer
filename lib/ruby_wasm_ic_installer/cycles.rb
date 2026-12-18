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
  #
  # From 0.9.4, `deploy` and `install --upgrade` also count the upgrade that
  # follows the install, since a refused upgrade leaves the install sent
  # and its Generation pending on the old module. `icp deploy` uploads the
  # module in chunks of CHUNK bytes, each an ingress message the canister
  # pays for, then calls install_chunked_code. Before install_code starts,
  # the IC takes the cost of its whole instruction limit
  # (INSTALL_CODE_INSTRUCTIONS, 300 billion) from the balance, and gives
  # back what the upgrade doesn't use. So the canister must have the
  # uploads, that prepayment and its freezing reserve in hand, although a
  # real upgrade spends far less (about 143 billion for a 26 MB `full`
  # module, uploads included, on the Rails quickstart).
  module Cycles
    PER_CALL = 5_000_000 + 1_200_000
    PER_BYTE = 2_000
    INSTRUCTIONS_PER_BYTE = 500
    INSTRUCTIONS_PER_CALL = 50_000_000
    CHUNK = 1_048_576
    INSTALL_CODE_INSTRUCTIONS = 300_000_000_000
    # What an upgrade should leave above the freezing threshold (0.9.5).
    # After a boot, ruby_wasm_builder's reseed calls raw_rand, and an
    # outgoing call needs more room above the threshold than an ingress
    # message: on the Rails quickstart (18 December 2026) raw_rand was
    # refused at about 55 billion above and sent at about 95 billion.
    HEADROOM = 100_000_000_000
    # A move between Ruby series can grow the canister's memory, and with
    # it the idle burn and the threshold: 3.3 to 4.0 took the Rails
    # quickstart from 333 MB to 633 MB, so the threshold is assumed to
    # double.
    SERIES_MOVE_GROWTH = 2

    # The size assumed when the packed module can't be read: more than a
    # 0.18.0 `full` module's 26 MB.
    ASSUMED_MODULE_BYTES = 32_000_000

    # The upgrade after an install: the module's size in bytes, and whether
    # that size is ASSUMED_MODULE_BYTES because the module couldn't be read.
    # `series`: [from, to] when the upgrade moves between Ruby series.
    Upgrade = Struct.new(:bytes, :assumed, :series, keyword_init: true) do
      def self.of(path, series: nil)
        return new(bytes: File.size(path), assumed: false, series: series) if path && File.file?(path)

        new(bytes: ASSUMED_MODULE_BYTES, assumed: true, series: series)
      end

      def chunks = [(bytes + CHUNK - 1) / CHUNK, 1].max

      # What the uploads and the install_chunked_code message cost: spent
      # even when install_code is refused.
      def upload = (chunks * PER_CALL) + (bytes * PER_BYTE) + PER_CALL

      # What install_code takes before it starts, at 1 cycle per Wasm32
      # instruction; what it doesn't use comes back.
      def prepaid = 5_000_000 + INSTALL_CODE_INSTRUCTIONS
    end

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
    # `upgrade` (Upgrade), when an upgrade follows the install's calls.
    def check(status, steps, upgrade: nil)
      cost = estimate(steps)
      bytes = steps.sum { _1.args.bytesize }
      calls = steps.empty? ? nil : "this install's calls cost about #{fmt(cost)} (#{steps.size} calls, #{fmt(bytes)} bytes)"
      after = upgrade && upgrade_line(upgrade)
      unless status
        return [["cycles: not checked: icp canister status gave no balance (a controller can read it); " \
                 "#{[calls, after].compact.join('; ')}"], 0]
      end

      need = cost + status.reserve + (upgrade ? upgrade.upload + upgrade.prepaid : 0)
      short = [need - status.cycles, 0].max
      reserve = "#{fmt(status.reserve)} must stay above its freezing threshold"
      line = "cycles: the canister has #{fmt(status.cycles)}; #{calls ? "#{calls}, and #{reserve}" : reserve}"
      lines = [line, *(after ? ["cycles: #{after}"] : [])]
      lines << headroom_warning(status, cost, upgrade) if upgrade && short.zero?
      [lines.compact, short]
    end

    # A warning when the upgrade would leave less than HEADROOM above the
    # threshold (that threshold doubled on a move between Ruby series), or
    # nil. What the upgrade's own execution spends isn't known, so the
    # figure is before it, and errs high.
    def headroom_warning(status, cost, upgrade)
      growth = upgrade.series ? SERIES_MOVE_GROWTH : 1
      reserve = status.reserve * growth
      left = status.cycles - cost - upgrade.upload - reserve
      return nil if left >= HEADROOM

      where = left.negative? ? "#{fmt(-left)} below" : "#{fmt(left)} above"
      move = if upgrade.series
               "; the move from Ruby #{upgrade.series.join(' to ')} can double the canister's memory, and so its " \
                 "freezing threshold, from #{fmt(status.reserve)} to about #{fmt(reserve)}, which this counts"
             else
               ""
             end
      "warning: after this deploy the canister keeps about #{where} its freezing threshold, before what the " \
        "upgrade itself spends#{move}: with less than #{fmt(HEADROOM)} above it, its outgoing calls can be " \
        "refused, raw_rand among them, and nothing that draws randomness works until a top-up: top it up by at " \
        "least #{fmt(HEADROOM - left)} first (icp canister top-up <canister> --amount #{HEADROOM - left})"
    end

    def upgrade_line(upgrade)
      size = upgrade.assumed ? "assumed #{fmt(upgrade.bytes)} bytes: the packed module couldn't be read" \
                             : "#{fmt(upgrade.bytes)} bytes"
      "the upgrade after it uploads the module (#{size}, #{upgrade.chunks} chunks) for about " \
        "#{fmt(upgrade.upload)}, and install_code needs #{fmt(upgrade.prepaid)} in hand before it starts " \
        "(its #{fmt(INSTALL_CODE_INSTRUCTIONS)} instructions, prepaid; what the upgrade doesn't use comes back)"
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
