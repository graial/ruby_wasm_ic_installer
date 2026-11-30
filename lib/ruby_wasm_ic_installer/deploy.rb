# frozen_string_literal: true

require "digest"
require "fileutils"
require "securerandom"

module RubyWasmIcInstaller
  # `ruby_wasm_ic_installer deploy CANISTER` (decision 15): one command for
  # what each quickstart's Rakefile did by hand, in the order that spends the
  # fewest upgrades.
  #
  # First, always, a fresh salt file (32 bytes from SecureRandom, mode 0600,
  # never printed), before any icp command: icp-cli fails on every command
  # while a `{ path: }` variable's file is absent. Then, from what `installed`
  # says:
  # - a canister whose Canister half speaks this protocol: `install` first,
  #   so the new Generation waits, then `icp deploy`, whose upgrade boots the
  #   new module and that Generation together, then `verify`. One upgrade.
  #   When the packed module is the one installed (its sha256 is the module
  #   hash `icp canister status` reports) and install sent nothing, there is
  #   nothing to boot: no upgrade, only `verify` (decision 19). `force`
  #   deploys anyway.
  # - no canister yet (installed can't be called), or an older protocol:
  #   `icp deploy`, then `install`, then `install --upgrade` if something is
  #   pending, else `verify`.
  class Deploy
    SALT_BYTES = 32

    def initialize(installer:, runner:, salt_file:, lockfile:, cycles: nil, packed_module: nil, force: false)
      @packed_module = packed_module
      @force = force
      @installer = installer
      @runner = runner
      @salt_file = salt_file
      @lockfile = lockfile
      @cycles = cycles
    end

    def run
      report = [write_salt]
      protocol = begin
        @installer.protocol
      rescue Runner::CallError => e
        report << "installed could not be called (#{e.message.lines.first.strip}): deploying first"
        nil
      end

      if protocol && protocol >= CANISTER_PROTOCOL
        report << "install first: the upgrade that icp deploy makes boots the new module and Generation together"
        lines = @installer.install(@lockfile)
        report.concat(lines)
        if !pending?(lines) && unchanged_module?
          report << "the packed module is the one installed and nothing was sent: no upgrade"
        else
          report << "call icp deploy --mode upgrade"
          @runner.deploy
        end
        report.concat(@installer.verify)
      else
        report << "the canister half is protocol #{protocol}: deploy, then install" if protocol
        report << "call icp deploy#{protocol ? ' --mode upgrade' : ''}"
        @runner.deploy(mode: protocol ? "upgrade" : nil, cycles: protocol ? nil : @cycles)
        lines = @installer.install(@lockfile)
        report.concat(lines)
        report.concat(pending?(lines) ? @installer.install(@lockfile, upgrade: true) : @installer.verify)
      end
      report
    end

    private

    def pending?(install_lines) = install_lines.any? { _1.start_with?("upgrade the canister to load it") }

    # The packed module's sha256 is the installed module's hash.
    def unchanged_module?
      return false if @force || @packed_module.nil? || !File.file?(@packed_module)

      Digest::SHA256.file(@packed_module).hexdigest == @runner.module_hash
    end

    def write_salt
      FileUtils.mkdir_p(File.dirname(@salt_file))
      File.open(@salt_file, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { _1.write(SecureRandom.random_bytes(SALT_BYTES)) }
      File.chmod(0o600, @salt_file)
      "wrote a fresh salt to #{@salt_file}"
    end
  end
end
