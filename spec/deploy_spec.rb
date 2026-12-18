# frozen_string_literal: true

require "digest"

# `deploy` (0.7.0, decision 15) against the canister half in memory: the
# salt, and the order that spends the fewest upgrades.
RSpec.describe RubyWasmIcInstaller::Deploy do
  around do |ex|
    Dir.mktmpdir do |dir|
      @dir = dir
      @factory = GemFactory.new(File.join(dir, "gems"))
      @factory.build("rack", "3.1.8", "lib/rack.rb" => "module Rack; end\n")
      @canister = InMemoryCanister.new(File.join(dir, "data").tap { Dir.mkdir(_1) })
      ex.run
    end
  end

  let(:lock) do
    RubyWasmIcInstaller::Lockfile.new("GEM\n  remote: https://rubygems.org/\n  specs:\n    rack (3.1.8)\n\nPLATFORMS\n  ruby\n\n" \
                                      "DEPENDENCIES\n  rack\n")
  end
  let(:salt) { File.join(@dir, ".ruby_wasm_ic_salt") }

  def deploy(runner: @canister, **opts)
    installer = RubyWasmIcInstaller::Installer.new(
      runner: runner, gem_files: RubyWasmIcInstaller::GemFiles.new(cache: File.join(@dir, "cache"), fetcher: @factory.fetcher)
    )
    described_class.new(installer: installer, runner: runner, salt_file: salt, lockfile: lock, cycles: "2t", **opts).run
  end

  describe "with the packed module already installed" do
    let(:wasm) { File.join(@dir, "deploy/backend.wasm").tap { FileUtils.mkdir_p(File.dirname(_1)) && File.write(_1, "module") } }

    before { @canister.module_hash = Digest::SHA256.file(wasm).hexdigest }

    it "doesn't upgrade when nothing was sent either, and verifies" do
      deploy(packed_module: wasm)
      expect(@canister.deploys).to eq(1)
      report = deploy(packed_module: wasm)
      expect(@canister.deploys).to eq(1)
      expect(report).to include("the packed module is the one installed and nothing was sent: no upgrade")
    end

    it "upgrades when install sent something, or with force" do
      expect(deploy(packed_module: wasm)).to include("call icp deploy --mode upgrade")
      deploy(packed_module: wasm, force: true)
      expect(@canister.deploys).to eq(2)
    end

    it "upgrades when the packed module differs" do
      deploy(packed_module: wasm)
      File.write(wasm, "another module")
      deploy(packed_module: wasm)
      expect(@canister.deploys).to eq(2)
    end
  end

  it "writes a fresh salt, mode 0600, every time, and never prints it" do
    report = deploy
    first = File.binread(salt)
    expect(first).to match(/\A\h{64}\z/)
    expect(File.stat(salt).mode & 0o777).to eq(0o600)
    deploy
    expect(File.binread(salt)).not_to eq(first)
    expect(report.join("\n")).not_to include(first)
  end

  it "installs first and upgrades once on a canister that speaks this protocol" do
    report = deploy
    expect(@canister.deploys).to eq(1)
    expect(report).to include("install first: the upgrade that icp deploy makes boots the new module and Generation together",
                              "call icp deploy --mode upgrade")
    expect(@canister.calls.map(&:first)).to eq(%w[installed installed install_put install_commit install_commit installed])
    expect(RubyWasmIcInstaller::Canister.running_generation).to eq(1)
  end

  it "deploys first, then installs and upgrades, on an older canister half" do
    @canister.protocol_five!
    report = deploy
    expect(report).to include("the canister half is protocol 5: deploy, then install")
    expect(@canister.deploys).to eq(2)
  end

  it "deploys first, creating the canister, when installed can't be called" do
    runner = @canister
    calls = 0
    flaky = Object.new
    flaky.define_singleton_method(:call) do |m, a, query: false|
      calls += 1
      raise RubyWasmIcInstaller::Runner::CallError, "installed: canister not found" if calls == 1

      runner.call(m, a, query: query)
    end
    deploys = []
    flaky.define_singleton_method(:deploy) { |**kw| deploys << kw && runner.deploy }
    report = deploy(runner: flaky)
    expect(report).to include("installed could not be called (installed: canister not found): deploying first", "call icp deploy")
    expect(deploys.first).to eq(mode: nil, cycles: "2t")
  end

  describe "the cycles for the whole deploy (0.9.4)" do
    let(:wasm) { File.join(@dir, "deploy/backend.wasm").tap { FileUtils.mkdir_p(File.dirname(_1)) && File.binwrite(_1, "\0" * 26_000_000) } }

    def status(cycles) = RubyWasmIcInstaller::Cycles::Status.new(cycles: cycles, idle_cycles_burned_per_day: 86_400_000,
                                                                 freezing_threshold: 1_000_000)

    it "refuses before sending anything when the canister can pay for the install but not the upgrade" do
      @canister.cycles_status = status(200_000_000_000)
      expect { deploy(packed_module: wasm) }
        .to raise_error(RubyWasmIcInstaller::Installer::Refused,
                        /uploads the module \(26_000_000 bytes, 25 chunks\).*nothing was sent: the canister is [\d_]+ cycles short of this install and the upgrade after it/m)
      expect(@canister.calls.map(&:first).uniq).to eq(["installed"])
      expect(@canister.deploys).to eq(0)
    end

    it "deploys when the balance covers both" do
      @canister.cycles_status = status(500_000_000_000)
      report = deploy(packed_module: wasm)
      expect(report).to include(match(/\Acycles: the upgrade after it uploads the module/))
      expect(@canister.deploys).to eq(1)
    end

    it "checks an upgrade of the module alone, when install sends nothing" do
      deploy(packed_module: wasm)
      File.binwrite(wasm, "\1" * 26_000_000)
      @canister.cycles_status = status(1_000_000_000)
      expect { deploy(packed_module: wasm) }.to raise_error(RubyWasmIcInstaller::Installer::Refused, /short of this install and the upgrade after it/)
      expect(@canister.deploys).to eq(1)
    end

    it "counts no upgrade when there will be none" do
      deploy(packed_module: wasm)
      @canister.module_hash = Digest::SHA256.file(wasm).hexdigest
      @canister.cycles_status = status(0)
      expect(deploy(packed_module: wasm).grep(/cycles/)).to eq([])
    end
  end

  it "says, when the upgrade is refused after install sent, that the new generation is pending and how to step back" do
    deploy
    allow(@canister).to receive(:deploy)
      .and_raise(RubyWasmIcInstaller::Runner::CallError, "icp deploy backend --mode upgrade failed (icp-cli's message follows):\n" \
                                                         "Canister x is out of cycles: please top up the canister with at least 86_048_083_464 additional cycles")
    @factory.build("rack", "3.1.9", "lib/rack.rb" => "")
    newer = RubyWasmIcInstaller::Lockfile.new("GEM\n  remote: https://rubygems.org/\n  specs:\n    rack (3.1.9)\n\nPLATFORMS\n  ruby\n\n" \
                                          "DEPENDENCIES\n  rack\n")
    installer = RubyWasmIcInstaller::Installer.new(
      runner: @canister, gem_files: RubyWasmIcInstaller::GemFiles.new(cache: File.join(@dir, "cache"), fetcher: @factory.fetcher)
    )
    run = described_class.new(installer: installer, runner: @canister, salt_file: salt, lockfile: newer)
    expect { run.run }.to raise_error(RubyWasmIcInstaller::Runner::CallError) { |e|
      expect(e.message.lines.map(&:chomp)).to include(
        "the upgrade was refused after install had sent: setup generation 2 is pending, on the module the canister runs now, and loads at its next upgrade",
        "to finish: deal with what stopped the upgrade (top it up by more than the IC asks: a retry uploads the module again) " \
        "and run deploy again: install sends nothing new, and the upgrade boots the new module with that generation",
        "to step back instead: ruby_wasm_ic_installer rollback <canister> 1 writes a generation with the running one's contents, " \
        "so that an upgrade of the module it runs now doesn't load what was installed for the new one"
      )
    }
  end

  it "speaks the protocol the canister half it vendors speaks" do
    expect(RubyWasmIcInstaller::CANISTER_PROTOCOL).to eq(RubyWasmIcInstaller::Canister::PROTOCOL)
  end
end
