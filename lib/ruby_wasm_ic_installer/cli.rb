# frozen_string_literal: true

require "optparse"

module RubyWasmIcInstaller
  # The command: `ruby_wasm_ic_installer <install|status|verify|prune|rollback|setup|pack|deploy|secrets> ...`.
  class CLI
    USAGE = <<~TEXT
      Usage:
        ruby_wasm_ic_installer install CANISTER [--lock Gemfile.lock] [--dry-run] [--upgrade [--allow-breaking]] [icp options]
        ruby_wasm_ic_installer status  CANISTER [icp options]
        ruby_wasm_ic_installer verify  CANISTER [icp options]
        ruby_wasm_ic_installer verify-init [--lock Gemfile.lock] [--yes]
        ruby_wasm_ic_installer prune   CANISTER [--dry-run] [icp options]
        ruby_wasm_ic_installer rollback CANISTER [GENERATION] [--dry-run] [--upgrade [--allow-breaking]] [icp options]
        ruby_wasm_ic_installer setup   APP_DIR  [--yes | --check]
        ruby_wasm_ic_installer pack    APP_DIR  [--out WASM | --did | --fetch]
        ruby_wasm_ic_installer deploy  CANISTER [--lock Gemfile.lock] [--out WASM] [--cycles N] [--force] [--allow-breaking] [icp options]
        ruby_wasm_ic_installer secrets set    CANISTER NAME [--from-env VAR] [icp options]   (else the value on stdin)
        ruby_wasm_ic_installer secrets remove CANISTER NAME [icp options]

      install  sends the lock's pure-Ruby gems the canister lacks, and the config's
               application: folder, then the setup file that loads them; it takes
               effect at the next upgrade, or at once with --upgrade (icp deploy
               --mode upgrade, then verify). The lock is --lock, else the
               application: folder's Gemfile.lock, else ./Gemfile.lock
      status   what the canister has installed, running and pending; the target
               Build and Release; gems the target refuses; the boot's load failures
      verify   requires the names in the config's verify: list on the canister,
               and reports the boot's load failures; exits 1 if any failed
      verify-init  writes the front-door require names of the lock's gems into
               the config's verify: list, for you to edit
      prune    removes every version neither the running nor the pending setup names,
               nor the last keep: (3) generations that ran
      rollback writes a new generation with the contents of one that ran before (by
               default the one before the running one); it takes effect at the next
               upgrade, or at once with --upgrade
      setup    wires the Installer's methods into an Application (ic-interface.rb,
               app.rb, vendor/ruby_wasm_ic_installer/, boot_manifest.rb)
      pack     compiles the Boot Manifest into the Application (boot_manifest.rb),
               fetches the config's Build and Release's Base Module and packer, checks
               their sha256s, checks each Declared Method has a top-level method, and
               packs; --fetch fetches and checks only; --did writes
               the Committed interface (ic-interface.did) only
      deploy   writes a fresh salt, then installs and deploys in the order that spends
               the fewest upgrades, then verifies; no upgrade at all when the packed
               module is the installed one and nothing was sent (--force: deploy anyway).
               It refuses before sending anything when the canister can't pay for the
               install and the upgrade after it (see --no-cycles-check)
      secrets  set: sends a Provided Secret the config declares, read from stdin or
               --from-env; remove: removes a kept secret (a Drawn one is drawn again).
               Either takes effect at the next boot

      icp options, passed to `icp canister call`:
        -e, --environment ENV   -n, --network NETWORK   --identity NAME
        --project-root DIR      the icp project (icp's --project-root-override)
        --icp PATH              the icp command (default: icp)
      Other options:
        --cache DIR             where fetched .gem files are kept
                                (default: ~/.cache/ruby_wasm_ic_installer)
        --build minimal|full    the target Build (else the config, else the canister's report,
                                else minimal)
        --release VERSION       the target Release, likewise
        --ruby 3.3|4.0          the target's Ruby series, likewise (else the Release's own; 4.0 from 0.18.0)
        --strict                refuse, not warn, when a linked gem's locked version is not the one the
                                Build links, or when the target is assumed (or strict: true in the config)
        --no-cycles-check       send even when the canister's balance looks too low for the whole
                                install, and for deploy and install --upgrade the upgrade after it
                                (read with icp canister status; refused first, nothing sent)
        --config PATH           the config file (default: #{Config::FILE} in the project root)
        --budget BYTES          the largest batch, in bytes of Candid (default: #{Plan::DEFAULT_BUDGET})
        --out WASM              where pack writes the module (else the config's packed_module)
        --cycles N              the cycles deploy creates a new canister with (icp deploy --cycles);
                                never a top-up: an existing canister gets nothing from it (top up with
                                icp canister top-up <canister> --amount N)
        --allow-breaking        let this upgrade break the Candid interface (passes --yes to icp
                                deploy); without it a breaking upgrade stops, naming the methods
        -h, --help, --version
    TEXT

    def self.start(argv, out: $stdout, err: $stderr, input: $stdin, runner: nil, gem_files: nil, fetch: nil, spawn: nil)
      new(out: out, err: err, input: input, runner: runner, gem_files: gem_files, fetch: fetch, spawn: spawn).run(argv)
    end

    def initialize(out:, err:, input:, runner:, gem_files:, fetch: nil, spawn: nil)
      @fetch = fetch
      @spawn = spawn
      @out = out
      @err = err
      @input = input
      @runner = runner
      @gem_files = gem_files
    end

    # The exit status.
    def run(argv)
      opts = { lock: nil, icp: "icp", icp_args: [], dry_run: false, yes: false, check: false,
               upgrade: false, flags: {}, config: nil, project_root: nil, out: nil, did: false, fetch: false,
               from_env: nil, cycles: nil, force: false, allow_breaking: false,
               cache: File.join(Dir.home, ".cache", "ruby_wasm_ic_installer"), budget: Plan::DEFAULT_BUDGET }
      args = parser(opts).parse(argv)
      return 0 if opts[:done]

      command = args.shift
      return secrets(args, opts) if command == "secrets"

      target = args.shift
      generation = rollback_generation(args.shift) if command == "rollback" && args.any?
      raise Error, "#{USAGE}\nunexpected: #{args.join(' ')}" unless args.empty?
      raise Error, USAGE if command.nil? || (target.nil? && command != "verify-init")
      if opts[:allow_breaking] && !(command == "deploy" || (%w[install rollback].include?(command) && opts[:upgrade]))
        raise Error, "--allow-breaking is for an upgrade: deploy, or install or rollback with --upgrade"
      end

      case command
      when "setup" then setup(target, opts)
      when "pack" then pack(target, opts)
      when "deploy" then report(deploy(target, opts))
      when "install" then report(installer(target, opts).install(Lockfile.read(lock(opts)), dry_run: opts[:dry_run],
                                                                             upgrade: opts[:upgrade]))
      when "status" then report(installer(target, opts).status)
      when "verify" then report(installer(target, opts).verify)
      when "verify-init" then verify_init(opts)
      when "prune" then report(installer(target, opts).prune(dry_run: opts[:dry_run]))
      when "rollback" then report(installer(target, opts).rollback(generation, dry_run: opts[:dry_run],
                                                                                upgrade: opts[:upgrade]))
      else raise Error, "#{USAGE}\nunknown command: #{command}"
      end
    rescue Installer::VerifyFailed => e
      e.lines.each { @out.puts(_1) }
      @err.puts(e.message)
      1
    rescue Error, OptionParser::ParseError => e
      @err.puts(e.message)
      e.is_a?(Runner::CallError) || e.is_a?(AppSetup::Aborted) ? 1 : 2
    end

    private

    def parser(opts)
      OptionParser.new do |o|
        o.banner = USAGE
        o.on("--lock PATH") { opts[:lock] = _1 }
        o.on("--dry-run") { opts[:dry_run] = true }
        o.on("--yes") { opts[:yes] = true }
        o.on("--upgrade") { opts[:upgrade] = true }
        o.on("--build BUILD") { opts[:flags][:build] = Config.check_build(_1, "--build") }
        o.on("--release VERSION") { opts[:flags][:release] = Config.check_release(_1, "--release") }
        o.on("--ruby SERIES") { opts[:flags][:ruby] = Config.check_ruby(_1, "--ruby") }
        o.on("--config PATH") { opts[:config] = _1 }
        o.on("--strict") { opts[:flags][:strict] = true }
        o.on("--no-cycles-check") { opts[:flags][:cycles_check] = false }
        o.on("--check") { opts[:check] = true }
        o.on("--icp PATH") { opts[:icp] = _1 }
        o.on("--cache DIR") { opts[:cache] = _1 }
        o.on("--budget BYTES", Integer) { opts[:budget] = _1 }
        o.on("--out WASM") { opts[:out] = _1 }
        o.on("--did") { opts[:did] = true }
        o.on("--fetch") { opts[:fetch] = true }
        o.on("--from-env VAR") { opts[:from_env] = _1 }
        o.on("--cycles N") { opts[:cycles] = _1 }
        o.on("--force") { opts[:force] = true }
        o.on("--allow-breaking") { opts[:allow_breaking] = true }
        o.on("-e", "--environment ENV") { opts[:icp_args] += ["-e", _1] }
        o.on("-n", "--network NETWORK") { opts[:icp_args] += ["-n", _1] }
        o.on("--identity NAME") { opts[:icp_args] += ["--identity", _1] }
        o.on("--project-root DIR") do
          opts[:icp_args] += ["--project-root-override", _1]
          opts[:project_root] = _1
        end
        o.on("-h", "--help") { @out.puts(USAGE) || opts[:done] = true }
        o.on("--version") { @out.puts(VERSION) || opts[:done] = true }
      end
    end

    def installer(canister, opts)
      runner = @runner || Runner.new(canister: canister, icp: opts[:icp], icp_args: opts[:icp_args])
      Installer.new(runner: runner, gem_files: @gem_files || GemFiles.new(cache: opts[:cache]), budget: opts[:budget],
                    config: config(opts), flags: opts[:flags], allow_breaking: opts[:allow_breaking])
    end

    def rollback_generation(arg)
      raise Error, "rollback takes a generation number, not #{arg.inspect}" unless arg.match?(/\A\d+\z/)

      arg.to_i
    end

    def config_path(opts) = opts[:config] || Config.default_path(opts[:project_root])

    def config(opts) = Config.read(config_path(opts))

    # --lock, else the Installed Application's Gemfile.lock, else ./Gemfile.lock.
    def lock(opts)
      opts[:lock] || ((app = config(opts).application) ? File.join(app, "Gemfile.lock") : "Gemfile.lock")
    end

    # Writes the lock's gems' front-door names into the config's verify: list.
    # It keeps the other keys but not comments, and does not overwrite a list
    # that is already there without --yes.
    def verify_init(opts)
      path = config_path(opts)
      found, unresolved = installer(nil, opts).entry_points(Lockfile.read(lock(opts)))
      data = File.file?(path) ? (YAML.safe_load_file(path) || {}) : {}
      Config.new(data, path: path) # a malformed file stops here
      if Array(data["verify"]).any? && !opts[:yes]
        raise Error, "#{path} already has a verify: list; run again with --yes to replace it"
      end

      File.write(path, YAML.dump(data.merge("verify" => found)))
      @out.puts("wrote #{path}: verify: #{found.join(', ')}")
      unresolved.each { @out.puts("no front door found for #{_1}: add its require name by hand if the app needs it") }
      0
    end

    def setup(dir, opts)
      s = AppSetup.new(dir, io: @out, input: @input, manifest: BootManifest.new(config(opts)))
      return s.check if opts[:check]

      s.run(yes: opts[:yes])
      0
    end

    def pack(dir, opts)
      p = Pack.new(config: config(opts), cache: opts[:cache], io: @out, fetch: @fetch, spawn: @spawn)
      if opts[:fetch]
        base, packer = p.fetch
        @out.puts("fetched and checked #{base} and #{packer}")
      elsif opts[:did]
        p.did(dir)
      else
        out = opts[:out] || config(opts).packed_module
        raise Error, "pack needs --out WASM, or packed_module: in the config: where the module goes (in a folder of its own)" unless out

        p.run(dir, out: out)
      end
      0
    end

    def deploy(canister, opts)
      runner = @runner || Runner.new(canister: canister, icp: opts[:icp], icp_args: opts[:icp_args])
      out = opts[:out] || config(opts).packed_module
      Deploy.new(installer: installer(canister, opts), runner: runner, salt_file: config(opts).salt_file(out),
                 lockfile: Lockfile.read(lock(opts)), cycles: opts[:cycles], packed_module: out, force: opts[:force],
                 allow_breaking: opts[:allow_breaking]).run
    end

    # `secrets set CANISTER NAME` / `secrets remove CANISTER NAME`.
    def secrets(args, opts)
      sub, canister, name, *rest = args
      unless %w[set remove].include?(sub) && canister && name && rest.empty?
        raise Error, "#{USAGE}\nsecrets takes set or remove, a canister and a name"
      end
      return report(installer(canister, opts).secret_remove(name)) if sub == "remove"

      value =
        if opts[:from_env]
          ENV.fetch(opts[:from_env]) { raise Error, "--from-env #{opts[:from_env]}: no such variable here" }
        else
          @input.read.to_s.chomp
        end
      report(installer(canister, opts).secret_set(name, value))
    end

    def report(lines)
      lines.each { @out.puts(_1) }
      0
    end
  end
end
