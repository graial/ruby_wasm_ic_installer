# frozen_string_literal: true

require "rake"
require "shellwords"
require_relative "../ruby_wasm_ic_installer"

module RubyWasmIcInstaller
  # Rake tasks for an icp project (decision 16). In a Rakefile:
  #
  #   require "ruby_wasm_ic_installer/tasks"
  #   RubyWasmIcInstaller::Tasks.new(canister: "backend", app: "backend")
  #
  # (pack writes to the config's packed_module:, or to `out:` if given)
  #
  # defines, under `ic:` (or with `namespace: nil`, bare):
  #   ic:setup  ic:pack  ic:did  ic:deploy[env]  ic:gems[env]  ic:secrets:set[name,env]
  #   ic:network:start  ic:network:stop  ic:logs[env]
  # Each calls the command of the same name, so the Rakefile and the command
  # line can't behave differently; network:* and logs call icp. `env` is the
  # icp environment (`-e`), e.g. `ic` for mainnet.
  class Tasks
    include Rake::DSL

    # `canister`: the icp canister name; `app`: the Application's folder;
    # `out`: where pack writes the module; `exe`: the command (default: this
    # gem's); `icp`: the icp command.
    def initialize(canister:, app:, out: nil, namespace: "ic", exe: nil, icp: "icp")
      @canister = canister
      @app = app
      @out = out
      @exe = exe || [RbConfig.ruby, File.expand_path("../../exe/ruby_wasm_ic_installer", __dir__)]
      @icp = icp
      namespace ? self.namespace(namespace) { define } : define
    end

    private

    def run(*args) = sh(Shellwords.join([*Array(@exe), *args]))

    def icp(*args) = sh(Shellwords.join([@icp, *args]))

    def env_args(args) = args[:env] ? ["-e", args[:env]] : []

    def define
      desc "wire the Installer into #{@app} (ic-interface.rb, app.rb, vendor/, boot_manifest.rb)"
      task(:setup) { run("setup", @app, "--yes") }

      desc "compile the Boot Manifest, fetch and check the pinned Base Module and packer, and pack #{@app}"
      task(:pack) { run("pack", @app, *(@out ? ["--out", @out] : [])) }

      desc "write #{@app}'s Committed interface, ic-interface.did"
      task(:did) { run("pack", @app, "--did") }

      desc "deploy #{@canister}: fresh salt, install and deploy in the fewest upgrades, verify"
      task(:deploy, [:env]) { |_, a| run("deploy", @canister, *(@out ? ["--out", @out] : []), *env_args(a)) }

      desc "send the lock's gems and the Installed Application to #{@canister}, and upgrade"
      task(:gems, [:env]) { |_, a| run("install", @canister, "--upgrade", *env_args(a)) }

      namespace :secrets do
        desc "send a Provided Secret to #{@canister} (the value on stdin)"
        task(:set, %i[name env]) do |_, a|
          raise ArgumentError, "ic:secrets:set[NAME] needs a name" unless a[:name]

          run("secrets", "set", @canister, a[:name], *env_args(a))
        end
      end

      namespace :network do
        desc "start the local icp network"
        task(:start) { icp("network", "start", "-d") }

        desc "stop the local icp network"
        task(:stop) { icp("network", "stop") }
      end

      desc "show #{@canister}'s logs"
      task(:logs, [:env]) { |_, a| icp("canister", "logs", @canister, *env_args(a)) }
    end
  end
end
