# frozen_string_literal: true

# The Installer reconciling the declared target (config, flags) with what the
# canister reports, on a minimal and on a full canister, in memory.
RSpec.describe RubyWasmIcInstaller::Installer do
  def lockfile(*gems, ruby: nil)
    specs = gems.map { |n, v| "    #{n} (#{v})" }.join("\n")
    RubyWasmIcInstaller::Lockfile.new("GEM\n  remote: https://rubygems.org/\n  specs:\n#{specs}\n\nPLATFORMS\n  ruby\n\n" \
                                      "DEPENDENCIES\n  rack\n#{ruby ? "\nRUBY VERSION\n   ruby #{ruby}\n" : ''}")
  end

  def build(config: RubyWasmIcInstaller::Config.empty, flags: {})
    described_class.new(runner: @canister, config: config, flags: flags,
                        gem_files: RubyWasmIcInstaller::GemFiles.new(cache: File.join(@dir, "cache"), fetcher: @factory.fetcher))
  end

  def config(text)
    path = File.join(@dir, "config.yml")
    File.write(path, text)
    RubyWasmIcInstaller::Config.read(path)
  end

  around do |ex|
    Dir.mktmpdir do |dir|
      @dir = dir
      @factory = GemFactory.new(File.join(dir, "gems"))
      @canister = InMemoryCanister.new(File.join(dir, "data").tap { Dir.mkdir(_1) })
      @factory.build("rack", "3.1.8", "lib/rack.rb" => "module Rack; end\n")
      @factory.build("stringio", "3.1.2", { "lib/stringio.rb" => "", "ext/s/extconf.rb" => "" }, extensions: ["ext/s/extconf.rb"])
      @factory.build("ruby_wasm_ic_minimal", "0.1.4", "lib/ruby_wasm_ic_minimal.rb" => "",
                     "lib/ruby_wasm_ic_minimal/standins/stringio.rb" => "")
      @factory.build("ruby_wasm_ic_minimal", "0.1.5", "lib/ruby_wasm_ic_minimal.rb" => "",
                     "lib/ruby_wasm_ic_minimal/standins/stringio.rb" => "")
      @factory.build("net-http", "0.4.0", "lib/net/http.rb" => "")
      @factory.build("active_support_like", "1.0.0", "lib/other.rb" => "")
      %w[2.9.1 2.7.1].each do |v|
        @factory.build("json", v, { "lib/json.rb" => "", "ext/json/ext/parser/extconf.rb" => "" },
                       extensions: ["ext/json/ext/parser/extconf.rb"])
      end
      @factory.build("monitor", "0.3.0", "lib/monitor.rb" => "")
      @factory.build("zlib", "3.1.1", { "ext/zlib/extconf.rb" => "", "lib/zlib.rb" => "" }, extensions: ["ext/zlib/extconf.rb"])
      @factory.build("eucgem", "1.0.0", "lib/eucgem.rb" => "# -*- coding: euc-jp -*-\nX = 1\n",
                     "lib/eucgem/bin.rb" => "# encoding: binary\n")
      ex.run
    end
  end

  describe "install on full" do
    let(:full) { config("build: full\nrelease: 0.13.0\n") }

    it "skips the linked stringio, not refusing it as a C extension, and says where the target came from" do
      report = build(config: full).install(lockfile(%w[rack 3.1.8], %w[stringio 3.1.2]))
      expect(report).to include("skip stringio-3.1.2: linked into the full module, so it is not sent",
                                "target: full 0.13.0 (build from #{full.path}, release from #{full.path})")
      expect(@factory.fetched).to eq(["rack-3.1.8"])
    end

    it "refuses ruby_wasm_ic_minimal by name before sending anything" do
      expect { build(config: full).install(lockfile(%w[rack 3.1.8], %w[ruby_wasm_ic_minimal 0.1.5])) }
        .to raise_error(described_class::Refused, /ruby_wasm_ic_minimal-0.1.5: .*remove it from the Gemfile/m)
      expect(@canister.calls.map(&:first)).to eq(["installed"])
    end

    it "refuses prism by name on either Build, saying Ruby has its own built in" do
      %w[minimal full].each do |b|
        c = config("build: #{b}\nrelease: 0.15.0\n")
        expect { build(config: c).install(lockfile(%w[rack 3.1.8], %w[prism 2.1.0])) }
          .to raise_error(described_class::Refused, /prism-2.1.0: Ruby 3.3 has Prism 0.19.0 built in, which `require "prism"` loads/)
      end
      expect(@canister.calls.map(&:first).uniq).to eq(["installed"])
      expect(@factory.fetched).to eq([])
    end

    it "still refuses other compiled gems, pointing at the builder" do
      @factory.build("nokogiri_like", "1.0.0", { "lib/n.rb" => "", "ext/e/extconf.rb" => "" },
                     extensions: ["ext/e/extconf.rb"])
      expect { build(config: full).install(lockfile(%w[nokogiri_like 1.0.0])) }
        .to raise_error(RubyWasmIcInstaller::GemFiles::Refused, /has to be added to ruby_wasm_builder/)
    end
  end

  describe "linked gems on full" do
    let(:full) { config("build: full\nrelease: 0.13.0\n") }

    it "skips every gem a linked extension maps to, not refusing it as compiled" do
      report = build(config: full).install(lockfile(%w[rack 3.1.8], %w[json 2.7.1], %w[zlib 3.1.1]))
      expect(report).to include("skip json-2.7.1: linked into the full module, so it is not sent",
                                "skip zlib-3.1.1: linked into the full module, so it is not sent")
      expect(@factory.fetched).to eq(["rack-3.1.8"])
    end

    it "warns when the locked version is not the one full links, and notes a gem full has as part of Ruby" do
      report = build(config: full).install(lockfile(%w[json 2.9.1], %w[monitor 0.3.0]))
      expect(report).to include("warning: json-2.9.1 is locked; full links json 2.7.1, which is what will load",
                                "skip monitor-0.3.0: linked into the full module, so it is not sent",
                                "note: monitor-0.3.0 is locked; full carries monitor as part of Ruby 3.3.3, not as a gem")
      expect(build(config: full).install(lockfile(%w[json 2.7.1], %w[zlib 3.1.1])).grep(/warning|note/)).to eq([])
    end

    it "refuses the version warning under --strict or strict: true, before anything is sent, and not the note" do
      lock = lockfile(%w[rack 3.1.8], %w[json 2.9.1])
      expect { build(config: full, flags: { strict: true }).install(lock) }
        .to raise_error(described_class::Refused, /refused \(strict\): nothing was sent:\n  json-2.9.1 is locked; full links json 2.7.1/)
      expect { build(config: config("build: full\nrelease: 0.13.0\nstrict: true\n")).install(lock) }
        .to raise_error(described_class::Refused)
      expect(@canister.calls.map(&:first).uniq).to eq(["installed"])
      expect(build(config: full, flags: { strict: true }).install(lockfile(%w[monitor 0.3.0]))).to include(match(/\Anote: monitor/))
    end

    it "uses the canister's list when it runs the target, and reports drift from the table" do
      @canister.build = "full"
      @canister.release = "0.13.0"
      @canister.linked = %w[stringio json/ext/parser json/ext/generator newext]
      report = build(config: full).install(lockfile(%w[rack 3.1.8], %w[json 2.7.1]))
      expect(report).to include("skip json-2.7.1: linked into the full module, so it is not sent",
                                "drift: the canister links newext, which this Installer's table lacks",
                                match(/\Adrift: this Installer's table has .*zlib, which the canister does not link\z/))
      expect(build(config: full).install(lockfile(%w[newext 1.0.0])))
        .to include("note: newext-1.0.0 is locked; full links newext, a version this Installer does not mirror")
      expect { build(config: full).install(lockfile(%w[zlib 3.1.1])) }
        .to raise_error(RubyWasmIcInstaller::GemFiles::Refused, /zlib-3.1.1 has a C extension/)
    end

    it "uses the table in a transition, when the canister's list is for the module it runs now" do
      @canister.build = "minimal"
      @canister.release = "0.13.0"
      @canister.linked = []
      report = build(config: full).install(lockfile(%w[json 2.7.1]))
      expect(report).to include("skip json-2.7.1: linked into the full module, so it is not sent")
      expect(report.grep(/drift/)).to eq([])
    end

    it "mirrors 0.17.2's versions (Ruby 3.3.14): json 2.7.2 loads there, 2.7.1 before" do
      lock = lockfile(%w[json 2.7.1], %w[zlib 3.1.2], %w[monitor 0.3.0])
      report = build(config: config("build: full\nrelease: 0.17.2\n")).install(lock)
      expect(report).to include("warning: json-2.7.1 is locked; full links json 2.7.2, which is what will load",
                                "note: monitor-0.3.0 is locked; full carries monitor as part of Ruby 3.3.14, not as a gem")
      expect(report.grep(/zlib/)).to eq(["skip zlib-3.1.2: linked into the full module, so it is not sent"])
      expect(build(config: config("build: full\nrelease: 0.17.1\n")).install(lock))
        .to include("warning: zlib-3.1.2 is locked; full links zlib 3.1.1, which is what will load")
    end

    it "names each Ruby's version when the Release doesn't say which, warning only of a version none links" do
      @factory.build("zlib", "3.1.2", { "ext/zlib/extconf.rb" => "", "lib/zlib.rb" => "" }, extensions: ["ext/zlib/extconf.rb"])
      report = build(config: config("build: full\n")).install(lockfile(%w[json 2.9.1], %w[zlib 3.1.2], %w[date 3.3.4]))
      expect(report).to include("warning: json-2.9.1 is locked; full links json 2.7.1 or 2.7.2 or 2.18.3, by Release: " \
                                "declare release: and ruby: to know which",
                                "note: zlib-3.1.2 is locked; full links zlib 3.1.1 or 3.1.2 or 3.2.3, by Release: " \
                                "declare release: and ruby: to know which")
      expect(report.grep(/date/)).to eq(["skip date-3.3.4: linked into the full module, so it is not sent",
                                         "note: date-3.3.4 is locked; full links date 3.3.4 or 3.5.1, by Release: " \
                                         "declare release: and ruby: to know which"])
    end

    it "takes a dry run's module (release 0.0.0) as no Release: no transition, but its list counts on its Build" do
      @canister.build = "full"
      @canister.release = "0.0.0"
      @canister.linked = %w[json/ext/parser]
      report = build(config: full).install(lockfile(%w[rack 3.1.8]))
      expect(report.grep(/transition/)).to eq([])
      expect(report).to include(match(/\Adrift: this Installer's table has/))
      expect(build.status).to include("target: full (build from the canister)")
    end

  end

  # 0.9.1's decision 8: each gem about to be sent is checked against the Ruby
  # the target carries, on this machine, before anything is sent.
  describe "the target's Ruby" do
    before do
      @factory.build("old_gem", "1.0.0", { "lib/old_gem.rb" => "" }, required_ruby_version: "< 4.0")
      @factory.build("new_gem", "1.0.0", { "lib/new_gem.rb" => "" }, required_ruby_version: ">= 3.4")
    end

    it "refuses a gem whose required_ruby_version excludes the target's Ruby, sending nothing" do
      cfg = config("build: full\nrelease: 0.18.0\nruby: 4.0\n")
      expect { build(config: cfg).install(lockfile(%w[rack 3.1.8], %w[old_gem 1.0.0])) }
        .to raise_error(described_class::Refused, /refused: nothing was sent:\n  old_gem-1.0.0 requires Ruby < 4.0, and the target carries Ruby 4.0.10/)
      expect(@canister.calls.map(&:first)).to eq(["installed"])
      expect(build(config: cfg).install(lockfile(%w[rack 3.1.8], %w[new_gem 1.0.0]))).to include(match(/send new_gem-1.0.0/))
    end

    it "checks against the Ruby a Release carries where the tables say it" do
      expect { build(config: config("build: full\nrelease: 0.17.2\n")).install(lockfile(%w[new_gem 1.0.0])) }
        .to raise_error(described_class::Refused, /new_gem-1.0.0 requires Ruby >= 3.4, and the target carries Ruby 3.3.14/)
    end

    it "warns when it excludes only one Ruby the target may carry, which --strict refuses" do
      cfg = config("build: full\nrelease: 0.18.0\n")
      expect(build(config: cfg).install(lockfile(%w[old_gem 1.0.0]), dry_run: true))
        .to include(match(/warning: old_gem-1.0.0 requires Ruby < 4.0, which excludes Ruby 4.0.10, one the target may carry/))
      expect { build(config: cfg, flags: { strict: true }).install(lockfile(%w[old_gem 1.0.0])) }
        .to raise_error(described_class::Refused, /refused \(strict\).*\n  old_gem-1.0.0 requires Ruby < 4.0/m)
    end

    it "warns when the lock was made on another Ruby series than the target's" do
      cfg = config("build: full\nrelease: 0.18.0\nruby: 4.0\n")
      expect(build(config: cfg).install(lockfile(%w[rack 3.1.8], ruby: "3.3.6p108"), dry_run: true))
        .to include(match(/warning: the lock was made with Ruby 3.3.6 \(its RUBY VERSION\), and the target carries Ruby 4.0.10: lock again on Ruby 4.0/))
      expect(build(config: cfg).install(lockfile(%w[rack 3.1.8], ruby: "4.0.1"), dry_run: true))
        .not_to include(match(/the lock was made/))
      expect { build(config: cfg, flags: { strict: true }).install(lockfile(%w[rack 3.1.8], ruby: "3.3.6")) }
        .to raise_error(described_class::Refused, /refused \(strict\)/)
    end
  end

  describe "Known Releases" do
    it "refuses a target Release before 0.13.0, on either Build, naming where it came from" do
      %w[minimal full].each do |b|
        c = config("build: #{b}\nrelease: 0.12.0\n")
        expect { build(config: c).install(lockfile(%w[rack 3.1.8])) }
          .to raise_error(RubyWasmIcInstaller::Error, /#{c.path}: release 0.12.0 is older than this Installer knows \(0.13.0 or later\)/)
      end
      expect(@canister.calls.map(&:first).uniq).to eq(["installed"])
    end

    it "warns of a target Release newer than it knows, and installs" do
      report = build(config: config("build: minimal\nrelease: 0.18.1\n")).install(lockfile(%w[rack 3.1.8]))
      expect(report).to include("warning: release 0.18.1 is newer than this Installer knows (0.18.0 at most): " \
                                "its tables may be out of date",
                                match(/\Asend rack-3.1.8/))
    end

    it "refuses that Release under --strict, before anything is sent" do
      c = config("build: minimal\nrelease: 0.18.1\n")
      expect { build(config: c, flags: { strict: true }).install(lockfile(%w[rack 3.1.8])) }
        .to raise_error(described_class::Refused, /refused \(strict\).*\n  release 0.18.1 is newer than this Installer knows/m)
      expect(@canister.calls.map(&:first).uniq).to eq(["installed"])
    end

    it "are shown by status, with the warning when the target is newer" do
      expect(build.status).to include("known releases: 0.13.0 to 0.18.0 (ruby_wasm_ic_installer #{RubyWasmIcInstaller::VERSION})")
      expect(build(config: config("build: minimal\nrelease: 0.18.1\n")).status)
        .to include(match(/\Awarning: release 0.18.1 is newer than this Installer knows/))
    end

    it "warns of nothing for a Release it knows" do
      %w[0.13.0 0.14.0 0.15.0 0.16.0 0.17.0 0.17.1 0.17.2 0.18.0].each do |r|
        expect(build(config: config("build: minimal\nrelease: #{r}\n")).install(lockfile(%w[rack 3.1.8])).grep(/newer than/))
          .to eq([])
      end
    end
  end

  describe "--strict and an assumed target" do
    it "refuses when nothing says what the target is" do
      expect { build(flags: { strict: true }).install(lockfile(%w[rack 3.1.8])) }
        .to raise_error(described_class::Refused, /refused \(strict\).*\n  the target is assumed/m)
      expect(build(config: config("build: minimal\n"), flags: { strict: true }).install(lockfile(%w[rack 3.1.8])))
        .to include(match(/\Asend rack-3.1.8/))
    end
  end

  describe "magic comments by Release" do
    it "sends files in any encoding Ruby knows, unrewritten, from 0.13.0" do
      report = build(config: config("build: minimal\nrelease: 0.13.0\n")).install(lockfile(%w[eucgem 1.0.0]))
      expect(report.grep(/rewrite/)).to eq([])
      expect(File.read(File.join(@canister.dir, "gems/eucgem-1.0.0/lib/eucgem/bin.rb"))).to eq("# encoding: binary\n")
    end

    it "does the same when the Release is unknown, since no Release it knows has fewer" do
      report = build.install(lockfile(%w[eucgem 1.0.0]))
      expect(report.grep(/rewrite/)).to eq([])
      expect(File.read(File.join(@canister.dir, "gems/eucgem-1.0.0/lib/eucgem.rb"))).to start_with("# -*- coding: euc-jp -*-")
    end
  end

  describe "install on minimal" do
    it "assumes minimal with a printed line when nothing says otherwise, as 0.1.x did" do
      report = build.install(lockfile(%w[rack 3.1.8]))
      expect(report).to include(match(/\Atarget: minimal \(build from assumed: /))
    end

    it "refuses ruby_wasm_ic_minimal 0.1.4 for minimal 0.13.0 and sends nothing" do
      c = config("build: minimal\nrelease: 0.13.0\n")
      expect { build(config: c).install(lockfile(%w[rack 3.1.8], %w[ruby_wasm_ic_minimal 0.1.4])) }
        .to raise_error(described_class::Refused, /update it to 0.1.5/)
      expect(build(config: c).install(lockfile(%w[rack 3.1.8], %w[ruby_wasm_ic_minimal 0.1.5])))
        .to include(match(/\Asend rack-3.1.8/))
    end

    it "refuses ruby_wasm_ic_minimal 0.1.4 when the Release is unknown, since every Release it knows refuses it" do
      expect { build(config: config("build: minimal\n")).install(lockfile(%w[rack 3.1.8], %w[ruby_wasm_ic_minimal 0.1.4])) }
        .to raise_error(described_class::Refused, /update it to 0.1.5/)
    end

    it "lets flags override the config" do
      c = config("build: minimal\nrelease: 0.12.0\n")
      report = build(config: c, flags: { build: "full", release: "0.13.0" }).install(lockfile(%w[rack 3.1.8]))
      expect(report).to include("target: full 0.13.0 (build from --build, release from --release)")
    end
  end

  describe "the transition" do
    it "is reported when the canister runs another Build or Release than the declared one" do
      @canister.build = "minimal"
      @canister.release = "0.12.0"
      report = build(config: config("build: full\nrelease: 0.13.0\n")).install(lockfile(%w[rack 3.1.8]))
      expect(report).to include("canister: protocol 7, build minimal, release 0.12.0",
                                "transition: the canister runs minimal 0.12.0; this is for full 0.13.0")
    end

    it "is not reported when they agree, or when the canister reports nothing" do
      @canister.build = "minimal"
      @canister.release = "0.13.0"
      expect(build(config: config("build: minimal\nrelease: 0.13.0\n")).install(lockfile(%w[rack 3.1.8])).grep(/transition/)).to eq([])
      expect(build(config: config("build: minimal\n")).install(lockfile(%w[rack 3.1.8])).grep(/transition/)).to eq([])
      @canister.build = nil
      @canister.release = nil
      expect(build.install(lockfile(%w[rack 3.1.8])).grep(/transition/)).to eq([])
    end

    it "uses what the canister reports as the target when nothing is declared" do
      @canister.build = "full"
      @canister.release = "0.13.0"
      expect(build.status).to include("target: full 0.13.0 (build from the canister, release from the canister)")
    end
  end

  describe "status" do
    it "shows the setup's gems that the target refuses" do
      # As an older Installer could have sent it.
      install_put([{ path: "ruby_wasm_ic_minimal-0.1.4/lib/ruby_wasm_ic_minimal.rb", body: "" }])
      install_commit({ gems: ["ruby_wasm_ic_minimal-0.1.4"],
                       setup: { generation: 1, load_paths: ["ruby_wasm_ic_minimal-0.1.4/lib"] } })
      st = build(config: config("build: minimal\nrelease: 0.13.0\n")).status
      expect(st).to include(match(/\Arefuses minimal 0.13.0: ruby_wasm_ic_minimal-0.1.4: .*update it to 0.1.5/))
    end

    it "says so when the canister half is protocol 2, and still works" do
      @canister.protocol_two!
      expect(build.status).to include(match(/\Acanister half: protocol 2, which reports no linked extensions: re-run/))
      expect(build.install(lockfile(%w[rack 3.1.8]))).to include("setup generation 1 takes effect at the next upgrade")
    end

    it "says so when the canister half is protocol 1, and still works" do
      @canister.protocol_one!
      st = build.status
      expect(st).to include(match(/\Acanister half: protocol 1, which reports no Build and no load failures: run/))
      expect(build.install(lockfile(%w[rack 3.1.8]))).to include("setup generation 1 takes effect at the next upgrade")
    end

    it "lists the boot's load failures" do
      build.install(lockfile(%w[rack 3.1.8]))
      File.write(File.join(@canister.dir, "gems/rack-3.1.8/lib/rack.rb"), "raise LoadError, 'cannot load such file -- x'\n")
      @canister.upgrade!
      expect { require "rack" }.to raise_error(LoadError)
      expect(build.status).to include("load failure: rack-3.1.8: LoadError: cannot load such file -- x")
    end
  end

  describe "the Boot outcome" do
    # A boot in which installed rack-3.1.8 raised a LoadError that the
    # Application rescued, then reported `outcome` (:booted, an error, or
    # nothing).
    def boot_with_rescued_failure(outcome = nil)
      build.install(lockfile(%w[rack 3.1.8]))
      File.write(File.join(@canister.dir, "gems/rack-3.1.8/lib/rack.rb"), "raise LoadError, 'cannot load such file -- x'\n")
      @canister.upgrade!
      begin
        require "rack"
      rescue LoadError
        nil
      end
      RubyWasmIcInstaller::Canister.boot_finished(outcome == :booted ? nil : outcome) if outcome
    end

    let(:failure) { "rack-3.1.8: LoadError: cannot load such file -- x" }

    it "shows a booted boot's load failures as rescued, and verify passes" do
      boot_with_rescued_failure(:booted)
      expect(build.status).to include("boot: booted", "rescued during boot: #{failure}")
      expect(build.status.grep(/\Aload failure:/)).to eq([])
      expect(build.verify).to eq(["no verify: list in .ruby_wasm_ic_installer.yml; checking the boot's load failures only",
                                  "boot: booted", "rescued during boot: #{failure}",
                                  "verified: 0 require names; the boot reported it booted"])
    end

    it "shows a failed boot's error first and its load failures as clues, and verify fails on the error" do
      boot_with_rescued_failure(TypeError.new("no data source"))
      expect(build.status).to include("boot: failed TypeError: no data source", "before the failure: #{failure}")
      expect { build.verify }.to raise_error(described_class::VerifyFailed) { |e|
        expect(e.lines).to include("boot: failed TypeError: no data source", "before the failure: #{failure}", "1 failed")
      }
    end

    it "counts load failures as today when the Application doesn't report it, and says how to" do
      boot_with_rescued_failure
      expect(build.status).to include("boot: not reported (call RubyWasmIcInstaller::Canister.boot_finished at the " \
                                      "end of the boot to report it)", "load failure: #{failure}")
      expect { build.verify }.to raise_error(described_class::VerifyFailed) { |e| expect(e.lines).to include("1 failed") }
    end

    it "asks for setup on a protocol 3 canister half, and counts load failures as today" do
      @canister.protocol_three!
      boot_with_rescued_failure
      st = build.status
      expect(st).to include("canister half: protocol 3, which reports no Boot outcome: re-run " \
                            "`ruby_wasm_ic_installer setup` to update it", "load failure: #{failure}")
      expect(st.grep(/\Aboot:/)).to eq([])
    end

    it "asks for setup on a protocol 4 canister half, which records no generations that ran, and keeps its Boot outcome" do
      @canister.protocol_four!
      boot_with_rescued_failure
      st = build.status
      expect(st).to include("canister half: protocol 4, which records no generations that ran: re-run " \
                            "`ruby_wasm_ic_installer setup` to update it")
      expect(st.grep(/\Agenerations that ran/)).to eq([])
      expect(build.prune.last).to start_with("nothing to prune")
    end

    it "decides install --upgrade the same way" do
      installer = build(config: config("verify: []\n"))
      allow(@canister).to receive(:deploy).and_wrap_original do |m|
        m.call
        RubyWasmIcInstaller::Canister.boot_finished(TypeError.new("no data source"))
      end
      expect { installer.install(lockfile(%w[rack 3.1.8]), upgrade: true) }
        .to raise_error(described_class::VerifyFailed) { |e|
          expect(e.lines).to include("boot: failed TypeError: no data source", "upgraded, but 1 failed")
        }
    end
  end

  describe "install --upgrade" do
    it "sends, deploys, then checks the boot and the verify list" do
      c = config("verify: [rack]\n")
      report = build(config: c).install(lockfile(%w[rack 3.1.8]), upgrade: true)
      expect(@canister.deploys).to eq(1)
      expect(report).to include("call icp deploy --mode upgrade", "ok rack")
      expect(report.last).to eq("upgraded: the boot loaded every gem and 1 verify names")
      expect(report).not_to include("upgrade the canister to load it (icp deploy --mode upgrade)")
    end

    it "upgrades even when there is nothing to send, and with no verify list" do
      build.install(lockfile(%w[rack 3.1.8]))
      report = build.install(lockfile(%w[rack 3.1.8]), upgrade: true)
      expect(report).to include("nothing to send: the canister has every locked gem and the setup file already names them")
      expect(report.last).to eq("upgraded: the boot loaded every gem")
    end

    it "fails with the report when a verify name fails" do
      expect { build(config: config("verify: [no_such_lib]\n")).install(lockfile(%w[rack 3.1.8]), upgrade: true) }
        .to raise_error(described_class::VerifyFailed) { |e|
          expect(e.lines).to include(match(/\AFAIL no_such_lib: LoadError/), "upgraded, but 1 failed")
        }
    end

    it "fails when the boot recorded a load failure" do
      @factory.build("bad", "1.0.0", "lib/bad.rb" => "raise LoadError, 'boom'\n")
      installer = build(config: config("verify: []\n"))
      installer.install(lockfile(%w[bad 1.0.0]))
      # The app's own `require` at boot, which the in-memory canister does not run.
      allow(@canister).to receive(:deploy).and_wrap_original do |m|
        m.call
        begin
          require "bad"
        rescue LoadError
          nil
        end
      end
      expect { installer.install(lockfile(%w[bad 1.0.0]), upgrade: true) }
        .to raise_error(described_class::VerifyFailed) { |e| expect(e.lines).to include("load failure: bad-1.0.0: LoadError: boom") }
    end

    it "does not deploy on a dry run" do
      build.install(lockfile(%w[rack 3.1.8]), dry_run: true, upgrade: true)
      expect(@canister.deploys).to eq(0)
    end
  end

  describe "verify" do
    it "requires the config's names on the canister" do
      build.install(lockfile(%w[rack 3.1.8]))
      @canister.upgrade!
      lines = build(config: config("verify: [rack]\n")).verify
      expect(lines).to eq(["ok rack", "verified: 1 require names, no load failures"])
    end

    it "fails, with the report, on a name that does not load" do
      expect { build(config: config("verify: [rack]\n")).verify }
        .to raise_error(described_class::VerifyFailed) { |e| expect(e.lines).to include(match(/\AFAIL rack: LoadError/), "1 failed") }
    end

    it "checks only the load failures when there is no list" do
      expect(build.verify).to eq(["no verify: list in .ruby_wasm_ic_installer.yml; checking the boot's load failures only",
                                  "verified: 0 require names, no load failures"])
    end

    it "asks for setup when the canister half is protocol 1" do
      @canister.protocol_one!
      expect { build.verify }.to raise_error(RubyWasmIcInstaller::Error, /protocol 1: run `ruby_wasm_ic_installer setup`/)
    end
  end

  describe "entry_points" do
    it "finds each gem's front door from its gemspec, leaves out what the target stands in for, and says what it cannot find" do
      found, unresolved = build.entry_points(lockfile(%w[rack 3.1.8], %w[net-http 0.4.0], %w[active_support_like 1.0.0],
                                                      %w[ruby_wasm_ic_minimal 0.1.5], %w[stringio 3.1.2]))
      expect(found).to match_array(%w[rack net/http ruby_wasm_ic_minimal])
      expect(unresolved).to eq(["active_support_like-1.0.0"])
    end

    it "uses a gem's autorequire when it sets one" do
      @factory.build("auto", "1.0.0", "lib/entry.rb" => "")
      path = File.join(@factory.dir, "server", "auto-1.0.0.gem")
      spec = Gem::Package.new(path).spec
      spec.autorequire = "entry"
      allow_any_instance_of(Gem::Package).to receive(:spec).and_return(spec)
      expect(build.entry_points(lockfile(%w[auto 1.0.0])).first).to eq(["entry"])
    end
  end
  describe "Ruby 4.0 and the Module record (0.9.0)" do
    def ext_gem(name, version)
      @factory.build(name, version, { "lib/#{name}.rb" => "", "ext/#{name}/extconf.rb" => "" },
                     extensions: ["ext/#{name}/extconf.rb"])
    end

    before do
      ext_gem("pathname", "0.4.0")
      ext_gem("bigdecimal", "3.1.5")
      @factory.build("haml_like", "1.0.0", "lib/haml_like.rb" => "module HamlLike; end\n",
                     "lib/haml_like/parser.rb" => "  require 'ripper'\n")
    end

    let(:four) { config("build: full\nrelease: 0.18.0\nruby: 4.0\n") }

    it "installs for 4.0 full: pathname is part of Ruby, bigdecimal is 4.0.1, and a require of ripper is reported" do
      report = build(config: four).install(lockfile(%w[rack 3.1.8], %w[pathname 0.4.0], %w[bigdecimal 3.1.5],
                                                    %w[haml_like 1.0.0]))
      expect(report).to include(
        "target: full 0.18.0 ruby 4.0 (build from #{four.path}, release from #{four.path}, ruby from #{four.path})",
        "skip pathname-0.4.0: part of Ruby 4.0.10, so it is not sent",
        "warning: bigdecimal-3.1.5 is locked; full links bigdecimal 4.0.1, which is what will load",
        "unlinked: haml_like-1.0.0's lib/haml_like/parser.rb requires ripper, which full on Ruby 4.0.10 doesn't link: " \
        "it raises LoadError if that file is loaded"
      )
      expect(@factory.fetched).to contain_exactly("rack-3.1.8", "haml_like-1.0.0")
    end

    # The builder's note on the 0.18.0 release: 4.0's cgi.rb is a stub that
    # requires cgi/escape, and Set is core.
    it "sends cgi on 4.0 full without its extension, so its cgi.rb shadows the stub, and skips set" do
      @factory.build("cgi", "0.4.2", { "lib/cgi.rb" => "class CGI; end\n", "lib/cgi/util.rb" => "require 'cgi/escape'\n",
                                       "ext/cgi/escape/extconf.rb" => "" }, extensions: ["ext/cgi/escape/extconf.rb"])
      @factory.build("set", "1.1.1", "lib/set.rb" => "class Set; end\n")
      lock = lockfile(%w[cgi 0.4.2], %w[set 1.1.1])
      report = build(config: four).install(lock)
      expect(report).to include(
        "note: cgi-0.4.2 is sent without its extension: full on Ruby 4.0.10 links cgi/escape but ships only a stub " \
        "of cgi, which the gem's own files shadow",
        "skip set-1.1.1: part of Ruby 4.0.10, so it is not sent",
        match(/\Asend cgi-0.4.2 \(2 files/)
      )
      expect(installed[:gems]).to include("cgi-0.4.2")
      expect(build(config: config("build: full\nrelease: 0.18.0\nruby: 3.3\n")).install(lock, dry_run: true))
        .to include("skip cgi-0.4.2: linked into the full module, so it is not sent")
      expect { build(config: config("build: minimal\nrelease: 0.18.0\nruby: 4.0\n")).install(lockfile(%w[cgi 0.4.2])) }
        .to raise_error(RubyWasmIcInstaller::GemFiles::Refused, /cgi-0.4.2 has a C extension/)
    end

    it "doesn't report ripper on 3.3 full, which links it, nor refuse it under --strict on 4.0" do
      lock = lockfile(%w[haml_like 1.0.0])
      expect(build(config: config("build: full\nrelease: 0.18.0\nruby: 3.3\n")).install(lock).grep(/unlinked/)).to eq([])
      expect(build(config: four, flags: { strict: true }).install(lock).grep(/\Aunlinked/).size).to eq(1)
    end

    it "refuses ruby 4.0 for a Release before 0.18.0" do
      c = config("build: full\nrelease: 0.17.2\nruby: 4.0\n")
      expect { build(config: c).install(lockfile(%w[rack 3.1.8])) }
        .to raise_error(RubyWasmIcInstaller::Error, /ruby 4.0, but Release 0.17.2 publishes Ruby 3.3 only/)
    end

    describe "the packed module's record" do
      def packed(**record)
        FileUtils.mkdir_p(File.join(@dir, "deploy"))
        File.binwrite(File.join(@dir, "deploy/backend.wasm"), WasmFixture.module_with_record(**record))
      end

      it "is the target, and its names and versions win over the tables, with drift lines" do
        packed
        c = config("build: full\npacked_module: deploy/backend.wasm\n")
        ext_gem("json", "2.10.2")
        report = build(config: c).install(lockfile(%w[rack 3.1.8], %w[json 2.9.1], %w[pathname 0.4.0]))
        from = "the module's record (#{File.join(@dir, 'deploy/backend.wasm')})"
        expect(report).to include("target: full 0.18.0 ruby 4.0 (build from #{from}, release from #{from}, ruby from #{from})",
                                  "warning: json-2.9.1 is locked; full links json 2.10.2, which is what will load",
                                  "skip pathname-0.4.0: part of Ruby 4.0.1, so it is not sent",
                                  match(/\Adrift: this Installer's table has bigdecimal, .*which the module's record does not link/))
      end

      it "must agree with what is declared" do
        packed
        c = config("build: full\nrelease: 0.18.0\nruby: 3.3\npacked_module: deploy/backend.wasm\n")
        expect { build(config: c).install(lockfile(%w[rack 3.1.8])) }
          .to raise_error(RubyWasmIcInstaller::Error, /#{c.path} says ruby 3.3, and the module's record .* says 4.0: pack again/)
        expect { build(config: c, flags: { build: "minimal" }).status }
          .to raise_error(RubyWasmIcInstaller::Error, /--build says build minimal, and the module's record/)
      end

      it "is ignored before pack writes a module, and for a file that isn't one" do
        c = config("build: full\nrelease: 0.17.2\npacked_module: deploy/backend.wasm\n")
        expect(build(config: c).status).to include(match(/\Atarget: full 0.17.2 \(/))
        FileUtils.mkdir_p(File.join(@dir, "deploy"))
        File.write(File.join(@dir, "deploy/backend.wasm"), "not yet")
        expect(build(config: c).status).to include(match(/\Atarget: full 0.17.2 \(/))
      end
    end

    it "reads the canister's own record: its Ruby, and its facts when it runs the target" do
      @canister.build = "full"
      @canister.release = "0.17.2"
      @canister.record = File.read(File.expand_path("fixtures/rbicp-build-full-0.17.2.json", __dir__))
      status = build(config: config("build: full\nrelease: 0.17.2\n")).status
      expect(status).to include("canister: protocol 7, build full, release 0.17.2, ruby 3.3.14",
                                match(/\Atarget: full 0.17.2 ruby 3.3 \(.*ruby from the canister's record\)/))
      expect(status.grep(/drift/)).to eq([])
      @canister.record = "{"
      expect(build(config: config("build: full\nrelease: 0.17.2\n")).status).to include(match(/\Atarget: full 0.17.2 \(/))
    end
  end
end

# The quickstart's gems-first ordering (ADR-0004): a new setup file takes
# effect at the next upgrade, whatever module that upgrade brings.
RSpec.describe "gems first, then a new module" do
  it "loads the gems sent under the old Release when the upgrade brings a new Build and Release" do
    Dir.mktmpdir do |dir|
      factory = GemFactory.new(File.join(dir, "gems"))
      factory.build("rack", "3.1.8", "lib/rack.rb" => "module Rack; end\n")
      canister = InMemoryCanister.new(File.join(dir, "data").tap { Dir.mkdir(_1) })
      canister.build = "minimal"
      canister.release = "0.13.0"
      installer = RubyWasmIcInstaller::Installer.new(
        runner: canister, gem_files: RubyWasmIcInstaller::GemFiles.new(cache: File.join(dir, "cache"), fetcher: factory.fetcher)
      )
      lock = RubyWasmIcInstaller::Lockfile.new("GEM\n  remote: https://rubygems.org/\n  specs:\n    rack (3.1.8)\n\n" \
                                               "PLATFORMS\n  ruby\n\nDEPENDENCIES\n  rack\n")
      installer.install(lock)
      canister.build = "full" # the new module
      canister.release = "0.14.0"
      canister.upgrade!
      expect(require("rack")).to be(true)
      expect(installer.status).to include("canister: protocol 7, build full, release 0.14.0")
    end
  end

end
