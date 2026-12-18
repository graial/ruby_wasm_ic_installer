# frozen_string_literal: true

require "json"

# The Module record (0.9.0): read from a module's rbicp:build section, or
# from the JSON icp-cli prints for a deployed canister.
RSpec.describe RubyWasmIcInstaller::Record do
  around do |ex|
    Dir.mktmpdir do |dir|
      @dir = dir
      ex.run
    end
  end

  def wasm(bytes)
    path = File.join(@dir, "m.wasm")
    File.binwrite(path, bytes)
    path
  end

  # Copied from the published ruby-3.3-wasm32-unknown-icp-full-0.17.2.wasm.
  let(:published) { File.read(File.expand_path("fixtures/rbicp-build-full-0.17.2.json", __dir__)) }

  it "reads the published 0.17.2 full record, which agrees with this Installer's 0.17.2 row" do
    r = described_class.parse(published, source: "0.17.2")
    expect([r.build, r.release, r.ruby, r.series]).to eq(["full", "0.17.2", "3.3.14", "3.3"])
    expect(r.linked).to eq(RubyWasmIcInstaller::Rules::FULL_3_3)
    expect(r.versions).to eq(RubyWasmIcInstaller::Rules::FULL_3_3_14)
    expect(r.part_of_ruby).to eq(RubyWasmIcInstaller::Rules::PART_OF_RUBY["3.3"])
    expect(r.to_s).to eq("full 0.17.2 ruby 3.3.14")
  end

  it "finds the section among others in a module, and nil in a module without one" do
    r = described_class.from_wasm(wasm(WasmFixture.module_with_record))
    expect([r.to_s, r.linked, r.versions, r.part_of_ruby]).to eq(
      ["full 0.18.0 ruby 4.0.1", %w[json/ext/parser monitor openssl], { "json" => "2.10.2", "openssl" => "4.1.0" },
       %w[monitor]]
    )
    expect(described_class.from_wasm(wasm(WasmFixture.module_with(["name", "x"])))).to be_nil
  end

  it "takes a dry run's 0.0.0 as no Release" do
    expect(described_class.parse(WasmFixture.record(release: "0.0.0"), source: "x").release).to be_nil
  end

  it "refuses a file that isn't a module, a format it doesn't know, and a record it can't read" do
    expect { described_class.from_wasm(wasm("not wasm")) }.to raise_error(RubyWasmIcInstaller::Error, /not a WebAssembly module/)
    expect { described_class.parse(WasmFixture.record(format: 2), source: "x") }
      .to raise_error(RubyWasmIcInstaller::Error, /x: the rbicp:build record is format 2, and this Installer reads format 1/)
    expect { described_class.parse("[]", source: "x") }.to raise_error(RubyWasmIcInstaller::Error, /not a JSON object/)
    expect { described_class.parse("{", source: "x") }.to raise_error(RubyWasmIcInstaller::Error, /can't be read/)
    truncated = WasmFixture.module_with_record.byteslice(0, 20)
    expect { described_class.from_wasm(wasm(truncated)) }.to raise_error(RubyWasmIcInstaller::Error, /past its end/)
  end
end
