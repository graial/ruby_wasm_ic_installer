# frozen_string_literal: true

# The Boot Manifest on the canister half (0.7.0, decisions 2 to 13), on MRI
# over a temporary IC::DATA_DIR: what `boot!` sets up before the app's own
# lines, and what `installed` reports of it.
RSpec.describe "the Boot Manifest on the canister" do
  k = RubyWasmIcInstaller::Canister
  names = %w[RWI_PLAIN RWI_DRAWN RWI_PROVIDED RWI_SHADOW RWI_ODD].freeze

  around do |ex|
    saved = ENV.to_h
    Dir.mktmpdir do |dir|
      @data = File.join(dir, "data")
      Dir.mkdir(@data)
      k.data_dir = @data
      $LOAD_PATH.unshift("/app")
      names.each { ENV.delete(_1) }
      RubyWasmIcInstaller::Canister.boot! # no state from an earlier example
      ex.run
    ensure
      names.each { |n| saved.key?(n) ? ENV[n] = saved[n] : ENV.delete(n) }
      IC.controller = nil
    end
  end

  def manifest!(**fields)
    stub_const("RubyWasmIcInstaller::BOOT_MANIFEST", { digest: "abcdef012345" }.merge(fields).freeze)
  end

  def boot! = RubyWasmIcInstaller::Canister.boot!
  def drawn(name) = File.join(@data, "secrets", "drawn", name)
  def provided(name) = File.join(@data, "secrets", "provided", name)

  it "sets the plain values, and leaves a name already in ENV, noting it as shadowed" do
    manifest!(env: { "RWI_PLAIN" => "/data/storage", "RWI_SHADOW" => "from-manifest" })
    ENV["RWI_SHADOW"] = "from-settings"
    boot!
    expect(ENV.values_at("RWI_PLAIN", "RWI_SHADOW")).to eq(%w[/data/storage from-settings])
    expect(installed).to include(manifest: "abcdef012345", env: ["RWI_PLAIN=/data/storage", "RWI_SHADOW=from-manifest"],
                                 shadowed: ["RWI_SHADOW"], manifest_problems: [])
  end

  it "draws a Drawn Secret once, keeps it across boots, and draws it again only once removed" do
    manifest!(secrets: { "RWI_DRAWN" => "hex64" })
    boot!
    first = ENV.fetch("RWI_DRAWN")
    expect(first).to match(/\A\h{128}\z/)
    expect(File.read(drawn("RWI_DRAWN"))).to eq(first)
    ENV.delete("RWI_DRAWN")
    boot!
    expect(ENV.fetch("RWI_DRAWN")).to eq(first)
    expect(installed[:secrets]).to eq(["RWI_DRAWN drawn drawn"])
    expect(install_secret_remove("RWI_DRAWN")).to eq("removed RWI_DRAWN; takes effect at the next boot")
    ENV.delete("RWI_DRAWN")
    boot!
    expect(ENV.fetch("RWI_DRAWN")).not_to eq(first)
  end

  it "doesn't draw a secret whose name ENV already has" do
    manifest!(secrets: { "RWI_DRAWN" => "hex64" })
    ENV["RWI_DRAWN"] = "set-in-settings"
    boot!
    expect(File).not_to exist(drawn("RWI_DRAWN"))
    expect(installed).to include(shadowed: ["RWI_DRAWN"], secrets: ["RWI_DRAWN drawn shadowed"])
  end

  it "records a Drawn Secret of a format it doesn't know as a Manifest problem, and boots on" do
    manifest!(secrets: { "RWI_ODD" => "base58" })
    boot!
    expect(ENV.key?("RWI_ODD")).to be(false)
    expect(installed[:manifest_problems]).to eq(["RWI_ODD: no such Drawn Secret format \"base58\" (known: hex64)"])
    expect(RubyWasmIcInstaller::Canister.manifest_problems).to eq(installed[:manifest_problems])
  end

  describe "a Provided Secret" do
    before { manifest!(secrets: { "RWI_PROVIDED" => "provided" }) }

    it "is missing until sent, which is no problem, then sent and in ENV from the next boot" do
      boot!
      expect(installed).to include(secrets: ["RWI_PROVIDED provided missing"], manifest_problems: [])
      expect(install_secret_put([{ path: "RWI_PROVIDED", body: "s3cret" }]))
        .to eq("set RWI_PROVIDED; takes effect at the next boot")
      expect(ENV.key?("RWI_PROVIDED")).to be(false)
      boot!
      expect(ENV.fetch("RWI_PROVIDED")).to eq("s3cret")
      expect(installed[:secrets]).to eq(["RWI_PROVIDED provided sent"])
    end

    it "is refused for a name the manifest doesn't declare provided, a bad name, a large value, or a non-controller" do
      boot!
      expect { install_secret_put([{ path: "OTHER", body: "x" }]) }.to raise_error(IC::Refusal, /not a Provided Secret/)
      expect { install_secret_put([{ path: "../x", body: "x" }]) }.to raise_error(IC::Refusal, /not a secret name/)
      expect { install_secret_put([{ path: "RWI_PROVIDED", body: "x" * (64 * 1024 + 1) }]) }
        .to raise_error(IC::Refusal, /at most/)
      IC.controller = false
      expect { install_secret_put([{ path: "RWI_PROVIDED", body: "x" }]) }.to raise_error(IC::Refusal, /controller/)
      expect { install_secret_remove("RWI_PROVIDED") }.to raise_error(IC::Refusal, /controller/)
    end

    it "lists a kept secret the manifest no longer declares, and removes it on request" do
      boot!
      install_secret_put([{ path: "RWI_PROVIDED", body: "v" }])
      manifest!(secrets: {})
      boot!
      expect(installed[:secrets]).to eq(["RWI_PROVIDED kept no-longer-declared"])
      install_secret_remove("RWI_PROVIDED")
      expect(installed[:secrets]).to eq([])
      expect { install_secret_remove("RWI_PROVIDED") }.to raise_error(IC::Refusal, /not kept/)
      expect { install_secret_remove("a b") }.to raise_error(IC::Refusal, /not a secret name/)
    end
  end

  it "records the declared secrets present and the manifest's digest with each generation that ran" do
    manifest!(env: { "RWI_PLAIN" => "x" }, secrets: { "RWI_DRAWN" => "hex64", "RWI_PROVIDED" => "provided" })
    boot!
    install_commit({ gems: [], setup: { generation: 1, load_paths: [] } })
    boot!
    expect(installed[:history].first).to include(generation: 1, manifest: "abcdef012345", secrets: ["RWI_DRAWN"])
  end

  describe "the load path" do
    def app_with_stand_ins
      d = "0123456789ab"
      install_put([{ path: "application/#{d}/lib/stand_ins/nokogiri.rb", body: "" }])
      install_commit({ gems: ["application/#{d}"], setup: { generation: 1, load_paths: [], application: d } })
      File.join(@data, "application", d)
    end

    it "puts the Installed Application's Stand-ins first" do
      manifest!(stand_ins: "lib/stand_ins")
      dir = app_with_stand_ins
      boot!
      expect($LOAD_PATH.first).to eq(File.join(dir, "lib/stand_ins"))
      expect(installed[:manifest_problems]).to eq([])
    end

    it "records a missing Stand-ins folder as a Manifest problem, and nothing before anything is installed" do
      manifest!(stand_ins: "lib/missing")
      boot!
      expect(installed[:manifest_problems]).to eq([])
      app_with_stand_ins
      boot!
      expect(installed[:manifest_problems]).to eq(["stand_ins: no folder lib/missing in the Installed Application 0123456789ab"])
    end

    it "answers require \"bundler/setup\" with nothing, once booted" do
      boot!
      expect(require("bundler/setup")).to be(false)
    end

    it "leaves a Bundler whose require and setup do nothing, unless there is one" do
      k = RubyWasmIcInstaller::Canister
      target = Module.new
      k.bundler_stand_in!(target)
      expect(target::Bundler.require(:default, "production")).to eq([])
      expect(target::Bundler.setup).to be(target::Bundler)
      mine = target::Bundler
      k.bundler_stand_in!(target)
      expect(target::Bundler).to be(mine)
      k.bundler_stand_in! # MRI's real Bundler stays
      expect(Bundler.respond_to?(:root)).to be(true)
    end

    it "makes Gem load from the Shipped library on first use, unless there is one" do
      k = RubyWasmIcInstaller::Canister
      target = Module.new
      # MRI has loaded rubygems.rb, and autoload? hides a loaded feature: a Shipped path stands in
      allow($LOAD_PATH).to receive(:resolve_feature_path).with("rubygems").and_return([:rb, "/shipped/rubygems.rb"])
      k.gem_on_first_use!(target)
      expect(target.autoload?(:Gem)).to eq("/shipped/rubygems.rb")
      k.gem_on_first_use!(target)
      expect(target.autoload?(:Gem)).to eq("/shipped/rubygems.rb")
      k.gem_on_first_use! # MRI has Gem
      expect(Object.autoload?(:Gem)).to be_nil
      allow($LOAD_PATH).to receive(:resolve_feature_path).and_raise(LoadError, "no rubygems")
      k.gem_on_first_use!(Module.new)
      expect(k.manifest_problems).to eq(["rubygems: LoadError: no rubygems"])
    end
  end

  it "gives the Server settings, unread, and {} when there are none" do
    boot!
    expect(k.server_settings).to eq({})
    manifest!(server: { "rackup" => "config.ru", "warm_up" => false })
    expect(k.server_settings).to eq("rackup" => "config.ru", "warm_up" => false)
  end

  it "resolves a Data path under the data directory, and raises on a name it doesn't declare" do
    manifest!(data: { "visits" => "visits", "story" => "story/dir" })
    FileUtils.mkdir_p(File.join(@data, "story/dir/a"))
    File.write(File.join(@data, "story/dir/a/x"), "12345")
    File.write(File.join(@data, "visits"), "7")
    boot!
    expect(k.data_path(:visits)).to eq(File.join(@data, "visits"))
    expect { k.data_path(:nope) }.to raise_error(KeyError, /declares no data: nope/)
    expect(installed[:data]).to eq(["visits visits 1", "story story/dir 5"])
    manifest!(data: { "later" => "later" })
    expect(installed[:data]).to eq(["later later absent"])
  end

  describe "status_visibility" do
    it "keeps installed to controllers by default" do
      manifest!
      boot!
      IC.controller = false
      expect { installed }.to raise_error(IC::Refusal, /controller/)
    end

    it "lets anyone call installed when public" do
      manifest!(status_visibility: "public")
      boot!
      IC.controller = false
      expect(installed[:protocol]).to eq(6)
    end
  end

  it "boots on with an empty manifest when the Application carries none" do
    hide_const("RubyWasmIcInstaller::BOOT_MANIFEST")
    boot!
    expect(installed).to include(manifest: nil, env: [], secrets: [], shadowed: [], manifest_problems: [], data: [])
  end
end
