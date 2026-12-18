# frozen_string_literal: true

# The smallest WebAssembly modules a Module record can be read from: the
# header, then the custom sections given, each [name, body].
module WasmFixture
  module_function

  def module_with(*sections)
    "\0asm\x01\0\0\0".b + sections.map { |name, body| section(name, body) }.join
  end

  def section(name, body)
    payload = leb(name.bytesize) + name.b + body.b
    "\0".b + leb(payload.bytesize) + payload
  end

  def leb(n)
    out = +"".b
    loop do
      byte = n & 0x7f
      n >>= 7
      out << (n.zero? ? byte : byte | 0x80)
      return out if n.zero?
    end
  end

  # A record as the builder writes it, format 1.
  def record(build: "full", release: "0.18.0", ruby: "4.0.1", linked: nil, format: 1)
    linked ||= [{ "require" => "json/ext/parser", "gem" => "json", "version" => "2.10.2" },
                { "require" => "monitor", "gem" => nil },
                { "require" => "openssl", "gem" => "openssl", "version" => "4.1.0" }]
    JSON.generate("format" => format, "build" => build, "release" => release, "ruby" => ruby, "linked" => linked,
                  "encodings" => %w[UTF-8])
  end

  def module_with_record(**kw) = module_with(["name", "x"], ["icp:public rbicp:build", record(**kw)])
end
