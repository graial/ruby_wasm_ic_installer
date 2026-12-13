# frozen_string_literal: true

require "digest"

# Checked on arrival (0.8.0, protocol 7, ADR 0004): the off-chain half sends
# each file's sha256 beside its bytes; on a module with IC.sha256 (builder
# 0.17.0 on) the canister half refuses a call holding a file whose bytes hash
# to something else, keeps each complete unit's sums, and `installed` reports
# the units' digests.
RSpec.describe "files checked on arrival" do
  k = RubyWasmIcInstaller::Canister
  sha = ->(s) { Digest::SHA256.digest(s) }

  describe "the canister half" do
    around do |ex|
      Dir.mktmpdir do |dir|
        @data = File.join(dir, "data")
        Dir.mkdir(@data)
        k.data_dir = @data
        k.boot!
        ex.run
      end
    end

    def put(*files) = install_put(files.map { |p, b, s| { path: p, body: b, sha256: s } })
    def commit(*units) = install_commit({ gems: units, setup: nil })
    def sums(unit) = File.read(File.join(@data, "sums", "#{unit}.sha256"))

    it "writes files whose bytes match, keeps the unit's sums sorted by path, and reports its digest" do
      files = { "lib/z.rb" => "z\n", "lib/a.rb" => "a\n" }
      reply = put(*files.map { |rel, body| ["a-1/#{rel}", body, sha.(body)] })
      expect(reply).to eq("wrote 2 files, 4 bytes; every sha256 checked")
      commit("a-1")
      expect(sums("a-1")).to eq("#{Digest::SHA256.hexdigest("a\n")}  lib/a.rb\n#{Digest::SHA256.hexdigest("z\n")}  lib/z.rb\n")
      expect(installed).to include(verifies: true, digests: ["a-1 #{RubyWasmIcInstaller::Plan.digest(files)}"])
      expect(Dir.exist?(File.join(@data, "sums", ".partial"))).to be(true)
      expect(Dir.children(File.join(@data, "sums", ".partial"))).to eq([])
    end

    it "refuses a call holding a file whose bytes don't match, naming both sums" do
      expect { put(["a-1/lib/a.rb", "a\n", sha.("a\n")], ["a-1/lib/b.rb", "tampered", sha.("b\n")]) }
        .to raise_error(IC::Refusal, /a-1\/lib\/b.rb: its bytes hash to sha256 #{Digest::SHA256.hexdigest('tampered')}, not the #{Digest::SHA256.hexdigest("b\n")}/)
      expect(File.exist?(File.join(@data, "gems", ".partial", "a-1", "lib", "a.rb"))).to be(false)
    end

    it "refuses a sha256 that isn't 32 bytes" do
      expect { put(["a-1/lib/a.rb", "a\n", "short"]) }.to raise_error(IC::Refusal, /a sha256 is 32 bytes, not 5/)
    end

    it "keeps no sums for a unit any of whose files arrived unchecked" do
      expect(put(["a-1/lib/a.rb", "a\n", sha.("a\n")], ["a-1/lib/b.rb", "b\n", nil])).to end_with("; 1 sha256 checked")
      commit("a-1")
      expect(File.exist?(File.join(@data, "sums", "a-1.sha256"))).to be(false)
      expect(installed[:digests]).to eq([])
    end

    it "takes the last of a path sent twice, across calls" do
      put(["a-1/lib/a.rb", "old", sha.("old")])
      put(["a-1/lib/a.rb", "new", sha.("new")])
      commit("a-1")
      expect(sums("a-1")).to eq("#{Digest::SHA256.hexdigest('new')}  lib/a.rb\n")
    end

    it "keeps an Installed Application's sums, and drops sums with what install_remove removes" do
      put(["application/3f9a1c0e2b7d/app.rb", "run\n", sha.("run\n")], ["b-1/lib/b.rb", "b", sha.("b")])
      commit("application/3f9a1c0e2b7d")
      expect(installed[:digests]).to eq(["application/3f9a1c0e2b7d #{RubyWasmIcInstaller::Plan.digest('app.rb' => "run\n")}"])
      expect(File.exist?(File.join(@data, "sums", ".partial", "b-1.sha256"))).to be(true)
      install_remove("b-1")
      expect(File.exist?(File.join(@data, "sums", ".partial", "b-1.sha256"))).to be(false)
      install_remove("application/3f9a1c0e2b7d")
      expect(File.exist?(File.join(@data, "sums", "application", "3f9a1c0e2b7d.sha256"))).to be(false)
    end

    it "records no sums for a path that can't sit on a line" do
      put(["a-1/lib/a\nb.rb", "x", sha.("x")])
      commit("a-1")
      expect(installed[:digests]).to eq([])
      expect(RubyWasmIcInstaller::Plan.digest("lib/a\nb.rb" => "x")).to be_nil
    end

    it "on a module without IC.sha256, writes what arrives unchecked and says it doesn't verify" do
      IC.hashes!(false)
      expect(put(["a-1/lib/a.rb", "a\n", "\x00".b * 32])).to eq("wrote 1 files, 2 bytes")
      commit("a-1")
      expect(installed).to include(verifies: false, digests: [])
    end
  end

  describe "the off-chain half" do
    def lockfile(*gems)
      specs = gems.map { |n, v| "    #{n} (#{v})" }.join("\n")
      RubyWasmIcInstaller::Lockfile.new("GEM\n  remote: https://rubygems.org/\n  specs:\n#{specs}\n\nPLATFORMS\n  ruby\n\n" \
                                        "DEPENDENCIES\n  rack\n")
    end

    around do |ex|
      Dir.mktmpdir do |dir|
        factory = GemFactory.new(File.join(dir, "gems"))
        factory.build("rack", "3.1.8", "lib/rack.rb" => "module Rack; end\n", "lib/rack/utils.rb" => "module Rack::Utils; end\n")
        @canister = InMemoryCanister.new(File.join(dir, "data").tap { Dir.mkdir(_1) })
        @installer = RubyWasmIcInstaller::Installer.new(
          runner: @canister, gem_files: RubyWasmIcInstaller::GemFiles.new(cache: File.join(dir, "cache"), fetcher: factory.fetcher)
        )
        ex.run
      end
    end

    let(:lock) { lockfile(%w[rack 3.1.8]) }

    def puts_sent = @canister.calls.select { _1.first == "install_put" }

    it "sends each file's sha256, which the canister checks, and status counts the digests" do
      report = @installer.install(lock)
      expect(report).to include("check: each file goes with its sha256, and the canister refuses one whose bytes don't match",
                                match(/\A  wrote 2 files, \d+ bytes; every sha256 checked\z/))
      expect(@installer.status).to include("checked on arrival: yes (IC.sha256); 1 of 1 installed versions have digests")
    end

    it "notes an installed version whose digest differs from what the lock would send, and keeps it" do
      @installer.install(lock)
      File.write(File.join(@canister.dir, "sums", "rack-3.1.8.sha256"), "#{'0' * 64}  lib/rack.rb\n")
      report = @installer.install(lock)
      expect(report).to include(match(/\Anote: rack-3\.1\.8 on the canister \(\h{12}\) differs from what this lock would send \(\h{12}\)/))
      expect(report.last).to start_with("nothing to send")
    end

    it "sends unchecked, and says so, on a module without IC.sha256" do
      IC.hashes!(false)
      report = @installer.install(lock)
      expect(report).to include(start_with("note: this module has no IC.sha256 (ruby_wasm_builder 0.17.0 or later)"))
      expect(@installer.status).to include("checked on arrival: no, this module has no IC.sha256 (ruby_wasm_builder 0.17.0 or later)")
    end

    it "sends no sha256 to a protocol-6 canister half, and asks for setup" do
      @canister.protocol_six!
      report = @installer.install(lock)
      expect(report).to include("canister half: protocol 6, which doesn't check files on arrival: re-run " \
                                "`ruby_wasm_ic_installer setup` to update it")
      expect(report.grep(/\Acheck:|sha256/)).to eq([])
      expect(@installer.status.grep(/checked on arrival/)).to eq([])
    end
  end
end
