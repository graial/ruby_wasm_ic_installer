# frozen_string_literal: true

# The canister half (W29, Q7, Q10, Q11, Q16) on MRI, over a temporary
# IC::DATA_DIR and the stand-in IC: what a canister would do with each call.
RSpec.describe RubyWasmIcInstaller::Canister do
  k = described_class

  around do |ex|
    Dir.mktmpdir do |dir|
      @data = File.join(dir, "data")
      Dir.mkdir(@data)
      k.data_dir = @data
      $LOAD_PATH.unshift("/app")
      @rest = $LOAD_PATH.drop(1)
      described_class.boot!
      ex.run
    end
  end

  def put(*files) = install_put(files.map { |p, b| { path: p, body: b } })
  def commit(gems = [], setup = nil) = install_commit({ gems: gems, setup: setup })
  def refused(&blk) = expect(&blk).to(raise_error(IC::Refusal))
  def gems_dir = File.join(@data, "gems")

  describe "installed, as protocol 7" do
    it "reports the protocol, the builder's Build, Release and linked extensions when it says them, and no load failures" do
      expect(installed).to include(protocol: 7, build: nil, release: nil, linked: nil, load_failures: [])
      IC.const_set(:BUILD, "full")
      IC.const_set(:RELEASE, "0.0.0")
      IC.const_set(:LINKED_EXTENSIONS, %w[json/ext/parser stringio].freeze)
      expect(installed).to include(build: "full", release: "0.0.0", linked: %w[json/ext/parser stringio])
    ensure
      %i[BUILD RELEASE LINKED_EXTENSIONS].each { IC.send(:remove_const, _1) if IC.const_defined?(_1) }
    end
  end

  describe "the Boot outcome" do
    it "is unreported until the Application calls boot_finished, and booted when it passes no error" do
      expect(installed[:boot]).to be_nil
      described_class.boot_finished
      expect(installed[:boot]).to eq("booted")
    end

    it "is failed, with the error's class and first line, when the Application passes one" do
      described_class.boot_finished(TypeError.new("no data source\nsecond line"))
      expect(installed[:boot]).to eq("failed TypeError: no data source")
    end

    it "counts only the first call in a boot, and is unreported again at the next boot" do
      described_class.boot_finished(TypeError.new("first"))
      described_class.boot_finished
      expect(installed[:boot]).to eq("failed TypeError: first")
      described_class.boot!
      expect(installed[:boot]).to be_nil
    end
  end

  describe "the generations that ran" do
    def gen(n, paths = []) = commit([], { generation: n, load_paths: paths })

    it "are none until a setup boots" do
      expect(installed[:history]).to eq([])
      gen(1)
      expect(installed[:history]).to eq([])
    end

    it "record each generation a boot loaded, with the Build and Release it booted under and its Boot outcome" do
      put(["rack-3.1.8/lib/rack.rb", ""])
      commit(["rack-3.1.8"], { generation: 1, load_paths: ["rack-3.1.8/lib"] })
      IC.const_set(:BUILD, "full")
      IC.const_set(:RELEASE, "0.15.0")
      described_class.boot!
      expect(installed[:history]).to eq([{ generation: 1, build: "full", release: "0.15.0", boot: nil,
                                           load_paths: ["rack-3.1.8/lib"], application: nil, manifest: nil, secrets: [] }])
      described_class.boot_finished
      expect(installed[:history].first).to include(boot: "booted", load_paths: ["rack-3.1.8/lib"])
    ensure
      %i[BUILD RELEASE].each { IC.send(:remove_const, _1) if IC.const_defined?(_1) }
    end

    it "list the newest first, once each: a generation booted again keeps its latest boot" do
      gen(1)
      described_class.boot!
      described_class.boot_finished(RuntimeError.new("no\tdatabase\nat all"))
      gen(2)
      described_class.boot!
      described_class.boot_finished
      expect(installed[:history].map { _1.values_at(:generation, :boot) })
        .to eq([[2, "booted"], [1, "failed RuntimeError: no database"]])
      gen(3)
      described_class.boot!
      described_class.boot_finished(RuntimeError.new("later"))
      write_setup_again = ->(n) { File.write(File.join(@data, "setup.rb"), File.read(File.join(@data, "setup.rb")).gsub(/\b3\b/, n.to_s)) }
      write_setup_again.(1)
      described_class.boot!
      described_class.boot_finished
      expect(installed[:history].map { _1.values_at(:generation, :boot) })
        .to eq([[1, "booted"], [3, "failed RuntimeError: later"], [2, "booted"]])
      expect(installed[:history].map { _1[:load_paths] }).to all(eq([]))
    end

    it "keep the last #{k::HISTORY_MAX}" do
      (1..k::HISTORY_MAX + 2).each do |n|
        gen(n)
        described_class.boot!
      end
      expect(installed[:history].map { _1[:generation] }).to eq((3..k::HISTORY_MAX + 2).to_a.reverse)
    end

    it "never fail the boot: a history the canister cannot write is left as it is" do
      Dir.mkdir(File.join(@data, "history"))
      gen(1)
      expect { described_class.boot! }.not_to raise_error
      expect(described_class.running_generation).to eq(1)
      expect(installed[:history]).to eq([])
    end
  end

  describe "the Installed Application" do
    d1 = "3f9a1c0e2b7d"
    d2 = "8e02d4a61c95"
    def app_dir = File.join(@data, "application")

    def install_app(digest, files = { "config.ru" => "run App\n" })
      put(*files.map { |p, b| ["application/#{digest}/#{p}", b] })
      commit(["application/#{digest}"])
    end

    it "arrives in .partial, is committed into its own folder, and is listed by its digest" do
      put(["application/#{d1}/config/application.rb", "class App; end\n"])
      expect(File.read(File.join(app_dir, ".partial", d1, "config/application.rb"))).to eq("class App; end\n")
      expect(installed).to include(partial: ["application/#{d1}"], applications: [])
      expect(commit(["application/#{d1}"])).to eq("committed 1 gems")
      expect(installed).to include(partial: [], applications: [d1])
      expect(File.file?(File.join(app_dir, d1, "config/application.rb"))).to be(true)
    end

    it "refuses a path or a name that isn't an application digest" do
      refused { put(["application/notadigest/config.ru", ""]) }
      refused { put(["application/#{d1}", ""]) }
      refused { commit(["application/#{d1}"]) }
      install_app(d1)
      refused { install_app(d1) }
      refused { install_remove("application/../gems") }
    end

    it "is named by the setup, loaded at boot, and given to the Application as application_dir" do
      expect(described_class.application_dir).to be_nil
      install_app(d1)
      commit([], { generation: 1, load_paths: [], application: d1 })
      expect(installed).to include(application: d1, running_application: nil)
      described_class.boot!
      expect(described_class.application_dir).to eq(File.join(app_dir, d1))
      expect(installed).to include(application: d1, running_application: d1)
      expect(installed[:history].first).to include(generation: 1, application: d1)
    end

    it "refuses a setup naming an application that isn't installed" do
      refused { commit([], { generation: 1, load_paths: [], application: d1 }) }
      refused { commit([], { generation: 1, load_paths: [], application: "../gems" }) }
    end

    it "keeps the gems' load paths apart from the application in the setup file" do
      put(["rack-3.1.8/lib/rack.rb", ""])
      commit(["rack-3.1.8"])
      install_app(d1)
      commit([], { generation: 1, load_paths: ["rack-3.1.8/lib"], application: d1 })
      expect(installed).to include(load_paths: ["rack-3.1.8/lib"], application: d1)
    end

    it "is removed only when neither the running boot nor the pending setup names it, or from .partial" do
      install_app(d1)
      commit([], { generation: 1, load_paths: [], application: d1 })
      described_class.boot!
      install_app(d2)
      commit([], { generation: 2, load_paths: [], application: d2 })
      refused { install_remove("application/#{d1}") }
      refused { install_remove("application/#{d2}") }
      described_class.boot!
      expect(install_remove("application/#{d1}")).to eq("removed application/#{d1}")
      expect(installed[:applications]).to eq([d2])
      put(["application/#{d1}/config.ru", ""])
      expect(install_remove("application/#{d1}")).to eq("removed application/#{d1} from .partial")
      refused { install_remove("application/#{d1}") }
    end
  end

  describe "the require recorder" do
    def install_gem(name, body)
      put(["#{name}-1.0.0/lib/#{name}.rb", body])
      commit(["#{name}-1.0.0"], { generation: 1, load_paths: ["#{name}-1.0.0/lib"] })
      described_class.boot!
    end

    it "records an outermost require that raises out of an installed gem, and raises it unchanged" do
      install_gem("badgem", "raise LoadError, \"cannot load such file -- dep\\nsecond line\"\n")
      expect { require "badgem" }.to raise_error(LoadError, /cannot load such file -- dep/)
      expect(installed[:load_failures]).to eq(["badgem-1.0.0: LoadError: cannot load such file -- dep"])
    end

    it "records nothing once the Application has called boot_finished: a request's require is not the boot's" do
      install_gem("badgem", "raise LoadError, 'x'\n")
      described_class.boot_finished
      expect { require "badgem" }.to raise_error(LoadError)
      expect(installed[:load_failures]).to eq([])
    end

    it "records a syntax error in a gem as well" do
      install_gem("syn", "def (\n")
      expect { require "syn" }.to raise_error(SyntaxError)
      expect(installed[:load_failures].first).to start_with("syn-1.0.0: SyntaxError:")
    end

    it "does not record a gem's own rescued, optional require, nor the app's own failure" do
      install_gem("opt", "begin\n  require 'nothing_here'\nrescue LoadError\nend\n")
      expect(require("opt")).to be(true)
      expect { require "not_a_gem_at_all" }.to raise_error(LoadError)
      expect(installed[:load_failures]).to eq([])
    end

    it "keeps at most MAX_FAILURES, and starts empty at each boot" do
      install_gem("badgem", "raise LoadError, 'x'\n")
      (k::MAX_FAILURES + 5).times { expect { require "badgem" }.to raise_error(LoadError) }
      expect(installed[:load_failures].size).to eq(k::MAX_FAILURES)
      described_class.boot!
      expect(installed[:load_failures]).to eq([])
    end

    it "leaves a successful require alone" do
      install_gem("fine", "FINE = 1\n")
      expect(require("fine")).to be(true)
      expect(FINE).to eq(1)
    ensure
      Object.send(:remove_const, :FINE) if Object.const_defined?(:FINE)
    end
  end

  describe "install_verify" do
    it "requires each name and says ok or what failed, recording nothing" do
      put(["good-1.0.0/lib/good.rb", "GOOD = 1\n"])
      commit(["good-1.0.0"], { generation: 1, load_paths: ["good-1.0.0/lib"] })
      described_class.boot!
      expect(install_verify(%w[good nope])).to eq(["ok good", "FAIL nope: LoadError: cannot load such file -- nope"])
      expect(installed[:load_failures]).to eq([])
    ensure
      Object.send(:remove_const, :GOOD) if Object.const_defined?(:GOOD)
    end

    it "is for controllers only" do
      refused { IC.controller = false; install_verify(["x"]) }
    end
  end

  describe "install_put" do
    it "writes into .partial/<name-version>/, making directories, and says what it wrote" do
      expect(put(["rack-3.1.8/lib/rack.rb", "R"], ["rack-3.1.8/lib/rack/a/b.rb", "AB"]))
        .to eq("wrote 2 files, 3 bytes")
      expect(File.read(File.join(gems_dir, ".partial/rack-3.1.8/lib/rack/a/b.rb"))).to eq("AB")
      expect(installed[:gems]).to eq([])
      expect(installed[:partial]).to eq(["rack-3.1.8"])
    end

    it "is for controllers only, and writes nothing for anyone else" do
      IC.controller = false
      expect { put(["rack-3.1.8/lib/rack.rb", "R"]) }.to raise_error(IC::Refusal, "only a controller may install code")
    end

    {
      "/etc/passwd" => /relative/, "rack-3.1.8/../../x.rb" => /\.\./, "rack-3.1.8//x.rb" => /empty segment/,
      "rack-3.1.8/./x.rb" => /\. or \.\./, "rack-3.1.8" => /<name-version>\/<file>/,
      "rack/lib/rack.rb" => /not a gem version/, ".partial/lib/x.rb" => /not a gem version/,
      "../rack-3.1.8/x.rb" => /\.\./
    }.each do |path, why|
      it "refuses the path #{path.inspect}" do
        expect { put([path, "x"]) }.to raise_error(IC::Refusal, why)
      end
    end
  end

  describe "install_commit" do
    before { put(["rack-3.1.8/lib/rack.rb", "R"], ["roda-3.109.0/lib/roda.rb", "D"]) }

    it "renames each named .partial directory into place" do
      expect(commit(%w[rack-3.1.8])).to eq("committed 1 gems")
      expect(installed).to include(gems: ["rack-3.1.8"], partial: ["roda-3.109.0"])
    end

    it "writes the setup file, last, naming its generation and load paths" do
      reply = commit(%w[rack-3.1.8 roda-3.109.0], { generation: 1, load_paths: %w[rack-3.1.8/lib roda-3.109.0/lib] })
      expect(reply).to eq("committed 2 gems; wrote setup generation 1")
      expect(installed).to include(pending: 1, running: nil, load_paths: %w[rack-3.1.8/lib roda-3.109.0/lib])
      expect(File.read(File.join(@data, "setup.rb"))).to start_with(k::SETUP_HEAD)
    end

    it "refuses a version with nothing in .partial, one already installed, and a bad name" do
      expect { commit(%w[sinatra-4.0.0]) }.to raise_error(IC::Refusal, /nothing in .partial/)
      commit(%w[rack-3.1.8])
      put(["rack-3.1.8/lib/rack.rb", "R2"])
      expect { commit(%w[rack-3.1.8]) }.to raise_error(IC::Refusal, /already installed/)
      expect { commit(["../x-1"]) }.to raise_error(IC::Refusal, /not a gem version/)
    end

    it "refuses a setup naming a load path that is not inside an installed gem" do
      commit(%w[rack-3.1.8])
      expect { commit([], { generation: 1, load_paths: %w[roda-3.109.0/lib] }) }
        .to raise_error(IC::Refusal, /roda-3.109.0\/lib is not inside an installed gem/)
      expect { commit([], { generation: 1, load_paths: %w[rack-3.1.8/nope] }) }
        .to raise_error(IC::Refusal, /not inside an installed gem/)
      expect { commit([], { generation: 1, load_paths: %w[../etc] }) }.to raise_error(IC::Refusal)
    end

    it "refuses a generation that does not go up, past the pending one and the running one" do
      commit(%w[rack-3.1.8], { generation: 2, load_paths: %w[rack-3.1.8/lib] })
      expect { commit([], { generation: 2, load_paths: %w[rack-3.1.8/lib] }) }.to raise_error(IC::Refusal, /above/)
      expect { commit([], { generation: 0, load_paths: [] }) }.to raise_error(IC::Refusal, /above/)
      described_class.boot!
      expect(installed[:running]).to eq(2)
    end

    it "is for controllers only" do
      IC.controller = false
      expect { commit(%w[rack-3.1.8]) }.to raise_error(IC::Refusal, /only a controller/)
    end
  end

  describe "the boot" do
    before do
      put(["rack-3.1.8/lib/rack.rb", "R"], ["roda-3.109.0/lib/roda.rb", "D"])
      commit(%w[rack-3.1.8 roda-3.109.0], { generation: 1, load_paths: %w[rack-3.1.8/lib roda-3.109.0/lib] })
    end

    it "takes effect at the next boot, not at once" do
      expect(installed).to include(running: nil, pending: 1)
      expect($LOAD_PATH).to eq(["/app", *@rest])
    end

    it "puts the load paths after /app and before the rest (the Shipped library), in the lock's order" do
      described_class.boot!
      expect($LOAD_PATH).to eq(["/app", File.join(gems_dir, "rack-3.1.8/lib"), File.join(gems_dir, "roda-3.109.0/lib"),
                                *@rest])
      expect(installed).to include(running: 1, pending: 1, running_paths: %w[rack-3.1.8/lib roda-3.109.0/lib])
    end

    it "puts them first when there is no /app, and adds none twice" do
      $LOAD_PATH.delete("/app")
      described_class.boot!
      described_class.boot!
      expect($LOAD_PATH).to eq([File.join(gems_dir, "rack-3.1.8/lib"), File.join(gems_dir, "roda-3.109.0/lib"), *@rest])
    end

    it "boots with nothing installed when there is no setup file" do
      File.delete(File.join(@data, "setup.rb"))
      described_class.boot!
      expect(installed).to include(running: nil, pending: nil, load_paths: [], running_paths: [])
    end

    it "reads no generation and no paths from a setup file without them" do
      File.write(File.join(@data, "setup.rb"), "# nothing\n")
      expect(installed).to include(pending: nil, load_paths: [])
    end
  end

  describe "install_remove" do
    before do
      put(["rack-3.1.7/lib/rack.rb", "old"], ["rack-3.1.8/lib/rack.rb", "new"])
      commit(%w[rack-3.1.7], { generation: 1, load_paths: %w[rack-3.1.7/lib] })
      k.boot! # running: 3.1.7
      commit(%w[rack-3.1.8], { generation: 2, load_paths: %w[rack-3.1.8/lib] }) # pending: 3.1.8
    end

    it "refuses a version the running boot names, and one the pending setup names" do
      expect { install_remove("rack-3.1.7") }.to raise_error(IC::Refusal, /running boot \(generation 1\)/)
      expect { install_remove("rack-3.1.8") }.to raise_error(IC::Refusal, /pending setup \(generation 2\)/)
    end

    it "removes a version once neither names it, files and directories" do
      k.boot! # running: 3.1.8
      expect(install_remove("rack-3.1.7")).to eq("removed rack-3.1.7")
      expect(installed[:gems]).to eq(["rack-3.1.8"])
      expect(Dir.exist?(File.join(gems_dir, "rack-3.1.7"))).to be(false)
    end

    it "removes a half-sent version from .partial" do
      put(["sinatra-4.0.0/lib/sinatra.rb", "S"])
      expect(install_remove("sinatra-4.0.0")).to eq("removed sinatra-4.0.0 from .partial")
      expect(installed[:partial]).to eq([])
    end

    it "refuses a version that is not installed, a bad name, and a stranger" do
      expect { install_remove("rails-8.0.0") }.to raise_error(IC::Refusal, /not installed/)
      expect { install_remove("..") }.to raise_error(IC::Refusal, /not a gem version/)
      expect { install_remove(nil) }.to raise_error(IC::Refusal, /not a gem version/)
      IC.controller = false
      expect { install_remove("rack-3.1.7") }.to raise_error(IC::Refusal, /only a controller/)
    end

    it "removes a symlink as a file, without following it" do
      described_class.boot!
      target = File.join(File.dirname(@data), "outside")
      Dir.mkdir(target)
      File.symlink(target, File.join(gems_dir, "rack-3.1.7/lib/link"))
      install_remove("rack-3.1.7")
      expect(Dir.exist?(target)).to be(true)
    end
  end

  describe "on a minimal canister" do
    src = File.read(File.expand_path("../lib/ruby_wasm_ic_installer/canister.rb", __dir__))
    code = src.lines.reject { _1.lstrip.start_with?("#") }.join

    it "names no Encoding constant, which a canister lacks (ADR-0060)" do
      expect(code).not_to match(/Encoding::/)
    end

    it "requires no library, so it loads with core Ruby and the builder's IC alone" do
      # It wraps and calls `require` (the recorder, install_verify), but never
      # loads a library of its own by name.
      expect(code).not_to match(/\brequire_relative\b|^\s*require\s+["']/)
    end

    it "defines the four handlers its Declarations name, at the top level" do
      %i[install_put install_commit install_remove install_verify installed].each do |m|
        expect(Object.private_method_defined?(m)).to be(true), m.to_s
      end
    end

    it "boots on require only where IC::DATA_DIR is defined" do
      expect(src).to end_with("RubyWasmIcInstaller::Canister.boot! if defined?(IC::DATA_DIR)\n")
    end
  end

  # The fork's note of 18 December 2026: on Ruby 4.0 a `require` wrapper
  # prepended to Kernel breaks once RubyGems or Zeitwerk aliases `require`
  # in Kernel afterwards (the alias captures the prepended method, whose
  # `super` then finds nothing). RequireRecorder is prepended to Object, so a
  # later Kernel alias wraps beneath it. Run apart, so Kernel stays as it is
  # here; CI runs it on 3.3, 3.4 and 4.0.
  it "keeps recording when Kernel's require is aliased and wrapped after the boot, as RubyGems and Zeitwerk do" do
    lib = File.expand_path("../lib", __dir__)
    script = <<~RUBY
      require "ruby_wasm_ic_installer/canister"
      Object.prepend(RubyWasmIcInstaller::Canister::RequireRecorder)
      seen = []
      RubyWasmIcInstaller::Canister.define_singleton_method(:record_require) { |&b| b.call }
      %i[gems zeitwerk].each do |who|
        Kernel.module_eval do
          alias_method :"\#{who}_original_require", :require
          define_method(:require) { |path| seen << [who, path]; send(:"\#{who}_original_require", path) }
          private :require
        end
      end
      require "digest"
      Object.new.send(:require, "set")
      print seen.map(&:last).uniq.join(" ")
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script)
    expect([err, status.success?]).to eq(["", true])
    expect(out.split).to include("digest", "set")
  end
end
