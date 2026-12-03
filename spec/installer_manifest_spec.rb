# frozen_string_literal: true

# The off-chain half and the Boot Manifest (0.7.0), against the canister half
# in memory: what status, install, verify and rollback say of it, and
# Provided Secrets sent from the host.
RSpec.describe RubyWasmIcInstaller::Installer, "and the Boot Manifest" do
  names = %w[RWI_KEY RWI_DRAWN RWI_DIR]

  around do |ex|
    saved = ENV.to_h
    Dir.mktmpdir do |dir|
      @dir = dir
      @factory = GemFactory.new(File.join(dir, "gems"))
      @factory.build("rack", "3.1.8", "lib/rack.rb" => "module Rack; end\n")
      @canister = InMemoryCanister.new(File.join(dir, "data").tap { Dir.mkdir(_1) })
      names.each { ENV.delete(_1) }
      ex.run
    ensure
      names.each { |n| saved.key?(n) ? ENV[n] = saved[n] : ENV.delete(n) }
    end
  end

  let(:lock) do
    RubyWasmIcInstaller::Lockfile.new("GEM\n  remote: https://rubygems.org/\n  specs:\n    rack (3.1.8)\n\nPLATFORMS\n  ruby\n\n" \
                                      "DEPENDENCIES\n  rack\n")
  end

  yaml = <<~YAML
    env:
      RWI_DIR: /data/storage
    secrets:
      RWI_DRAWN: { drawn: hex64 }
      RWI_KEY: provided
    data:
      visits: visits
  YAML

  def config(text)
    path = File.join(@dir, RubyWasmIcInstaller::Config::FILE)
    File.write(path, text)
    RubyWasmIcInstaller::Config.read(path)
  end

  def installer(cfg) = described_class.new(runner: @canister, config: cfg,
                                           gem_files: RubyWasmIcInstaller::GemFiles.new(cache: File.join(@dir, "cache"),
                                                                                         fetcher: @factory.fetcher))

  # Packs the config's Boot Manifest into the "module", and upgrades.
  def carry(cfg)
    mod = Module.new
    mod.module_eval(RubyWasmIcInstaller::BootManifest.new(cfg).source.sub("module RubyWasmIcInstaller\n", "").sub(/end\n\z/, ""))
    stub_const("RubyWasmIcInstaller::BOOT_MANIFEST", mod.const_get(:BOOT_MANIFEST))
    reboot
  end

  # An upgrade: a fresh Ruby, so an ENV with only what the canister's settings give.
  def reboot
    %w[RWI_KEY RWI_DRAWN RWI_DIR].each { ENV.delete(_1) unless @settings&.key?(_1) }
    @canister.upgrade!
  end

  it "shows what the manifest set up: its digest, env, secrets (never a value) and Data paths" do
    cfg = config(yaml)
    carry(cfg)
    status = installer(cfg).status
    digest = RubyWasmIcInstaller::BootManifest.new(cfg).digest
    expect(status).to include("boot manifest: #{digest}", "env: RWI_DIR=/data/storage",
                              "secrets: RWI_DRAWN (drawn, drawn), RWI_KEY (provided, missing)",
                              "data: visits visits (absent)",
                              "warning: RWI_KEY is a Provided Secret not yet sent: `ruby_wasm_ic_installer secrets set CANISTER RWI_KEY`")
    expect(status.join("\n")).not_to include(ENV.fetch("RWI_DRAWN"))
  end

  it "sends a Provided Secret, which the next boot sets, and refuses one the config doesn't declare" do
    cfg = config(yaml)
    carry(cfg)
    expect(installer(cfg).secret_set("RWI_KEY", "v4lue")).to eq(["secret RWI_KEY: set RWI_KEY; takes effect at the next boot"])
    reboot
    expect(ENV.fetch("RWI_KEY")).to eq("v4lue")
    expect(installer(cfg).status).to include("secrets: RWI_DRAWN (drawn, drawn), RWI_KEY (provided, sent)")
    expect { installer(cfg).secret_set("RWI_DIR", "x") }.to raise_error(described_class::Refused, /not a Provided Secret/)
    expect { installer(cfg).secret_set("RWI_KEY", "") }.to raise_error(described_class::Refused, /empty/)
    expect(installer(cfg).secret_remove("RWI_KEY")).to eq(["secret RWI_KEY: removed RWI_KEY; takes effect at the next boot"])
  end

  it "warns about shadowed names on verify, and fails it on a Manifest problem" do
    cfg = config("env: { RWI_DIR: /data/storage }\nstand_ins: lib/nowhere\napplication: rails\n")
    ENV["RWI_DIR"] = "/elsewhere"
    @settings = { "RWI_DIR" => "/elsewhere" }
    carry(cfg)
    expect(installer(config("env: { RWI_DIR: /data/storage }\n")).verify)
      .to include("warning: RWI_DIR is shadowed: a canister environment variable wins over the Boot Manifest")
    RubyWasmIcInstaller::Canister.instance_variable_get(:@problems) << "stand_ins: no folder lib/nowhere"
    expect { installer(config("env: { RWI_DIR: /data/storage }\n")).verify }
      .to raise_error(described_class::VerifyFailed) { |e| expect(e.lines).to include("manifest problem: stand_ins: no folder lib/nowhere", "1 failed") }
  end

  it "warns when the running module carries another Boot Manifest than the config compiles to" do
    carry(config("env: { RWI_DIR: a }\n"))
    cfg = config("env: { RWI_DIR: b }\n")
    report = installer(cfg).install(lock)
    expect(report.grep(/Boot Manifest is/).first).to match(/running module's Boot Manifest is \h{12}; .* compiles to \h{12}: pack and upgrade/)
  end

  it "warns on rollback to a generation that ran under another Boot Manifest" do
    cfg = config("env: { RWI_DIR: a }\n")
    carry(cfg)
    installer(cfg).install(lock)
    reboot
    @factory.build("rack", "3.1.9", "lib/rack.rb" => "")
    cfg2 = config("env: { RWI_DIR: b }\n")
    installer(cfg2).install(RubyWasmIcInstaller::Lockfile.new("GEM\n  remote: https://rubygems.org/\n  specs:\n    rack (3.1.9)\n\n" \
                                                               "PLATFORMS\n  ruby\n\nDEPENDENCIES\n  rack\n"))
    carry(cfg2)
    report = installer(cfg2).rollback(1, dry_run: true)
    expect(report.grep(/^warning: generation 1 ran under Boot Manifest/).size).to eq(1)
  end

  it "asks a protocol 5 canister half to be set up again when the config declares a manifest" do
    @canister.protocol_five!
    cfg = config(yaml)
    status = installer(cfg).status
    expect(status).to include("canister half: protocol 5, which carries no Boot Manifest: re-run `ruby_wasm_ic_installer setup` to update it",
                              "warning: the canister half is protocol 5, which carries no Boot Manifest: re-run " \
                              "`ruby_wasm_ic_installer setup`, pack, and upgrade")
    expect { installer(cfg).secret_set("RWI_KEY", "v") }.to raise_error(RubyWasmIcInstaller::Error, /protocol 5, which keeps no secrets/)
    expect(installer(config("")).status.grep(/Boot Manifest/)).to eq(["canister half: protocol 5, which carries no Boot Manifest: re-run `ruby_wasm_ic_installer setup` to update it"])
  end

  it "lists the files export-ignore leaves unsent on a dry run" do
    project = File.join(@dir, "project")
    FileUtils.mkdir_p(File.join(project, "rails/test"))
    system("git", "init", "-q", project, exception: true)
    File.write(File.join(project, "rails/config.ru"), "run App\n")
    File.write(File.join(project, "rails/test/x_test.rb"), "")
    File.write(File.join(project, "rails/.gitattributes"), "test/** export-ignore\n")
    path = File.join(project, RubyWasmIcInstaller::Config::FILE)
    File.write(path, "application: rails\n")
    report = installer(RubyWasmIcInstaller::Config.read(path)).install(lock, dry_run: true)
    expect(report).to include("  would send config.ru", "  skip test/x_test.rb (export-ignore)")
    File.write(path, "application: rails\nignore: [test]\n")
    report = installer(RubyWasmIcInstaller::Config.read(path)).install(lock, dry_run: true)
    expect(report).to include("  would send config.ru", "  skip test/x_test.rb (ignore:)")
  end
end
