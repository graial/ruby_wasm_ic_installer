# frozen_string_literal: true

require "stringio"

# The check `pack` makes before packing (0.8.1, ADR 0005): every Declared
# Method needs a top-level method in the packed code.
RSpec.describe RubyWasmIcInstaller::DeclaredMethods do
  # What the 0.17.0 packer's --did writes for an http_gateway, two methods
  # and a Callee (checked against packer-0.17.0's output, 17 December 2026).
  let(:did) do
    <<~DID
    type HeaderField = record { 0 : text; 1 : text };
    type HttpRequest = record { method : text; url : text; headers : vec HeaderField; body : blob; certificate_version : opt nat16 };
    type HttpResponse = record { status_code : nat16; headers : vec HeaderField; body : blob; upgrade : opt bool };

    service : {
      "http_request" : (HttpRequest) -> (HttpResponse) query;
      "http_request_update" : (HttpUpdateRequest) -> (HttpResponse);
      "greet" : (text) -> (text);
      "type" : () -> (text) query;
    }
    DID
  end

  around do |ex|
    Dir.mktmpdir do |dir|
      @app = dir
      ex.run
    end
  end

  def write(rel, text)
    path = File.join(@app, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def check(at_boot: [])
    io = StringIO.new
    described_class.new(@app, did, defined_at_boot: at_boot).check!(io)
    io.string
  end

  it "reads the service's method names from the packer's .did, and nothing from its types" do
    expect(described_class.declared(did)).to eq(%w[http_request http_request_update greet type])
    expect(described_class.declared("service : {}\n")).to eq([])
    expect(described_class.declared("")).to eq([])
  end

  it "passes when app.rb and the vendored files define each one at the top level" do
    write("app.rb", "require 'x'\ndef greet(name) = \"hi \#{name}\"\ndef type; 'a'; end\n")
    write("vendor/server/gateway.rb", "def http_request(req)\nend\n\ndefine_method(:http_request_update) { |r| r }\n")
    expect(check).to eq("")
  end

  it "refuses in the Base Module's words, naming every missing method, and says how to fix it" do
    write("app.rb", "def greet(n) = n\n")
    expect { check }.to raise_error(described_class::Missing) { |e|
      lines = e.message.lines
      expect(lines.first(3)).to eq([
        "ic-interface.rb declares http_request, and app.rb defines no top-level method http_request\n",
        "ic-interface.rb declares http_request_update, and app.rb defines no top-level method http_request_update\n",
        "ic-interface.rb declares type, and app.rb defines no top-level method type\n"
      ])
      expect(lines.size).to eq(4)
      expect(lines.last).to start_with("nothing was packed: the Base Module would trap installing this module (3 Declared Method(s)")
      expect(lines.last).to include("`def http_request(...)` at the start of a line", "defined_at_boot: in .ruby_wasm_ic_installer.yml")
    }
  end

  it "doesn't take an indented def, a def self., or ic-interface.rb itself for a top-level method" do
    write("app.rb", "class Greeter\n  def greet(n) = n\nend\ndef self.type = 'a'\n")
    write("ic-interface.rb", "def http_request = nil\n")
    write("vendor/x.rb", "def http_request_update = nil\n")
    expect { check }.to raise_error(described_class::Missing) { |e|
      expect(e.message.scan(/^ic-interface.rb declares (\w+),/).flatten).to eq(%w[http_request greet type])
    }
  end

  it "takes defined_at_boot: as defined, and notes an entry it doesn't need" do
    write("app.rb", "def http_request = 1\ndef http_request_update = 1\ndef greet = 1\n%w[type].each { |n| Object.send(:define_method, n) { n } }\n")
    expect { check }.to raise_error(described_class::Missing, /declares type,/)
    expect(check(at_boot: ["type"])).to eq("")
    expect(check(at_boot: %w[type greet gone])).to eq(<<~OUT)
      note: defined_at_boot: lists greet, but pack found its top-level def: remove it, so the check covers it again
      note: defined_at_boot: lists gone, but ic-interface.rb doesn't declare it: remove it, so the check covers it again
    OUT
  end
end
