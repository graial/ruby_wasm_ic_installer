# frozen_string_literal: true

# The Installer's mirror of the builder's tables (the builder's reply on the
# linked list by Release, 25 November 2026).
RSpec.describe RubyWasmIcInstaller::Rules do
  r = described_class

  def target(build, release = nil) = RubyWasmIcInstaller::Target.new(build: build, release: release)

  it "mirrors the 26 require names full links, and none for minimal" do
    expect(r.linked(target("full")).size).to eq(26)
    expect(r.linked(target("full"))).to include("json/ext/parser", "date_core", "digest/sha2", "stringio", "zlib")
    expect(r.linked(target("minimal"))).to eq([])
  end

  it "maps require names to gem names: the first segment, and date_core to date" do
    expect(r.linked_gems(%w[json/ext/generator json/ext/parser date_core digest digest/sha2 cgi/escape ripper]))
      .to eq(%w[json date digest cgi ripper])
  end

  it "knows the version full links of each linked gem, and which linked names are part of Ruby, not gems" do
    on = target("full", "0.13.0")
    expect(r.linked_versions(on, "json")).to eq(["2.7.1"])
    expect(r.linked_versions(on, "zlib")).to eq(["3.1.1"])
    expect(r.linked_versions(on, "cgi")).to eq(["0.4.1"])
    expect(r::LINKED_VERSIONS.values.map { _1["full"].size }).to eq([14, 14])
    expect(r.linked_versions(on, "monitor")).to eq([])
    expect(r.part_of_ruby?("monitor")).to be(true)
    expect(r.part_of_ruby?("zlib")).to be(false)
    r::LINKED.each do |ruby, builds|
      unmapped = r.linked_gems(builds["full"]) - r::LINKED_VERSIONS[ruby]["full"].keys
      expect(unmapped.all? { r.part_of_ruby?(_1) }).to be(true)
    end
  end

  # The builder's note on 0.17.2, 17 December 2026: Ruby 3.3.14 on both
  # Builds, four of full's 14 versions moved, the 26 names unchanged.
  it "knows which Ruby each Known Release carries: 3.3.3 to 0.17.1, 3.3.14 on 0.17.2" do
    expect(%w[0.13.0 0.16.0 0.17.0 0.17.1].map { r.ruby_of(_1) }.uniq).to eq(["3.3.3"])
    expect(r.ruby_of("0.17.2")).to eq("3.3.14")
    expect([nil, "0.0.0", "0.18.0"].map { r.ruby_of(_1) }).to eq([nil, nil, nil])
    expect(r::LINKED.keys).to eq(r::RUBY_OF_RELEASE.map(&:last))
    expect(r::LINKED_VERSIONS.keys).to eq(r::LINKED.keys)
  end

  it "mirrors 0.17.2's full: the same 26 names, cgi, json, openssl and zlib moved, the other ten not" do
    old = target("full", "0.17.1")
    new = target("full", "0.17.2")
    expect(r.linked(new)).to eq(r.linked(old))
    moved = { "cgi" => "0.4.2", "json" => "2.7.2", "openssl" => "3.2.4", "zlib" => "3.1.2" }
    moved.each { |gem, v| expect(r.linked_versions(new, gem)).to eq([v]) }
    (r::LINKED_VERSIONS["3.3.14"]["full"].keys - moved.keys).each do |gem|
      expect(r.linked_versions(new, gem)).to eq(r.linked_versions(old, gem))
    end
  end

  it "takes every known Ruby's versions when the Release doesn't say its Ruby" do
    expect(r.linked_versions(target("full"), "json")).to eq(%w[2.7.1 2.7.2])
    expect(r.linked_versions(target("full", "0.18.0"), "date")).to eq(["3.3.4"])
    expect(r.linked(target("full")).size).to eq(26)
  end

  it "treats 0.0.0, a CI dry run's module, as no Release" do
    expect(r.release?("0.0.0")).to be(false)
    expect(r.release?(nil)).to be(false)
    expect(r.release?("0.13.0")).to be(true)
  end
end
