# frozen_string_literal: true

# The off-chain half against the canister half, in memory (W29, Q8 to Q11):
# real .gem files, a real Gemfile.lock, the real canister half over a
# temporary /data, joined at the Runner seam.
RSpec.describe RubyWasmIcInstaller::Installer do
  def lockfile(*gems)
    specs = gems.map { |n, v| "    #{n} (#{v})" }.join("\n")
    RubyWasmIcInstaller::Lockfile.new("GEM\n  remote: https://rubygems.org/\n  specs:\n#{specs}\n\nPLATFORMS\n  ruby\n\n" \
                                      "DEPENDENCIES\n  roda\n")
  end

  around do |ex|
    Dir.mktmpdir do |dir|
      @factory = GemFactory.new(File.join(dir, "gems"))
      @canister = InMemoryCanister.new(File.join(dir, "data").tap { Dir.mkdir(_1) })
      @installer = described_class.new(runner: @canister,
                                       gem_files: RubyWasmIcInstaller::GemFiles.new(cache: File.join(dir, "cache"),
                                                                                     fetcher: @factory.fetcher))
      @factory.build("rack", "3.1.8", "lib/rack.rb" => "module Rack; VERSION = '3.1.8'; end\n",
                                      "lib/rack/utils.rb" => "# -*- encoding: binary -*-\nmodule Rack::Utils; end\n")
      @factory.build("roda", "3.109.0", "lib/roda.rb" => "class Roda; end\n")
      @factory.build("ruby_wasm_ic_minimal", "0.1.5",
                     "lib/ruby_wasm_ic_minimal.rb" => "module RubyWasmIcMinimal; end\n",
                     **%w[date encoding_constants stringio strscan].to_h { ["lib/ruby_wasm_ic_minimal/standins/#{_1}.rb", ""] })
      ex.run
    end
  end

  let(:lock) do
    lockfile(%w[rack 3.1.8], %w[roda 3.109.0], %w[ruby_wasm_ic_minimal 0.1.5], %w[stringio 3.1.2], %w[strscan 3.1.0])
  end

  it "installs a lock: skips the stand-ins' gems, sends, commits, writes the setup file" do
    report = @installer.install(lock)
    expect(report).to include(
      "skip stringio-3.1.2: ruby_wasm_ic_minimal stands in for stringio on a minimal canister",
      "skip strscan-3.1.0: ruby_wasm_ic_minimal stands in for strscan on a minimal canister",
      "setup generation 1 takes effect at the next upgrade",
      "upgrade the canister to load it (icp deploy --mode upgrade)"
    )
    expect(report.grep(/^send /).map { _1.split.at(1) }).to eq(%w[rack-3.1.8 roda-3.109.0 ruby_wasm_ic_minimal-0.1.5])
    expect(@factory.fetched).not_to include("stringio-3.1.2")
    expect(installed).to include(gems: %w[rack-3.1.8 roda-3.109.0 ruby_wasm_ic_minimal-0.1.5], pending: 1, running: nil)
    utils = File.join(@canister.dir, "gems/rack-3.1.8/lib/rack/utils.rb")
    expect(File.read(utils)).to start_with("# -*- encoding: binary -*-")
  end

  it "takes effect at the next upgrade: the boot loads the gems from /data" do
    @installer.install(lock)
    expect { require "roda" }.to raise_error(LoadError)
    @canister.upgrade!
    expect($LOAD_PATH[1, 3]).to eq(%w[rack-3.1.8 roda-3.109.0 ruby_wasm_ic_minimal-0.1.5]
                                     .map { File.join(@canister.dir, "gems", _1, "lib") })
    expect($LOAD_PATH.resolve_feature_path("roda")&.last).to eq(File.join(@canister.dir, "gems/roda-3.109.0/lib/roda.rb"))
    expect(@installer.status.first(3)).to eq(["running generation: 1", "pending generation: 1",
                                              "installed: rack-3.1.8, roda-3.109.0, ruby_wasm_ic_minimal-0.1.5"])
  end

  describe "the canister's cycles" do
    def status(cycles) = RubyWasmIcInstaller::Cycles::Status.new(cycles: cycles, idle_cycles_burned_per_day: 86_400_000,
                                                                 freezing_threshold: 1_000_000)

    it "refuses before the first call when the balance can't pay for every call and keep the freezing reserve" do
      @canister.cycles_status = status(1_000_000_000)
      expect { @installer.install(lock) }
        .to raise_error(described_class::Refused, /refused: nothing was sent: the canister is [\d_]+ cycles short of this install: top it up by at least [\d_]+ cycles \(icp canister top-up <canister> --amount \d+\), or pass --no-cycles-check/)
      expect(@canister.calls.map(&:first).uniq).to eq(["installed"])
    end

    it "sends when the balance covers the estimate and the reserve, and says so" do
      @canister.cycles_status = status(100_000_000_000)
      report = @installer.install(lock)
      expect(report).to include(match(/\Acycles: the canister has 100_000_000_000; this install's calls cost about [\d_]+ \(\d+ calls, [\d_]+ bytes\), and 1_000_000_000 must stay above its freezing threshold\z/))
      expect(installed[:gems]).to eq(%w[rack-3.1.8 roda-3.109.0 ruby_wasm_ic_minimal-0.1.5])
    end

    it "only warns in a dry run, and is skipped with --no-cycles-check" do
      @canister.cycles_status = status(1_000_000_000)
      expect(@installer.install(lock, dry_run: true))
        .to include(match(/\Awarning: install would be refused: the canister is [\d_]+ cycles short/))
      unchecked = described_class.new(runner: @canister, flags: { cycles_check: false },
                                      gem_files: RubyWasmIcInstaller::GemFiles.new(cache: File.join(@canister.dir, "../cache"),
                                                                                    fetcher: @factory.fetcher))
      expect(unchecked.install(lock).grep(/cycles/)).to eq([])
      expect(installed[:gems]).to eq(%w[rack-3.1.8 roda-3.109.0 ruby_wasm_ic_minimal-0.1.5])
    end

    it "with --upgrade, counts the upgrade too: the module's upload and install_code's prepaid instructions (0.9.4)" do
      Dir.mktmpdir do |dir|
        wasm = File.join(dir, "backend.wasm")
        File.binwrite(wasm, "\0" * 3_000_000)
        up = installer(config: config("packed_module: #{wasm}\n"))
        @canister.cycles_status = status(100_000_000_000)
        expect(up.install(lock, dry_run: true, upgrade: true))
          .to include("cycles: the upgrade after it uploads the module (3_000_000 bytes, 3 chunks) for about " \
                      "6_024_800_000, and install_code needs 300_005_000_000 in hand before it starts (its " \
                      "300_000_000_000 instructions, prepaid; what the upgrade doesn't use comes back)",
                      match(/\Awarning: deploy would be refused: the canister is [\d_]+ cycles short of this install and the upgrade after it/))
        expect { up.install(lock, upgrade: true) }
          .to raise_error(described_class::Refused, /refused: nothing was sent: the canister is [\d_]+ cycles short of this install and the upgrade after it/)
        expect(@canister.calls.map(&:first).uniq).to eq(["installed"])
        expect(@canister.deploys).to eq(0)
      end
    end

    it "names a move between Ruby series when the canister's record and the target disagree (0.9.5)" do
      allow(@installer).to receive(:running_record).and_return(double(series: "3.3"))
      expect(@installer.send(:series_move, double(ruby: "4.0"))).to eq(%w[3.3 4.0])
      expect(@installer.send(:series_move, double(ruby: "3.3"))).to be_nil
      expect(@installer.send(:series_move, double(ruby: nil))).to be_nil
    end

    it "goes on, saying so, when the balance can't be read, and doesn't check a run that sends no files" do
      expect(@installer.install(lock)).to include(match(/\Acycles: not checked: icp canister status gave no balance/))
      @canister.cycles_status = status(0)
      expect(@installer.install(lock).grep(/cycles/)).to eq([])
    end
  end

  it "sends nothing the second time" do
    @installer.install(lock)
    calls = @canister.calls.size
    expect(@installer.install(lock).last).to eq(
      "nothing to send: the canister has every locked gem and the setup file already names them"
    )
    expect(@canister.calls.size).to eq(calls + 1) # installed() only
  end

  it "plans without writing on a dry run" do
    report = @installer.install(lock, dry_run: true)
    expect(report).to include(match(/\Awould call install_put: 8 files, \d+ bytes\z/))
    expect(report.last).to eq("setup generation 1 takes effect at the next upgrade")
    expect(@canister.calls.map(&:first)).to eq(["installed"])
    expect(installed[:gems]).to eq([])
  end

  it "replaces a version, keeps the old one until prune, and prunes only what no boot needs" do
    one = installer(config: config("keep: 1\n"))
    one.install(lockfile(%w[rack 3.1.8]))
    @canister.upgrade!
    @factory.build("rack", "3.1.9", "lib/rack.rb" => "module Rack; VERSION = '3.1.9'; end\n")
    one.install(lockfile(%w[rack 3.1.9]))
    expect(one.status.first(3)).to eq(["running generation: 1", "pending generation: 2 (takes effect at the next upgrade)",
                                       "installed: rack-3.1.8, rack-3.1.9"])
    expect(one.prune).to eq(["nothing to prune: every installed version is named by the running or pending setup, " \
                             "or by the last 1 generation that ran"])
    @canister.upgrade!
    expect(one.prune(dry_run: true)).to eq(["would remove rack-3.1.8"])
    expect(one.prune).to eq(["remove rack-3.1.8: removed rack-3.1.8"])
    expect(installed[:gems]).to eq(["rack-3.1.9"])
  end

  it "shows the generations that ran, newest first, with their Boot outcome" do
    expect(@installer.status).to include("generations that ran: none")
    @installer.install(lockfile(%w[rack 3.1.8]))
    @canister.upgrade!
    expect(@installer.status).to include("generations that ran: 1 (boot not reported)")
    RubyWasmIcInstaller::Canister.boot_finished
    @factory.build("rack", "3.1.9", "lib/rack.rb" => "")
    @installer.install(lockfile(%w[rack 3.1.9]))
    @canister.upgrade!
    RubyWasmIcInstaller::Canister.boot_finished(RuntimeError.new("no database"))
    expect(@installer.status).to include("generations that ran: 2 (failed RuntimeError: no database), 1 (booted)")
  end

  it "keeps what the last 3 generations that ran name, by default, and says which generation keeps each" do
    %w[3.1.8 3.1.9 3.1.10 3.1.11].each do |v|
      @factory.build("rack", v, "lib/rack.rb" => "") unless v == "3.1.8"
      @installer.install(lockfile(["rack", v]))
      @canister.upgrade!
    end
    expect(@installer.prune).to eq(["keep rack-3.1.10 (named by generation 3)", "keep rack-3.1.9 (named by generation 2)",
                                    "remove rack-3.1.8: removed rack-3.1.8"])
    expect(installed[:gems]).to eq(%w[rack-3.1.10 rack-3.1.11 rack-3.1.9])
  end

  it "goes back by resending the previous lock while the old version is still there" do
    @installer.install(lockfile(%w[rack 3.1.8]))
    @factory.build("rack", "3.1.9", "lib/rack.rb" => "")
    @installer.install(lockfile(%w[rack 3.1.9]))
    report = @installer.install(lockfile(%w[rack 3.1.8]))
    expect(report.grep(/^send/)).to eq([])
    expect(installed).to include(pending: 3, load_paths: ["rack-3.1.8/lib"])
  end

  it "recovers from a run that stopped half way: the next run clears .partial and sends again" do
    @canister.fail_after(1) # installed() answers, the first install_put is lost
    expect { @installer.install(lock) }.to raise_error(RubyWasmIcInstaller::Runner::CallError, /lost/)
    @canister.fail_after(nil)
    put_files = ->(files) { install_put(files) }
    put_files.([{ path: "rack-3.1.8/lib/stale.rb", body: "stale" }])
    report = @installer.install(lock)
    expect(report).to include("call install_remove: clear rack-3.1.8 from .partial")
    expect(File.exist?(File.join(@canister.dir, "gems/rack-3.1.8/lib/stale.rb"))).to be(false)
    expect(installed[:partial]).to eq([])
  end

  it "reports a refusal from the canister, and the canister keeps nothing of the refused call" do
    stub_const("RubyWasmIcInstaller::BOOT_MANIFEST", { status_visibility: "public" }) # so installed answers
    IC.controller = false
    expect { @installer.install(lock) }.to raise_error(RubyWasmIcInstaller::Runner::CallError) { |e|
      expect(e.refusal).to eq("only a controller may install code")
    }
    IC.controller = true
    expect(installed).to include(gems: [], partial: [])
  end

  it "sends the stand-ins' gems too when ruby_wasm_ic_minimal is not in the lock, and refuses their extensions" do
    @factory.build("stringio", "3.1.2", { "lib/stringio.rb" => "", "ext/stringio/extconf.rb" => "" },
                   extensions: ["ext/stringio/extconf.rb"])
    expect { @installer.install(lockfile(%w[rack 3.1.8], %w[stringio 3.1.2])) }
      .to raise_error(RubyWasmIcInstaller::GemFiles::Refused, /stringio-3.1.2 has a C extension/)
  end

  it "neither sends nor refuses an Excluded Gem, and says why" do
    @factory.build("nokogiri", "1.16.7", { "lib/nokogiri.rb" => "", "ext/nokogiri/extconf.rb" => "" },
                   extensions: ["ext/nokogiri/extconf.rb"])
    config = config("exclude:\n  nokogiri: HTML parsing isn't used on the canister\n")
    report = installer(config: config).install(lockfile(%w[rack 3.1.8], %w[nokogiri 1.16.7]))
    expect(report).to include("exclude nokogiri-1.16.7: HTML parsing isn't used on the canister")
    expect(report.grep(/^send /).map { _1.split.at(1) }).to eq(%w[rack-3.1.8])
    expect(@factory.fetched).not_to include("nokogiri-1.16.7")
  end

  it "excludes a gem the Target would refuse, before refusing" do
    config = config("build: full\nexclude:\n  prism: built into Ruby\n")
    report = installer(config: config).install(lockfile(%w[rack 3.1.8], %w[prism 1.2.0]))
    expect(report).to include("exclude prism-1.2.0: built into Ruby")
  end

  it "warns when exclude: names a gem the lock doesn't hold, and refuses under strict" do
    config = config("exclude:\n  nokogiri: not used\n")
    expect(installer(config: config).install(lockfile(%w[rack 3.1.8]), dry_run: true))
      .to include("warning: exclude: names nokogiri, which the lock doesn't hold")
    expect { installer(config: config, flags: { strict: true }).install(lockfile(%w[rack 3.1.8])) }
      .to raise_error(described_class::Refused, /exclude: names nokogiri, which the lock doesn't hold/)
  end

  it "leaves Excluded Gems out of verify-init's entry points" do
    config = config("exclude:\n  roda: not used\n")
    expect(installer(config: config).entry_points(lockfile(%w[rack 3.1.8], %w[roda 3.109.0])))
      .to eq([%w[rack], []])
  end

  describe "the Installed Application" do
    def write(rel, body)
      path = File.join(@project, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
    end

    around do |ex|
      Dir.mktmpdir do |project|
        @project = project
        system("git", "init", "-q", project, exception: true)
        write("rails/config.ru", "run App\n")
        write("rails/config/application.rb", "class App; end\n")
        ex.run
      end
    end

    let(:with_app) { installer(config: config_in(@project, "application: rails\n")) }

    def config_in(dir, text)
      path = File.join(dir, RubyWasmIcInstaller::Config::FILE)
      File.write(path, text)
      RubyWasmIcInstaller::Config.read(path)
    end

    def digest = RubyWasmIcInstaller::AppFiles.new(File.join(@project, "rails")).prepare.digest

    it "is sent with the gems, committed, and named by the same setup generation" do
      d = digest
      report = with_app.install(lockfile(%w[rack 3.1.8]))
      expect(report).to include("send application #{d} (2 files, 23 bytes)", match(/\Asend rack-3.1.8 /),
                                "setup generation 1 takes effect at the next upgrade")
      expect(installed_all).to include(applications: [d], application: d, load_paths: ["rack-3.1.8/lib"])
      @canister.upgrade!
      expect(RubyWasmIcInstaller::Canister.application_dir).to eq(File.join(@canister.dir, "application", d))
      expect(File.read(File.join(RubyWasmIcInstaller::Canister.application_dir, "config.ru"))).to eq("run App\n")
    end

    it "sends nothing when the tree is unchanged, and a new version when it changes" do
      with_app.install(lockfile(%w[rack 3.1.8]))
      old = digest
      expect(with_app.install(lockfile(%w[rack 3.1.8]))).to include("application unchanged: #{old}")
      write("rails/config.ru", "run Other\n")
      report = with_app.install(lockfile(%w[rack 3.1.8]))
      expect(report).to include("send application #{digest} (2 files, 25 bytes)", "setup generation 2 takes effect at the next upgrade")
      expect(installed_all[:applications]).to contain_exactly(old, digest)
    end

    it "lists the files it would send on a dry run, and sends nothing" do
      report = with_app.install(lockfile(%w[rack 3.1.8]), dry_run: true)
      expect(report).to include("send application #{digest} (2 files, 23 bytes)", "  would send config.ru",
                                "  would send config/application.rb")
      expect(installed_all[:applications]).to eq([])
    end

    it "shows the running and pending versions in status" do
      first = digest
      with_app.install(lockfile(%w[rack 3.1.8]))
      expect(with_app.status).to include("application: pending #{first} (takes effect at the next upgrade)")
      @canister.upgrade!
      expect(with_app.status).to include("application: running #{first}")
      write("rails/config.ru", "run Other\n")
      with_app.install(lockfile(%w[rack 3.1.8]))
      expect(with_app.status).to include("application: running #{first}; pending #{digest} (takes effect at the next upgrade)")
      expect(@installer.status.grep(/\Aapplication:/)).to eq(["application: running #{first}; pending #{digest} (takes effect at the next upgrade)"])
    end

    it "prunes versions no setup or kept generation names" do
      one = installer(config: config_in(@project, "application: rails\nkeep: 1\n"))
      first = digest
      one.install(lockfile(%w[rack 3.1.8]))
      @canister.upgrade!
      write("rails/config.ru", "run Other\n")
      one.install(lockfile(%w[rack 3.1.8]))
      @canister.upgrade!
      expect(one.prune).to eq(["remove application/#{first}: removed application/#{first}"])
    end

    it "keeps what the last generations that ran name" do
      first = digest
      with_app.install(lockfile(%w[rack 3.1.8]))
      @canister.upgrade!
      write("rails/config.ru", "run Other\n")
      with_app.install(lockfile(%w[rack 3.1.8]))
      @canister.upgrade!
      expect(with_app.prune.first).to eq("keep application/#{first} (named by generation 1)")
    end

    it "fails install --upgrade and verify when the boot doesn't report its outcome" do
      allow(@canister).to receive(:deploy).and_wrap_original { |m| m.call }
      expect { with_app.install(lockfile(%w[rack 3.1.8]), upgrade: true) }
        .to raise_error(described_class::VerifyFailed) { |e|
          expect(e.lines).to include("boot: not reported, and an Installed Application needs it: call " \
                                     "RubyWasmIcInstaller::Canister.boot_finished at the end of the boot")
        }
      expect { with_app.verify }.to raise_error(described_class::VerifyFailed)
      RubyWasmIcInstaller::Canister.boot_finished
      expect(with_app.verify.last).to include("the boot reported it booted")
    end

    it "is refused by a canister half before protocol 5, before anything is sent" do
      @canister.protocol_four!
      expect { with_app.install(lockfile(%w[rack 3.1.8])) }
        .to raise_error(described_class::Refused, /protocol 4, which cannot install an Application: re-run `ruby_wasm_ic_installer setup`/)
      expect(@canister.calls.map(&:first)).to eq(["installed"])
    end
  end

  describe "rollback" do
    before do
      @factory.build("rack", "3.1.9", "lib/rack.rb" => "")
      @factory.build("rack", "3.1.10", "lib/rack.rb" => "")
    end

    def ran(version, outcome = nil)
      @installer.install(lockfile(["rack", version]))
      @canister.upgrade!
      RubyWasmIcInstaller::Canister.boot_finished(outcome)
    end

    it "writes a new generation with the contents of the one before the running one, by default" do
      ran("3.1.8")
      ran("3.1.9")
      report = @installer.rollback
      expect(report).to include("rollback: generation 3 has generation 1's contents (rack-3.1.8/lib)",
                                "setup generation 3 takes effect at the next upgrade")
      expect(installed).to include(pending: 3, load_paths: ["rack-3.1.8/lib"])
      expect(@installer.status).to include("pending generation: 3 (a rollback to 1; takes effect at the next upgrade)")
      @canister.upgrade!
      expect(installed).to include(running: 3)
    end

    it "takes a generation, and with upgrade deploys and checks the boot" do
      ran("3.1.8")
      ran("3.1.9")
      ran("3.1.10")
      allow(@canister).to receive(:deploy).and_wrap_original do |m|
        m.call
        RubyWasmIcInstaller::Canister.boot_finished
      end
      report = @installer.rollback(1, upgrade: true)
      expect(report).to include("rollback: generation 4 has generation 1's contents (rack-3.1.8/lib)",
                                "call icp deploy --mode upgrade")
      expect(installed).to include(running: 4)
    end

    it "plans without writing on a dry run" do
      ran("3.1.8")
      ran("3.1.9")
      expect(@installer.rollback(dry_run: true)).to include("would call install_commit: write setup generation 3 (1 load paths)")
      expect(installed[:pending]).to eq(2)
    end

    it "refuses a generation that didn't run, the running one, one whose boot failed, or one with pruned contents" do
      expect { @installer.rollback }.to raise_error(RubyWasmIcInstaller::Error, /no generation before the running one has run/)
      ran("3.1.8")
      expect { @installer.rollback(1) }.to raise_error(described_class::Refused, /generation 1 is the running one/)
      expect { @installer.rollback(7) }.to raise_error(described_class::Refused, /generation 7 hasn't run on this canister/)
      ran("3.1.9", RuntimeError.new("no database"))
      ran("3.1.10")
      expect { @installer.rollback(2) }
        .to raise_error(described_class::Refused, /generation 2's boot failed \(RuntimeError: no database\)/)
      installer(config: config("keep: 1\n")).prune
      expect { @installer.rollback(1) }.to raise_error(described_class::Refused, /rack-3.1.8, which generation 1 names, is no longer installed/)
    end

    it "goes back to the running generation past a pending one that never ran, on any Ruby (0.9.4)" do
      IC.const_set(:BUILD, "full")
      IC.const_set(:RELEASE, "0.18.0")
      @canister.build = "full"
      @canister.release = "0.18.0"
      ran("3.1.8")
      @installer.install(lockfile(%w[rack 3.1.9]))
      report = @installer.rollback(1)
      expect(report).to include("rollback: generation 3 has generation 1's contents (rack-3.1.8/lib)")
      expect(installed).to include(running: 1, pending: 3, load_paths: ["rack-3.1.8/lib"])
      expect { @installer.rollback(1) }
        .to raise_error(described_class::Refused, /the pending generation 3 already has the running generation 1's contents/)
    ensure
      %i[BUILD RELEASE].each { IC.send(:remove_const, _1) if IC.const_defined?(_1) }
    end

    it "refuses every Rollback on a canister running a Release that publishes two Rubies, as 0.9.x can't tell which ran" do
      IC.const_set(:BUILD, "full")
      IC.const_set(:RELEASE, "0.18.0")
      @canister.build = "full"
      @canister.release = "0.18.0"
      ran("3.1.8")
      ran("3.1.9")
      expect { @installer.rollback(1, dry_run: true) }
        .to raise_error(described_class::Refused, /runs Release 0.18.0, which publishes more than one Ruby.*install instead/)
    ensure
      %i[BUILD RELEASE].each { IC.send(:remove_const, _1) if IC.const_defined?(_1) }
    end

    it "refuses a generation that ran on another Target" do
      IC.const_set(:BUILD, "full")
      IC.const_set(:RELEASE, "0.14.0")
      ran("3.1.8")
      IC.send(:remove_const, :RELEASE)
      IC.const_set(:RELEASE, "0.15.0")
      @canister.build = "full"
      @canister.release = "0.15.0"
      ran("3.1.9")
      expect { @installer.rollback }
        .to raise_error(described_class::Refused, /generation 1 ran on full 0.14.0; this canister runs full 0.15.0: install instead/)
    ensure
      %i[BUILD RELEASE].each { IC.send(:remove_const, _1) if IC.const_defined?(_1) }
    end

    it "is refused by a canister half before protocol 5" do
      @canister.protocol_four!
      expect { @installer.rollback }.to raise_error(RubyWasmIcInstaller::Error, /protocol 4, which records no generations that ran/)
    end
  end

  it "batches a large install over several calls under the budget" do
    @factory.build("big", "1.0.0", (1..30).to_h { ["lib/big/f#{_1}.rb", "x" * 5_000] })
    small = described_class.new(runner: @canister,
                                gem_files: RubyWasmIcInstaller::GemFiles.new(cache: Dir.mktmpdir, fetcher: @factory.fetcher),
                                budget: 40_000)
    small.install(lockfile(%w[big 1.0.0]))
    puts_ = @canister.calls.select { _1.first == "install_put" }
    expect(puts_.size).to be >= 4
    expect(puts_.map { _1[1] }).to all(be <= 40_000)
    expect(Dir.children(File.join(@canister.dir, "gems/big-1.0.0/lib/big")).size).to eq(30)
  end

  def installed_all
    RubyWasmIcInstaller::Candid.record(
      RubyWasmIcInstaller::Candid.decode(@canister.call("installed", RubyWasmIcInstaller::Candid.empty_args)).first,
      :applications, :application, :load_paths
    )
  end

  def config(text)
    Dir.mktmpdir do |dir|
      path = File.join(dir, RubyWasmIcInstaller::Config::FILE)
      File.write(path, text)
      RubyWasmIcInstaller::Config.read(path)
    end
  end

  def installer(**opts)
    described_class.new(runner: @canister, gem_files: RubyWasmIcInstaller::GemFiles.new(cache: Dir.mktmpdir, fetcher: @factory.fetcher),
                        **opts)
  end

  def installed
    RubyWasmIcInstaller::Candid.record(
      RubyWasmIcInstaller::Candid.decode(@canister.call("installed", RubyWasmIcInstaller::Candid.empty_args)).first,
      :running, :pending, :gems, :partial, :load_paths
    )
  end
end
