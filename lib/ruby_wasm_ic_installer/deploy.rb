# frozen_string_literal: true

require "digest"
require "fileutils"

module RubyWasmIcInstaller
  # `ruby_wasm_ic_installer deploy CANISTER` (decision 15): one command for
  # what each quickstart's Rakefile did by hand, in the order that spends the
  # fewest upgrades.
  #
  # First, always, a fresh salt file (64 hex characters, mode 0600, never
  # printed), before any icp command: icp-cli fails on every command
  # while a `{ path: }` variable's file is absent. Then, from what `installed`
  # says:
  # - a canister whose Canister half speaks this protocol: `install` first,
  #   so the new Generation waits, then `icp deploy`, whose upgrade boots the
  #   new module and that Generation together, then `verify`. One upgrade.
  #   When the packed module is the one installed (its sha256 is the module
  #   hash `icp canister status` reports) and install sent nothing, there is
  #   nothing to boot: no upgrade, only `verify` (decision 19). `force`
  #   deploys anyway. Install's cycles check counts the upgrade too (0.9.4),
  #   so a canister that can't pay for both is refused before anything is
  #   sent. An upgrade refused all the same says that the new Generation is
  #   pending on the old module, and how to finish or step back.
  # - no canister yet (installed can't be called), or an older protocol:
  #   `icp deploy`, then `install`, then `install --upgrade` if something is
  #   pending, else `verify`.
  class Deploy
    def initialize(installer:, runner:, salt_file:, lockfile:, cycles: nil, packed_module: nil, force: false,
                   allow_breaking: false)
      @packed_module = packed_module
      @breaking = Breaking.new(runner: runner, allow: allow_breaking, did: packed_module&.sub(/\.wasm\z/, ".did"))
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
        changed = !unchanged_module?
        lines = @installer.install(@lockfile, upgrade_after: { module: @packed_module, always: changed })
        report.concat(lines)
        if !pending?(lines) && !changed
          report << "the packed module is the one installed and nothing was sent: no upgrade"
        else
          report << "call icp deploy --mode upgrade"
          upgrade_after_install(report, lines)
        end
        report.concat(@installer.verify)
      else
        report << "the canister half is protocol #{protocol}: deploy, then install" if protocol
        report << "call icp deploy#{protocol ? ' --mode upgrade' : ''}"
        @breaking.deploy(report, mode: protocol ? "upgrade" : nil, cycles: protocol ? nil : @cycles)
        lines = @installer.install(@lockfile)
        report.concat(lines)
        report.concat(pending?(lines) ? @installer.install(@lockfile, upgrade: true) : @installer.verify)
      end
      report
    end

    private

    # The upgrade, which, when refused after install wrote a Generation,
    # says that it waits on the module the canister runs now.
    def upgrade_after_install(report, install_lines)
      @breaking.deploy(report)
    rescue Runner::CallError => e
      raise unless pending?(install_lines)

      raise Runner::CallError, [e.message, *pending_lines(e.message)].join("\n")
    end

    def pending_lines(message)
      running, pending = begin
        @installer.generations
      rescue StandardError
        []
      end
      pending = "#{pending} " if pending
      retry_note = message.match?(/out of cycles/i) ? " (top it up by more than the IC asks: a retry uploads the module again)" : ""
      back = running ? "ruby_wasm_ic_installer rollback <canister> #{running}" : "ruby_wasm_ic_installer rollback <canister> <running generation>"
      ["the upgrade was refused after install had sent: setup generation #{pending}is pending, on the module the " \
       "canister runs now, and loads at its next upgrade",
       "to finish: deal with what stopped the upgrade#{retry_note} and run deploy again: install sends nothing new, " \
       "and the upgrade boots the new module with that generation",
       "to step back instead: #{back} writes a generation with the running one's contents, so that an upgrade of " \
       "the module it runs now doesn't load what was installed for the new one"]
    end

    def pending?(install_lines) = install_lines.any? { _1.start_with?("upgrade the canister to load it") }

    # The packed module's sha256 is the installed module's hash.
    def unchanged_module?
      return false if @force || @packed_module.nil? || !File.file?(@packed_module)

      Digest::SHA256.file(@packed_module).hexdigest == @runner.module_hash
    end

    def write_salt
      Salt.write(@salt_file)
      "wrote a fresh salt to #{@salt_file}"
    end
  end
end
