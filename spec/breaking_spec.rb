# frozen_string_literal: true

require "stringio"

# --allow-breaking (0.7.4): icp deploy's Candid check, and the one flag that
# passes --yes through, against the canister half in memory.
RSpec.describe RubyWasmIcInstaller::Breaking do
  CHECK = <<~TEXT
    Candid interface compatibility check failed for canister 'backend'.
    You are making a BREAKING change. Other canisters or frontend clients relying on your canister may stop working.

    Method build_info_minimal_info is only in the expected type

    Use --yes to bypass this check.
  TEXT

  INSTALLED = <<~DID
    type Info = record { build : text; "release" : text };
    // the old interface
    service : {
      build_info_minimal_info : () -> (Info) query;
      counter : () -> (nat) query;
      "old_echo" : (record { a : text; b : vec nat }) -> (text);
      install_installed : () -> (text) query;
    }
  DID

  PACKED = <<~DID
    service : (record { owner : principal }) -> {
      counter : () -> (nat) query;
      install_installed : () -> (text) query;
    };
  DID

  # The canister in memory behind a runner whose deploy stops at the check
  # unless given yes: true, as icp-cli does when it isn't on a terminal.
  class CheckingRunner < SimpleDelegator
    attr_reader :yeses

    def initialize(canister, installed: INSTALLED)
      super(canister)
      @installed = installed
      @yeses = []
    end

    def deploy(yes: false, **opts)
      @yeses << yes
      raise RubyWasmIcInstaller::Runner::Breaking.new("icp deploy backend --mode upgrade failed (icp-cli's message follows):\n#{CHECK.strip}",
                                                      details: ["Method build_info_minimal_info is only in the expected type"]) unless yes

      __getobj__.deploy(**opts)
    end

    def metadata(name) = name == "candid:service" ? @installed : nil
  end

  around do |ex|
    Dir.mktmpdir do |dir|
      @dir = dir
      @canister = InMemoryCanister.new(File.join(dir, "data").tap { Dir.mkdir(_1) })
      @did = File.join(dir, "deploy/backend.did")
      FileUtils.mkdir_p(File.dirname(@did))
      File.write(@did, PACKED)
      ex.run
    end
  end

  it "reads a .did's method names, quoted or not, past comments, records and init args" do
    expect(described_class.methods_of(INSTALLED)).to eq(%w[build_info_minimal_info counter old_echo install_installed])
    expect(described_class.methods_of(PACKED)).to eq(%w[counter install_installed])
    expect(described_class.methods_of("service : {}\n")).to eq([])
    expect(described_class.methods_of("type A = nat;")).to eq([])
  end

  it "refuses a breaking upgrade without --allow-breaking, naming every dropped method, and upgrades nothing" do
    runner = CheckingRunner.new(@canister)
    expect { described_class.new(runner: runner, did: @did).deploy([]) }
      .to raise_error(RubyWasmIcInstaller::Runner::CallError) { |e|
        expect(e.message).to include("Method build_info_minimal_info is only in the expected type",
                                     "the installed interface has 2 methods the packed one lacks: " \
                                     "build_info_minimal_info, old_echo",
                                     "run again with --allow-breaking")
      }
    expect(runner.yeses).to eq([false])
    expect(@canister.deploys).to eq(0)
  end

  it "with --allow-breaking, reports what breaks and deploys again with --yes" do
    runner = CheckingRunner.new(@canister)
    report = []
    described_class.new(runner: runner, allow: true, did: @did).deploy(report)
    expect(runner.yeses).to eq([false, true])
    expect(@canister.deploys).to eq(1)
    expect(report).to eq([
                           "icp deploy's Candid check found a breaking change: " \
                           "Method build_info_minimal_info is only in the expected type",
                           "the installed interface has 2 methods the packed one lacks: build_info_minimal_info, old_echo",
                           "--allow-breaking: call icp deploy again with --yes"
                         ])
  end

  it "says only what the check said when it can't read both interfaces" do
    runner = CheckingRunner.new(@canister, installed: nil)
    report = []
    described_class.new(runner: runner, allow: true, did: File.join(@dir, "none.did")).deploy(report)
    expect(report.first).to end_with("Method build_info_minimal_info is only in the expected type")
    expect(report.grep(/installed interface/)).to be_empty
  end

  it "passes nothing extra to an upgrade the check allows" do
    report = []
    described_class.new(runner: @canister, allow: true, did: @did).deploy(report)
    expect(report).to eq([])
    expect(@canister.deploys).to eq(1)
  end

  describe "through the command" do
    before do
      @factory = GemFactory.new(File.join(@dir, "gems"))
      @factory.build("rack", "3.1.8", "lib/rack.rb" => "module Rack; end\n")
      @lock = File.join(@dir, "Gemfile.lock")
      File.write(@lock, "GEM\n  remote: https://rubygems.org/\n  specs:\n    rack (3.1.8)\n\nPLATFORMS\n  ruby\n\n" \
                        "DEPENDENCIES\n  rack\n")
      File.write(File.join(@dir, ".ruby_wasm_ic_installer.yml"), "packed_module: deploy/backend.wasm\n")
      @runner = CheckingRunner.new(@canister)
    end

    def cli(*argv)
      @out = StringIO.new
      @err = StringIO.new
      RubyWasmIcInstaller::CLI.start([*argv, "--project-root", @dir], out: @out, err: @err, input: StringIO.new, runner: @runner,
                                     gem_files: RubyWasmIcInstaller::GemFiles.new(cache: File.join(@dir, "cache"),
                                                                                  fetcher: @factory.fetcher))
    end

    it "install --upgrade stops at the check with exit 1, and goes through with --allow-breaking" do
      expect(cli("install", "backend", "--lock", @lock, "--upgrade")).to eq(1)
      expect(@err.string).to include("the packed one lacks: build_info_minimal_info, old_echo", "--allow-breaking")
      expect(cli("install", "backend", "--lock", @lock, "--upgrade", "--allow-breaking")).to eq(0)
      expect(@out.string).to include("--allow-breaking: call icp deploy again with --yes", "upgraded:")
    end

    it "deploy takes --allow-breaking too" do
      File.write(File.join(@dir, "deploy/backend.wasm"), "module")
      expect(cli("deploy", "backend", "--lock", @lock, "--allow-breaking")).to eq(0)
      expect(@out.string).to include("the packed one lacks: build_info_minimal_info, old_echo")
    end

    it "refuses --allow-breaking where there is no upgrade" do
      expect(cli("install", "backend", "--lock", @lock, "--allow-breaking")).to eq(2)
      expect(@err.string).to include("--allow-breaking is for an upgrade")
      expect(@runner.yeses).to eq([])
    end
  end
end
