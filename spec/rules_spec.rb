# frozen_string_literal: true

# The Installer's mirror of the builder's tables (the builder's reply on the
# linked list by Release, 25 November 2026).
RSpec.describe RubyWasmIcInstaller::Rules do
  r = described_class

  def target(build, release = nil, ruby: nil, record: nil)
    RubyWasmIcInstaller::Target.new(build: build, release: release, ruby: ruby, record: record)
  end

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
    expect(r::ROWS.first(2).map { _1.versions["full"].size }).to eq([14, 14])
    expect(r.linked_versions(on, "monitor")).to eq([])
    expect(r.part_of_ruby?(on, "monitor")).to be(true)
    expect(r.part_of_ruby?(on, "zlib")).to be(false)
    r::ROWS.first(2).each do |row|
      unmapped = r.linked_gems(row.linked["full"]) - row.versions["full"].keys
      expect(unmapped.all? { r.part_of_ruby?(on, _1) }).to be(true)
    end
  end

  # The builder's note on 0.17.2, 17 December 2026: Ruby 3.3.14 on both
  # Builds, four of full's 14 versions moved, the 26 names unchanged.
  it "knows which Ruby each Known Release carries: 3.3.3 to 0.17.1, 3.3.14 on 0.17.2" do
    expect(%w[0.13.0 0.16.0 0.17.0 0.17.1].map { r.ruby_of(_1) }.uniq).to eq(["3.3.3"])
    expect(r.ruby_of("0.17.2")).to eq("3.3.14")
    expect([nil, "0.0.0", "0.18.0", "0.18.1"].map { r.ruby_of(_1) }).to eq([nil, nil, nil, nil])
  end

  it "mirrors 0.17.2's full: the same 26 names, cgi, json, openssl and zlib moved, the other ten not" do
    old = target("full", "0.17.1")
    new = target("full", "0.17.2")
    expect(r.linked(new)).to eq(r.linked(old))
    moved = { "cgi" => "0.4.2", "json" => "2.7.2", "openssl" => "3.2.4", "zlib" => "3.1.2" }
    moved.each { |gem, v| expect(r.linked_versions(new, gem)).to eq([v]) }
    (r::FULL_3_3_14.keys - moved.keys).each do |gem|
      expect(r.linked_versions(new, gem)).to eq(r.linked_versions(old, gem))
    end
  end

  it "takes every known Ruby's versions when the Release doesn't say its Ruby" do
    expect(r.linked_versions(target("full"), "json")).to eq(%w[2.7.1 2.7.2 2.18.3])
    expect(r.linked_versions(target("full", "0.18.1"), "date")).to eq(%w[3.3.4 3.5.1])
    expect(r.linked(target("full")).size).to eq(26)
  end

  # The fork's note of 17 December 2026 (its ADR-0078), and the builder's of
  # 18 December, for 0.18.0.
  describe "0.18.0, which publishes Ruby 3.3 and 4.0" do
    it "publishes both series, and neither before it" do
      expect(r.series_of("0.18.0")).to eq(%w[3.3 4.0])
      expect(r.series_of("0.17.2")).to eq(%w[3.3])
      expect(r.series_of("0.18.1")).to eq([])
      expect(r::SERIES).to eq(%w[3.3 4.0])
    end

    it "keeps 3.3 full's 26 names and 0.17.2's Ruby 3.3.14 gems, with openssl 4.1.0" do
      on = target("full", "0.18.0", ruby: "3.3")
      expect(r.linked(on)).to eq(r::FULL_3_3)
      expect(r.linked_versions(on, "openssl")).to eq(["4.1.0"])
      expect(r.linked_versions(on, "json")).to eq(["2.7.2"])
      expect(r.ruby_label(on)).to eq("3.3.14")
    end

    it "links 23 names on 4.0.10 full: no nkf, no ripper, no pathname; the builder's gem versions" do
      on = target("full", "0.18.0", ruby: "4.0")
      expect(r.linked(on)).to eq(%w[bigdecimal cgi/escape continuation coverage date_core digest digest/bubblebabble
                                    digest/md5 digest/rmd160 digest/sha1 digest/sha2 etc fcntl json/ext/generator
                                    json/ext/parser monitor objspace openssl psych rbconfig/sizeof stringio strscan zlib])
      expect(r.linked_versions(on, "bigdecimal")).to eq(["4.0.1"])
      expect(r.linked_versions(on, "openssl")).to eq(["4.1.0"])
      expect(r.linked_versions(on, "json")).to eq(["2.18.3"])
      expect(r.linked_versions(on, "cgi")).to eq([])
      expect(r.part_of_ruby?(on, "cgi")).to be(true) # cgi/escape has no gem on 4.0
      expect(r.part_of_ruby?(on, "pathname")).to be(true)
      expect(r.part_of_ruby?(on, "ripper")).to be(false)
      expect(r.core(on)).to eq(%w[pathname set])
      expect(r.partly_linked(on)).to eq("cgi" => ["cgi/escape"])
      expect(r.partly_linked(target("minimal", "0.18.0", ruby: "4.0"))).to eq({})
      expect(r.partly_linked(target("full", "0.18.0", ruby: "3.3"))).to eq({})
      expect(r.partly_linked(target("full", "0.18.0"))).to eq({})
      expect(r.ruby_label(on)).to eq("4.0.10")
    end

    it "takes both Rubies when 0.18.0's Ruby isn't declared" do
      on = target("full", "0.18.0")
      expect(r.linked(on).size).to eq(26)
      expect(r.linked_versions(on, "bigdecimal")).to eq(%w[3.1.5 4.0.1])
      expect(r.series(on)).to be_nil
      expect(r.core(on)).to eq([])
      expect(r.ruby_label(on)).to eq("3.3 or 4.0")
    end

    it "refuses Prism on 4.0 too, which has Prism 1.8.2 built in" do
      expect(r.refused(target("full", "0.18.0", ruby: "4.0"), [%w[prism 1.5.0]]))
        .to eq(["prism-1.5.0: Ruby 4.0 has Prism 1.8.2 built in, which `require \"prism\"` loads; the locked version cannot " \
                "replace it: remove prism from the lock, or leave it out of what you install"])
      expect(r.refused(target("full"), [%w[prism 1.5.0]]).first).to start_with(
        "prism-1.5.0: Ruby 3.3 has Prism 0.19.0 built in, Ruby 4.0 has Prism 1.8.2 built in, which"
      )
    end
  end

  describe "with a Module record" do
    let(:record) do
      RubyWasmIcInstaller::Record.new(build: "full", release: "0.18.0", ruby: "4.0.1", linked: %w[json/ext/parser monitor],
                                      versions: { "json" => "2.10.2" }, part_of_ruby: %w[monitor], source: "x.wasm")
    end

    it "takes the record's names, versions and Ruby over every row" do
      on = target("full", "0.18.0", ruby: "4.0", record: record)
      expect(r.linked(on)).to eq(%w[json/ext/parser monitor])
      expect(r.linked_versions(on, "json")).to eq(["2.10.2"])
      expect(r.linked_versions(on, "openssl")).to eq([])
      expect(r.part_of_ruby?(on, "monitor")).to be(true)
      expect(r.part_of_ruby?(on, "pathname")).to be(true)
      expect(r.ruby_label(on)).to eq("4.0.1")
      expect(r.mirrored(on).size).to eq(23)
    end
  end

  it "treats 0.0.0, a CI dry run's module, as no Release" do
    expect(r.release?("0.0.0")).to be(false)
    expect(r.release?(nil)).to be(false)
    expect(r.release?("0.13.0")).to be(true)
  end
end
