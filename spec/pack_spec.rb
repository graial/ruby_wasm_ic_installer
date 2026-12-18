# frozen_string_literal: true

require "digest"
require "stringio"

# `pack` (0.7.0, decisions 4 and 14) with the Release's files served from
# memory and the packer replaced: what it trusts, what it caches, what it runs.
RSpec.describe RubyWasmIcInstaller::Pack do
  around do |ex|
    Dir.mktmpdir do |dir|
      @dir = dir
      @app = File.join(dir, "backend")
      FileUtils.mkdir_p(@app)
      File.write(File.join(@app, "app.rb"), "")
      @base = "base module bytes"
      @tarball = make_tarball
      @served = {}
      @fetched = []
      @ran = []
      ex.run
    end
  end

  def make_tarball
    src = File.join(@dir, "src", "packer-0.15.0")
    FileUtils.mkdir_p(src)
    File.write(File.join(src, "pack.rb"), "# the packer\n")
    tar = File.join(@dir, "packer.tar.gz")
    system("tar", "-czf", tar, "-C", File.dirname(src), "packer-0.15.0", exception: true)
    File.binread(tar)
  end

  def url(name) = "https://gitlab.com/api/v4/projects/86092698/packages/generic/ruby-wasm-builder/0.15.0/#{name}"
  def sha(bytes) = Digest::SHA256.hexdigest(bytes)
  def base_name = "ruby-3.3-wasm32-unknown-icp-full-0.15.0.wasm"
  def serve(name, body) = @served[url(name)] = body

  def config(text = "build: full\nrelease: 0.15.0\n")
    path = File.join(@dir, RubyWasmIcInstaller::Config::FILE)
    File.write(path, text)
    RubyWasmIcInstaller::Config.read(path)
  end

  def pack(cfg = config)
    @io = StringIO.new
    fetch = ->(u) { @fetched << u && @served[u] }
    spawn = lambda do |*argv|
      @ran << argv
      argv.first == "tar" ? Open3.capture2e(*argv) : ["packed", Struct.new(:success?, :exitstatus).new(true, 0)]
    end
    described_class.new(config: cfg, cache: File.join(@dir, "cache"), io: @io, fetch: fetch, spawn: spawn)
  end

  def publish_sums(base: sha(@base), packer: sha(@tarball))
    serve("#{base_name}.sha256", "#{base}  #{base_name}\n")
    serve("packer-0.15.0.tar.gz.sha256", "#{packer}  packer-0.15.0.tar.gz\n")
  end

  let(:salt) { File.join(@dir, "deploy/rand_salt") }

  before do
    serve(base_name, @base)
    serve("packer-0.15.0.tar.gz", @tarball)
  end

  it "checks against the Release's .sha256 files, caches, compiles the Boot Manifest and runs the packer" do
    publish_sums
    out = File.join(@dir, "deploy/backend.wasm")
    pack.run(@app, out: out)
    expect(File).to exist(File.join(@app, "boot_manifest.rb"))
    expect(File.binread(salt)).to match(/\A\h{64}\z/)
    expect(File.binread(salt).force_encoding("UTF-8")).to be_valid_encoding
    expect(File.stat(salt).mode & 0o777).to eq(0o600)
    argv = @ran.last
    expect(argv[1]).to end_with("/cache/builder/0.15.0/packer-0.15.0/pack.rb")
    expect(argv.drop(2)).to eq(["--rand-salt-file", "rand_salt",
                                File.join(@dir, "cache/builder/0.15.0", base_name), @app, out])
    expect(@io.string).to include("wrote boot_manifest.rb", "wrote a salt", "packed #{out} on full 0.15.0")
    @fetched.clear
    first = File.binread(salt)
    pack.run(@app, out: out)
    expect(File.binread(salt)).to eq(first)
    expect(@fetched).to eq([])
    expect(@io.string).to include("boot_manifest.rb is current")
  end

  it "replaces a salt icp-cli can't read, such as 0.7.1's raw bytes, and says so" do
    publish_sums
    out = File.join(@dir, "deploy/backend.wasm")
    FileUtils.mkdir_p(File.dirname(salt))
    File.binwrite(salt, "\xff\xfe".b * 16)
    pack.run(@app, out: out)
    expect(File.binread(salt)).to match(/\A\h{64}\z/)
    expect(@io.string).to include("replaced the salt in #{salt}: it wasn't 64 hex characters")
    File.write(salt, "#{"ab" * 32}\n") # a hand-written one, with its newline, is kept
    pack.run(@app, out: out)
    expect(File.read(salt)).to eq("#{"ab" * 32}\n")
  end

  describe "pins" do
    let(:config_file) { File.join(@dir, RubyWasmIcInstaller::Config::FILE) }
    let(:cache) { File.join(@dir, "cache/builder/0.15.0") }

    it "writes the checked sums into the config on first fetch, keeping the rest, and refuses a replaced Release" do
      publish_sums
      pack(config("# my project\nbuild: full\nrelease: 0.15.0 # pinned here")).fetch
      expect(File.read(config_file)).to eq(<<~YAML)
        # my project
        build: full
        release: 0.15.0 # pinned here
        base_sha256: '#{sha(@base)}' # full 0.15.0 ruby 3.3, pinned by pack
        packer_sha256: '#{sha(@tarball)}' # 0.15.0, pinned by pack
      YAML
      expect(@io.string).to include("pinned base_sha256 for full 0.15.0 ruby 3.3", "(commit it)")
      written = File.read(config_file)
      pack(RubyWasmIcInstaller::Config.read(config_file)).fetch
      expect(File.read(config_file)).to eq(written)
      expect(@io.string).not_to include("pinned")

      FileUtils.rm_rf(cache) # a fresh machine, and the Release replaced
      @base = "replaced base module"
      serve(base_name, @base)
      publish_sums
      expect { pack(RubyWasmIcInstaller::Config.read(config_file)).fetch }
        .to raise_error(described_class::Refused, /says #{sha(@base)}, .*base_sha256 says .*remove base_sha256:/)
    end

    it "replaces its own pin for another Build or Release, never a hand-written one" do
      publish_sums
      pack(config("build: full\nrelease: 0.15.0\nbase_sha256: '#{"1" * 64}' # minimal 0.15.0, pinned by pack\n")).fetch
      expect(File.read(config_file)).to include("base_sha256: '#{sha(@base)}' # full 0.15.0 ruby 3.3, pinned by pack\n")
      expect { pack(config("build: full\nrelease: 0.15.0\nbase_sha256: '#{"1" * 64}'\n")).fetch }
        .to raise_error(described_class::Refused, /base_sha256 says 1{64}/)
      expect(File.read(config_file)).to include("base_sha256: '#{"1" * 64}'\n")
    end

    it "keeps a pin marked before 0.9.1, with no Ruby series, as Ruby 3.3's" do
      publish_sums
      old = "build: full\nrelease: 0.15.0\nbase_sha256: '#{sha(@base)}' # full 0.15.0, pinned by pack\n"
      pack(config(old)).fetch
      expect(File.read(config_file)).to start_with(old)
      expect(@io.string).not_to include("pinned base_sha256")
    end

    it "writes no config when there is none" do
      publish_sums
      pack(RubyWasmIcInstaller::Config.new({ "build" => "full", "release" => "0.15.0" }, path: nil)).fetch
      pack(RubyWasmIcInstaller::Config.new({ "build" => "full", "release" => "0.15.0" }, path: config_file)).fetch
      expect(File).not_to exist(config_file)
      expect(@io.string).not_to include("pinned")
    end
  end

  describe "offline" do
    def offline(p)
      p.instance_variable_set(:@fetch, ->(u) { raise Socket::ResolutionError, "getaddrinfo: Name or service not known (#{u})" })
      p
    end

    it "packs from the cache without the Release, once the files were checked, or against the pins" do
      publish_sums
      pack.fetch
      expect { offline(pack).fetch }.not_to raise_error
      FileUtils.rm(Dir[File.join(@dir, "cache/builder/0.15.0/*.sha256")])
      pinned = config("build: full\nrelease: 0.15.0\nbase_sha256: #{sha(@base)}\npacker_sha256: #{sha(@tarball)}\n")
      expect { offline(pack(pinned)).fetch }.not_to raise_error
    end

    it "says in one line which URL it couldn't reach, when it needs the Release" do
      expect { offline(pack).fetch }.to raise_error(described_class::Refused) { |e|
        expect(e.message).to start_with("could not reach #{url("#{base_name}.sha256")} (Socket::ResolutionError: getaddrinfo")
        expect(e.message).to include("pin base_sha256: and packer_sha256:")
        expect(e.message.lines.size).to eq(1)
      }
    end

    # A cache filled by 0.7.0 (which saved no .sha256) or by hand, with no pin.
    def unsaved_cache
      publish_sums
      pack.fetch
      FileUtils.rm(Dir[File.join(@dir, "cache/builder/0.15.0/*.sha256")])
      @fetched.clear
    end

    it "keeps a cached file with no pin and no saved sum when the Release can't be reached" do
      unsaved_cache
      expect { offline(pack).fetch }.to raise_error(described_class::Refused, /could not reach/)
      expect(File.read(File.join(@dir, "cache/builder/0.15.0", base_name))).to eq(@base)
    end

    it "checks such a file against the Release's .sha256 and saves it, without fetching the file again" do
      unsaved_cache
      pack.fetch
      expect(@fetched).to eq([url("#{base_name}.sha256"), url("packer-0.15.0.tar.gz.sha256")])
      expect(File.read(File.join(@dir, "cache/builder/0.15.0", "#{base_name}.sha256"))).to start_with(sha(@base))
      expect { offline(pack).fetch }.not_to raise_error
    end

    it "fetches such a file again only when the Release's .sha256 disagrees with it" do
      unsaved_cache
      File.write(File.join(@dir, "cache/builder/0.15.0", base_name), "stale")
      pack.fetch
      expect(@fetched).to eq([url("#{base_name}.sha256"), url(base_name), url("packer-0.15.0.tar.gz.sha256")])
      expect(File.read(File.join(@dir, "cache/builder/0.15.0", base_name))).to eq(@base)
    end

    it "keeps such a file when the Release publishes no .sha256, refusing as before" do
      unsaved_cache
      @served.delete(url("#{base_name}.sha256"))
      expect { pack.fetch }.to raise_error(described_class::Refused, /publishes no #{base_name}.sha256/)
      expect(File.read(File.join(@dir, "cache/builder/0.15.0", base_name))).to eq(@base)
    end

    it "refuses a pin that disagrees with the Release's saved .sha256, and fetches again a cached file that matches neither" do
      publish_sums
      pack.fetch
      other = "0" * 64
      expect { pack(config("build: full\nrelease: 0.15.0\nbase_sha256: '#{other}'\n")).fetch }
        .to raise_error(described_class::Refused, /says #{sha(@base)}, .*says #{other}/)
      File.write(File.join(@dir, "cache/builder/0.15.0", base_name), "tampered")
      @fetched.clear
      pack.fetch
      expect(@fetched).to include(url(base_name))
      expect(File.read(File.join(@dir, "cache/builder/0.15.0", base_name))).to eq(@base)
    end
  end

  it "writes the Committed interface from the packer's --did" do
    publish_sums
    p = pack
    p.instance_variable_set(:@spawn, lambda { |*argv|
      argv.first == "tar" ? Open3.capture2e(*argv) : ["service : {}\n", Struct.new(:success?, :exitstatus).new(true, 0)]
    })
    p.did(@app)
    expect(File.read(File.join(@app, "ic-interface.did"))).to eq("service : {}\n")
  end

  describe "Declared Methods (0.8.1)" do
    let(:did) { %(service : {\n  "greet" : (text) -> (text);\n  "count" : () -> (nat64) query;\n}\n) }

    def pack_with_did(cfg = config)
      p = pack(cfg)
      p.instance_variable_set(:@spawn, lambda { |*argv|
        @ran << argv
        next Open3.capture2e(*argv) if argv.first == "tar"

        [argv.include?("--did") ? did : "packed", Struct.new(:success?, :exitstatus).new(true, 0)]
      })
      p
    end

    before do
      publish_sums
      File.write(File.join(@app, "ic-interface.rb"), "update :greet, takes: [Text], returns: Text\n")
    end

    let(:out) { File.join(@dir, "deploy/backend.wasm") }

    it "refuses before the packer packs when a Declared Method has no top-level method" do
      File.write(File.join(@app, "app.rb"), "def greet(name) = name\n")
      expect { pack_with_did.run(@app, out: out) }.to raise_error(RubyWasmIcInstaller::DeclaredMethods::Missing) { |e|
        expect(e.message.lines.first).to eq("ic-interface.rb declares count, and app.rb defines no top-level method count\n")
      }
      expect(@ran.reject { _1.first == "tar" }.map { _1.drop(2).first }).to eq(["--did"])
    end

    it "packs once each one has a top-level method, in app.rb or a vendored file" do
      File.write(File.join(@app, "app.rb"), "def greet(name) = name\n")
      FileUtils.mkdir_p(File.join(@app, "vendor/counter"))
      File.write(File.join(@app, "vendor/counter/counter.rb"), "def count = 0\n")
      pack_with_did.run(@app, out: out)
      expect(@ran.last.drop(2).first).to eq("--rand-salt-file")
      expect(@io.string).to include("packed #{out}")
    end

    it "takes the config's defined_at_boot: as defined" do
      File.write(File.join(@app, "app.rb"), "def greet(name) = name\n")
      pack_with_did(config("build: full\nrelease: 0.15.0\ndefined_at_boot: [count]\n")).run(@app, out: out)
      expect(@io.string).to include("packed #{out}")
    end

    it "asks the packer nothing more when there is no ic-interface.rb" do
      File.delete(File.join(@app, "ic-interface.rb"))
      pack_with_did.run(@app, out: out)
      expect(@ran.none? { _1.include?("--did") }).to be(true)
    end
  end

  it "falls back to the config's pins when the Release publishes no sums, and passes log_memory_limit" do
    cfg = config("build: full\nrelease: 0.15.0\nbase_sha256: #{sha(@base)}\npacker_sha256: #{sha(@tarball)}\nlog_memory_limit: 4096\n")
    pack(cfg).run(@app, out: File.join(@dir, "deploy/x.wasm"))
    expect(@ran.last).to include("--log-memory-limit", "4096")
  end

  it "refuses with neither, and when the two disagree, naming both" do
    expect { pack.fetch }.to raise_error(described_class::Refused, /publishes no #{base_name}.sha256, .* has no base_sha256/)
    publish_sums
    other = "0" * 64
    expect { config("base_sha256: #{other}\n") }.to raise_error(RubyWasmIcInstaller::Error, /put it in quotes/)
    expect { pack(config("build: full\nrelease: 0.15.0\nbase_sha256: '#{other}'\n")).fetch }
      .to raise_error(described_class::Refused, /#{base_name}.sha256 says #{sha(@base)}, .*base_sha256 says #{other}/)
  end

  it "refuses a download whose sha256 isn't the expected one, and drops it from the cache" do
    publish_sums(base: "1" * 64)
    expect { pack.fetch }.to raise_error(described_class::Refused, /sha256 is #{sha(@base)}, expected 1{64}/)
    expect(Dir.children(File.join(@dir, "cache/builder/0.15.0"))).not_to include(base_name)
  end

  it "needs build: and release:, an Application, and a file the Release has" do
    expect { pack(config("release: 0.15.0\n")).fetch }.to raise_error(described_class::Refused, /needs build:/)
    expect { pack(config("build: full\n")).fetch }.to raise_error(described_class::Refused, /needs release:/)
    expect { pack.run(@dir, out: "x.wasm") }.to raise_error(RubyWasmIcInstaller::Error, /no app.rb/)
    publish_sums
    @served.delete(url(base_name))
    expect { pack.fetch }.to raise_error(described_class::Refused, /not found/)
  end

  it "says when the packer fails" do
    publish_sums
    p = pack
    p.instance_variable_set(:@spawn, lambda { |*argv|
      argv.first == "tar" ? Open3.capture2e(*argv) : ["boom", Struct.new(:success?, :exitstatus).new(false, 3)]
    })
    expect { p.run(@app, out: File.join(@dir, "deploy/x.wasm")) }.to raise_error(RubyWasmIcInstaller::Error, /the packer failed \(exit 3\)/)
  end

  describe "the Ruby series and the Module record (0.9.0)" do
    it "checks the Base Module's record against what it asked for, and says what it read" do
      @base = WasmFixture.module_with_record(release: "0.15.0", ruby: "3.3.3")
      serve(base_name, @base)
      publish_sums
      pack.fetch
      expect(@io.string).to include("module record: full 0.15.0 ruby 3.3.3")
    end

    it "refuses a Base Module whose record says another Build, Release or Ruby" do
      @base = WasmFixture.module_with_record(build: "minimal", release: "0.15.0", ruby: "3.3.3")
      serve(base_name, @base)
      publish_sums
      expect { pack.fetch }.to raise_error(described_class::Refused,
                                           /#{base_name}: its rbicp:build record says minimal 0.15.0 3.3, not full 0.15.0 3.3/)
    end

    it "refuses ruby: 4.0 for a Release that publishes only 3.3, before fetching anything" do
      expect { pack(config("build: full\nrelease: 0.15.0\nruby: 4.0\n")).fetch }
        .to raise_error(described_class::Refused, /ruby 4.0, but Release 0.15.0 publishes Ruby 3.3 only \(Ruby 4.0 Base Modules start at 0.18.0\)/)
      expect(@fetched).to eq([])
    end

    it "fetches 0.18.0's Ruby 4.0 module by its name, and marks its pin with the Ruby" do
      rel = "https://gitlab.com/api/v4/projects/86092698/packages/generic/ruby-wasm-builder/0.18.0/"
      name = "ruby-4.0-wasm32-unknown-icp-full-0.18.0.wasm"
      base = WasmFixture.module_with_record(release: "0.18.0", ruby: "4.0.1")
      @served[rel + name] = base
      @served["#{rel}#{name}.sha256"] = "#{sha(base)}  #{name}\n"
      @served["#{rel}packer-0.18.0.tar.gz"] = @tarball
      @served["#{rel}packer-0.18.0.tar.gz.sha256"] = "#{sha(@tarball)}  packer-0.18.0.tar.gz\n"
      pack(config("build: full\nrelease: 0.18.0\nruby: 4.0\n")).fetch
      expect(@io.string).to include("module record: full 0.18.0 ruby 4.0.1", "pinned base_sha256 for full 0.18.0 ruby 4.0")
      expect(File.read(File.join(@dir, RubyWasmIcInstaller::Config::FILE)))
        .to include("base_sha256: '#{sha(base)}' # full 0.18.0 ruby 4.0, pinned by pack\n")
      expect(@fetched).not_to include(match(/ruby-3.3/))
      expect(@io.string).not_to include("the default")
    end

    it "notes the Default series when a Release publishes two Rubies and ruby: is not set" do
      rel = "https://gitlab.com/api/v4/projects/86092698/packages/generic/ruby-wasm-builder/0.18.0/"
      name = "ruby-3.3-wasm32-unknown-icp-full-0.18.0.wasm"
      base = WasmFixture.module_with_record(release: "0.18.0", ruby: "3.3.14")
      @served[rel + name] = base
      @served["#{rel}#{name}.sha256"] = "#{sha(base)}  #{name}\n"
      @served["#{rel}packer-0.18.0.tar.gz"] = @tarball
      @served["#{rel}packer-0.18.0.tar.gz.sha256"] = "#{sha(@tarball)}  packer-0.18.0.tar.gz\n"
      pack(config("build: full\nrelease: 0.18.0\n")).fetch
      expect(@io.string).to include("note: ruby 3.3, the default: Release 0.18.0 publishes Ruby 3.3 and 4.0; set ruby:",
                                    "pinned base_sha256 for full 0.18.0 ruby 3.3")
    end

    it "notes nothing for a Release that publishes one Ruby" do
      publish_sums
      pack.fetch
      expect(@io.string).not_to include("the default")
    end
  end
end
