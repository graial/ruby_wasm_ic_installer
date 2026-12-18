# frozen_string_literal: true

require "json"

module RubyWasmIcInstaller
  # The Module record: what a Base Module from Release 0.15.0 on says about
  # itself, readable without booting it. One UTF-8 JSON object, `format` 1,
  # in the module's public `rbicp:build` custom section, which the packer
  # copies into every module it packs and icp-cli serves from a deployed
  # canister (`icp canister metadata <canister> rbicp:build`). Where the
  # Installer can read one, its facts win over this gem's tables (Rules).
  class Record
    # The whole name of the custom section, with icp-cli's visibility prefix.
    SECTION = "icp:public rbicp:build".b.freeze
    METADATA = "rbicp:build"
    FORMAT = 1
    WASM_MAGIC = "\0asm".b.freeze

    attr_reader :build, :release, :ruby, :linked, :versions, :part_of_ruby, :source

    def initialize(build:, release:, ruby:, linked:, versions:, part_of_ruby:, source:)
      @build = build
      @release = release
      @ruby = ruby
      @linked = linked
      @versions = versions
      @part_of_ruby = part_of_ruby
      @source = source
    end

    # The record of a module file, or nil when it has none (a module before
    # 0.15.0). An Error when the file isn't a module or the record can't be read.
    def self.from_wasm(path)
      bytes = File.binread(path)
      raise Error, "#{path} is not a WebAssembly module" unless bytes.start_with?(WASM_MAGIC)

      text = section(bytes, SECTION)
      text && parse(text, source: path)
    end

    # The bytes of the custom section `name`, or nil.
    def self.section(bytes, name)
      pos = 8
      while pos < bytes.bytesize
        id = bytes.getbyte(pos)
        size, pos = uleb(bytes, pos + 1)
        body_end = pos + size
        raise Error, "the module's sections run past its end" if body_end > bytes.bytesize

        if id.zero?
          len, at = uleb(bytes, pos)
          return bytes.byteslice(at + len, body_end - at - len) if bytes.byteslice(at, len) == name
        end
        pos = body_end
      end
      nil
    end

    def self.uleb(bytes, pos)
      value = 0
      shift = 0
      loop do
        byte = bytes.getbyte(pos) or raise Error, "the module ends inside a section header"
        pos += 1
        value |= (byte & 0x7f) << shift
        shift += 7
        return [value, pos] if byte < 0x80
      end
    end

    # A record from its JSON. Refuses a format other than 1, as the builder asks.
    def self.parse(text, source:)
      data = JSON.parse(text.dup.force_encoding(Encoding::UTF_8))
      raise Error, "#{source}: the rbicp:build record is not a JSON object" unless data.is_a?(Hash)
      unless data["format"] == FORMAT
        raise Error, "#{source}: the rbicp:build record is format #{data['format'].inspect}, and this Installer " \
                     "reads format #{FORMAT}: update ruby_wasm_ic_installer"
      end

      linked = Array(data["linked"])
      new(build: data["build"], release: Rules.release?(data["release"]) ? data["release"] : nil, ruby: data["ruby"],
          linked: linked.map { _1.fetch("require") }.freeze,
          versions: linked.select { _1["gem"] && _1["version"] }.to_h { [_1["gem"], _1["version"]] }.freeze,
          part_of_ruby: linked.reject { _1["gem"] }.map { _1.fetch("require").split("/").first }.uniq.freeze,
          source: source)
    rescue JSON::ParserError, KeyError, TypeError, NoMethodError => e
      raise Error, "#{source}: the rbicp:build record can't be read (#{e.class}: #{e.message.lines.first&.strip})"
    end

    # The Ruby series, "3.3" or "4.0".
    def series = ruby.to_s[/\A\d+\.\d+/]

    def to_s = [build, release, ("ruby #{ruby}" if ruby)].compact.join(" ")
  end
end
