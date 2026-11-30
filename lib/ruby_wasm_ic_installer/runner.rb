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
    # a new mainnet canister.
    def deploy(mode: "upgrade", cycles: nil)
      argv = [@icp, "deploy", @canister, *(mode ? ["--mode", mode] : []), *(cycles ? ["--cycles", cycles.to_s] : []),
              *@icp_args]
      out, err, status = utf8(*@spawn.call(*argv))
      raise CallError, failure(argv.drop(1).first(4).join(" ").prepend("icp "), out, err) unless status.success?

      out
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
