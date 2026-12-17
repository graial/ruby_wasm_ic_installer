# frozen_string_literal: true

require "json"
require "open3"
require "tempfile"

module RubyWasmIcInstaller
  # The one way the off-chain half reaches a canister (W29, Q13):
  # `icp canister call <canister> <method> --args-file <file> --args-format
  # bin -o hex`, with `--query` for a query. The author's icp.yaml,
  # environment, network and identity pass through as `icp_args`; the
  # Installer holds no keys and picks no network. A file carries the
  # arguments because one command-line argument is capped at 128 KiB and a
  # batch is up to 2 MiB.
  #
  # It is also the test seam: the specs give the Installer a runner whose
  # #call answers from a canister held in memory.
  class Runner
    class CallError < Error
      attr_reader :refusal

      def initialize(message, refusal: nil)
        super(message)
        @refusal = refusal
      end
    end

    # `icp deploy` stopped at its Candid compatibility check: the upgrade
    # would break the interface. `details` are the check's lines naming a
    # method (icp-cli stops at the first difference, so usually one).
    class Breaking < CallError
      attr_reader :details

      def initialize(message, details:)
        super(message)
        @details = details
      end
    end

    # icp-cli's words when its Candid check refuses an upgrade.
    BREAKING = /Candid interface compatibility check failed|Use --yes to bypass this check/

    # `spawn` is called as spawn.(*argv) and returns [stdout, stderr, status];
    # the default is Open3.capture3.
    def initialize(canister:, icp: "icp", icp_args: [], spawn: nil)
      @canister = canister
      @icp = icp
      @icp_args = icp_args
      @spawn = spawn || Open3.method(:capture3)
    end

    # The reply's bytes.
    def call(method, args, query: false)
      Tempfile.create(["ruby_wasm_ic_installer", ".bin"], binmode: true) do |f|
        f.write(args)
        f.flush
        argv = [@icp, "canister", "call", @canister, method, "--args-file", f.path, "--args-format", "bin",
                "-o", "hex", *(query ? ["--query"] : []), *@icp_args]
        out, err, status = utf8(*@spawn.call(*argv))
        raise CallError.new(failure("icp canister call #{method}", out, err), refusal: refusal(err)) unless status.success?

        hex = out.strip
        raise CallError, "#{method}: icp replied #{out.inspect[0, 200]}, not hex" unless hex.match?(/\A(?:[0-9a-fA-F]{2})+\z/)

        [hex].pack("H*")
      end
    end

    # `icp deploy <canister> --mode upgrade`: builds and installs the project's
    # module as an upgrade, which boots the canister again. With `mode: nil`,
    # icp chooses (a new canister is created and installed); `cycles` goes to
    # a new mainnet canister. `yes` passes `--yes`, which skips icp-cli's
    # Candid compatibility check (only --allow-breaking asks for it). A
    # deploy that check stops raises Breaking.
    def deploy(mode: "upgrade", cycles: nil, yes: false)
      argv = [@icp, "deploy", @canister, *(mode ? ["--mode", mode] : []), *(cycles ? ["--cycles", cycles.to_s] : []),
              *(yes ? ["--yes"] : []), *@icp_args]
      out, err, status = utf8(*@spawn.call(*argv))
      return out if status.success?

      message = failure(argv.drop(1).first(4).join(" ").prepend("icp "), out, err)
      text = "#{err}\n#{out}"
      raise CallError, message unless !yes && text.match?(BREAKING)

      raise Breaking.new(message, details: text.lines.grep(/\bMethod\b/).map(&:strip).uniq)
    end

    # A metadata section of the installed module (`icp canister metadata`),
    # or nil when there is none or icp can't say.
    def metadata(name)
      out, _err, status = utf8(*@spawn.call(@icp, "canister", "metadata", @canister, name, *@icp_args))
      status.success? ? out : nil
    end

    # The installed module's sha256 as `icp canister status --json` reports
    # it (hex, no 0x), or nil when there is none or icp can't say.
    def module_hash
      out, _err, status = utf8(*@spawn.call(@icp, "canister", "status", @canister, "--json", *@icp_args))
      return nil unless status.success?

      JSON.parse(out)["module_hash"]&.delete_prefix("0x")&.downcase
    rescue JSON::ParserError
      nil
    end

    # The canister's balance as `icp canister status --json` reports it
    # (Cycles::Status), or nil when icp can't say: only a controller may
    # read it, unless the canister's status is public.
    def cycles_status
      out, _err, status = utf8(*@spawn.call(@icp, "canister", "status", @canister, "--json", *@icp_args))
      return nil unless status.success?

      json = JSON.parse(out)
      json = json.first if json.is_a?(Array)
      return nil unless json.is_a?(Hash)

      values = [json["cycles"], json["idle_cycles_burned_per_day"], json.dig("settings", "freezing_threshold")]
                 .map { Cycles.parse(_1) }
      return nil if values.any?(&:nil?)

      Cycles::Status.new(cycles: values[0], idle_cycles_burned_per_day: values[1], freezing_threshold: values[2])
    rescue JSON::ParserError
      nil
    end

    private

    # icp-cli writes UTF-8, which a US-ASCII locale would mis-tag.
    def utf8(out, err, status) = [out.dup.force_encoding("UTF-8").scrub, err.dup.force_encoding("UTF-8").scrub, status]

    # icp-cli's own message under a header saying whose it is, so a project
    # error (a missing file icp reads, say) does not look like an Installer fault.
    def failure(what, out, err)
      "#{what} failed (icp-cli's message follows):\n#{err.strip.empty? ? out.strip : err.strip}"
    end

    # The text after `refused: ` in a trap message, if the canister refused.
    def refusal(err) = err[/refused: (.*?)(?:'|"|$)/, 1]
  end
end
