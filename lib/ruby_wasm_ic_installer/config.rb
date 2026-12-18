# frozen_string_literal: true

require "yaml"

module RubyWasmIcInstaller
  # The developer's declaration of what the canister is meant to run, read
  # from `.ruby_wasm_ic_installer.yml` in the icp project (or --config):
  #
  #   build: full          # minimal | full
  #   release: 0.13.0      # the ruby_wasm_builder Release
  #   ruby: "4.0"          # the Ruby series of its Base Module: 3.3 (the default) | 4.0 (from 0.18.0)
  #   verify: [roda]       # require names `verify` checks on the canister
  #   strict: true         # refuse, not warn, on a linked version or an assumed target
  #   application: rails   # the Installed Application: one folder, sent whole
  #   ignore: [test/**]    # tracked there but not sent (git pathspec globs, relative to it)
  #   keep: 3              # prune keeps what the last 3 generations that ran name
  #   exclude:             # Excluded Gems: neither sent nor refused, with a reason
  #     nokogiri: HTML parsing isn't used on the canister
  #   exclude: excluded_gems.yml   # or a file beside this one: each top-level key a
  #                                # gem, its `why:` the reason, other keys ignored
  #
  # The Boot Manifest: what the canister sets up at every boot, before its
  # server starts. `pack` compiles it into the Application (boot_manifest.rb).
  #   env:                 # plain values, public to anyone who can read the module
  #     STORAGE_DIR: /data/storage
  #   secrets:             # names and kinds, never values
  #     SECRET_KEY_BASE: { drawn: hex64 }   # a Drawn Secret
  #     RAILS_MASTER_KEY: provided          # a Provided Secret: `secrets set`
  #   stand_ins: lib/stand_ins              # relative to application:
  #   server:              # the Server settings, passed to the server unread
  #     rackup: config.ru
  #   data:                # Data paths: the app's own, under /data
  #     visits: visits
  # Beside it, compiled with it:
  #   status_visibility: controllers   # or public: who may call `installed`
  # For `pack`:
  #   base_sha256: '<hex>' # the Base Module's (quote it); pack writes it on first fetch
  #   packer_sha256: <hex> # the packer tarball's, likewise
  #   log_memory_limit: 256kib # passed to the packer, if set (it defaults to 64 KiB)
  #   defined_at_boot: [icrc7_name]  # Declared Methods whose top-level method pack's
  #                        # check can't see (define_method in a loop, say): it takes
  #                        # them as defined, and the Base Module still checks at boot
  # For `pack` and `deploy`:
  #   packed_module: deploy/backend.wasm   # where pack writes the module, in a folder
  #                        # of its own (the packer writes canister.yaml there), and
  #                        # where the salt file goes: <that folder>/rand_salt
  #
  # Every key is optional. The file is the desired state; the canister is the
  # observed state; the Installer reconciles them and keeps no state of its own.
  class Config
    FILE = ".ruby_wasm_ic_installer.yml"
    BUILDS = %w[minimal full].freeze
    KEYS = %w[build release ruby verify strict application ignore keep exclude env secrets stand_ins server data
              status_visibility base_sha256 packer_sha256 log_memory_limit packed_module defined_at_boot].freeze
    SALT_FILE = "rand_salt"
    # The Installer's own paths under /data, which no Data path may be or lie in.
    RESERVED = %w[gems application setup.rb history secrets].freeze
    DRAWN_FORMATS = %w[hex64].freeze
    VISIBILITIES = %w[controllers public].freeze
    NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    KEEP = 3

    attr_reader :build, :release, :ruby, :verify, :strict, :application, :ignore, :keep, :exclude, :path,
                :env, :secrets, :stand_ins, :server, :data, :status_visibility, :base_sha256, :packer_sha256,
                :log_memory_limit, :packed_module, :defined_at_boot

    def self.default_path(project_root) = File.join(project_root || ".", FILE)

    def self.empty = new({}, path: nil)

    # An absent file is an empty Config; a malformed one is an Error.
    def self.read(path)
      return empty unless File.file?(path)

      data = YAML.safe_load_file(path) || {}
      raise Error, "#{path} must be a YAML mapping" unless data.is_a?(Hash)

      new(data, path: path)
    rescue Psych::Exception => e
      raise Error, "#{path} is not valid YAML: #{e.message}"
    end

    def initialize(data, path:)
      @path = path
      unknown = data.keys.map(&:to_s) - KEYS
      raise Error, "#{path}: unknown key #{unknown.join(', ')} (known: #{KEYS.join(', ')})" unless unknown.empty?

      @build = self.class.check_build(data["build"], path)
      @release = self.class.check_release(data["release"], path)
      @ruby = self.class.check_ruby(data["ruby"], path)
      @verify = check_verify(data["verify"])
      @strict = check_strict(data["strict"])
      @application = check_application(data["application"])
      @ignore = check_ignore(data["ignore"])
      @keep = check_keep(data["keep"])
      @exclude = check_exclude(data["exclude"])
      @env = check_env(data["env"])
      @secrets = check_secrets(data["secrets"])
      @stand_ins = check_stand_ins(data["stand_ins"])
      @server = check_server(data["server"])
      @data = check_data(data["data"])
      @status_visibility = check_visibility(data["status_visibility"])
      @base_sha256 = check_sha(data["base_sha256"], "base_sha256")
      @packer_sha256 = check_sha(data["packer_sha256"], "packer_sha256")
      @log_memory_limit = check_log_memory_limit(data["log_memory_limit"])
      @packed_module = check_packed_module(data["packed_module"])
      @defined_at_boot = check_defined_at_boot(data["defined_at_boot"])
      both = @env.keys & @secrets.keys
      raise Error, "#{path}: #{both.join(', ')} is both in env: and in secrets:" unless both.empty?
    end

    # The names the Boot Manifest declares as Provided Secrets.
    def provided = @secrets.select { _2 == "provided" }.keys

    def self.check_build(value, where)
      return nil if value.nil?
      return value.to_s if BUILDS.include?(value.to_s)

      raise Error, "#{where}: build must be one of #{BUILDS.join(', ')}, not #{value.inspect}"
    end

    def self.check_release(value, where)
      return nil if value.nil?
      return value.to_s if ::Gem::Version.correct?(value.to_s)

      raise Error, "#{where}: release must be a version such as 0.13.0, not #{value.inspect}"
    end

    # A Ruby series the builder publishes. YAML reads `ruby: 4.0` as a number,
    # which is taken as written.
    def self.check_ruby(value, where)
      return nil if value.nil?
      return value.to_s if Rules::SERIES.include?(value.to_s)

      raise Error, "#{where}: ruby must be one of #{Rules::SERIES.join(', ')} (the Ruby series of the Base Module), " \
                   "not #{value.inspect}"
    end

    private

    def check_verify(value)
      return [] if value.nil?
      return value if value.is_a?(Array) && value.all?(String)

      raise Error, "#{@path}: verify must be a list of require names"
    end

    def check_ignore(value)
      return [] if value.nil?
      return value if value.is_a?(Array) && value.all? { _1.is_a?(String) && !_1.empty? }

      raise Error, "#{@path}: ignore must be a list of patterns, relative to application:, such as test/**"
    end

    # The folder, absolute, from a path relative to this file's folder.
    def check_application(value)
      return nil if value.nil?
      return File.expand_path(value, File.dirname(@path.to_s)) if value.is_a?(String) && !value.empty?

      raise Error, "#{@path}: application must be one folder, relative to #{File.dirname(@path.to_s)}, not #{value.inspect}"
    end

    def check_keep(value)
      return KEEP if value.nil?
      return value if value.is_a?(Integer) && value >= 1

      raise Error, "#{@path}: keep must be a whole number of generations, 1 or more, not #{value.inspect}"
    end

    # A map of gem name to reason, inline or read from a file named relative
    # to this one.
    def check_exclude(value)
      case value
      when nil then {}
      when Hash then reasons(value, @path) { |name, reason| reason.is_a?(String) ? reason : nil }
      when String then exclude_file(File.expand_path(value, File.dirname(@path.to_s)))
      else raise Error, "#{@path}: exclude must be a map of gem name to reason, or a file of them"
      end
    end

    def exclude_file(file)
      unless File.file?(file)
        raise Error, "#{@path}: exclude: no file at #{file} (a source archive leaves out what .gitattributes " \
                     "marks export-ignore)"
      end

      data = YAML.safe_load_file(file) || {}
      raise Error, "#{file} must be a YAML mapping of gem names" unless data.is_a?(Hash)

      reasons(data, file, "a why:") { |_, entry| entry.is_a?(Hash) ? entry["why"] : entry }
    rescue Psych::Exception => e
      raise Error, "#{file} is not valid YAML: #{e.message}"
    end

    def reasons(map, where, what = "a reason")
      map.to_h do |name, entry|
        reason = yield(name.to_s, entry)
        raise Error, "#{where}: #{where == @path ? 'exclude: ' : ''}#{name} needs #{what}" unless reason.is_a?(String) && !reason.empty?

        [name.to_s, reason]
      end
    end

    # Plain values: a map of name to a string (numbers and booleans are
    # written as strings, as ENV holds them).
    def check_env(value)
      return {} if value.nil?
      raise Error, "#{@path}: env must be a map of name to value" unless value.is_a?(Hash)

      value.to_h do |k, v|
        name!(k, "env")
        unless v.is_a?(String) || v.is_a?(Numeric) || v == true || v == false
          raise Error, "#{@path}: env: #{k} must be a plain value, not #{v.inspect}"
        end

        [k.to_s, v.to_s]
      end
    end

    # Name to kind: "provided", or { drawn: <format> }, compiled as the format.
    def check_secrets(value)
      return {} if value.nil?
      raise Error, "#{@path}: secrets must be a map of name to kind" unless value.is_a?(Hash)

      value.to_h do |k, v|
        name!(k, "secrets")
        kind =
          if v == "provided" then "provided"
          elsif v.is_a?(Hash) && v.keys.map(&:to_s) == ["drawn"] && DRAWN_FORMATS.include?(v.values.first.to_s)
            v.values.first.to_s
          else
            raise Error, "#{@path}: secrets: #{k} must be provided or { drawn: #{DRAWN_FORMATS.join(' | ')} }, " \
                         "not #{v.inspect}"
          end
        [k.to_s, kind]
      end
    end

    def check_stand_ins(value)
      return nil if value.nil?
      return relative!(value, "stand_ins") if value.is_a?(String)

      raise Error, "#{@path}: stand_ins must be a folder relative to application:, not #{value.inspect}"
    end

    # The Server settings: a map whose keys are strings and whose values are
    # plain (string, number, boolean or nil). Not otherwise checked.
    def check_server(value)
      return {} if value.nil?
      raise Error, "#{@path}: server must be a map of settings" unless value.is_a?(Hash)

      value.to_h do |k, v|
        unless v.nil? || v.is_a?(String) || v.is_a?(Numeric) || v == true || v == false
          raise Error, "#{@path}: server: #{k} must be a plain value (the server it is for reads it), not #{v.inspect}"
        end

        [k.to_s, v]
      end
    end

    # Data paths: name to a path relative to /data, outside the Installer's own.
    def check_data(value)
      return {} if value.nil?
      raise Error, "#{@path}: data must be a map of name to a path under /data" unless value.is_a?(Hash)

      value.to_h do |k, v|
        raise Error, "#{@path}: data: #{k} must be a path under /data, not #{v.inspect}" unless v.is_a?(String)

        rel = relative!(v, "data: #{k}")
        top = rel.split("/").first
        if RESERVED.include?(top)
          raise Error, "#{@path}: data: #{k} is #{rel}, inside the Installer's own #{top} " \
                       "(#{RESERVED.join(', ')} are the Installer's): choose another path"
        end
        [k.to_s, rel]
      end
    end

    def check_visibility(value)
      return "controllers" if value.nil?
      return value.to_s if VISIBILITIES.include?(value.to_s)

      raise Error, "#{@path}: status_visibility must be #{VISIBILITIES.join(' or ')}, not #{value.inspect}"
    end

    def check_sha(value, key)
      return nil if value.nil?
      return value.downcase if value.is_a?(String) && value.match?(/\A\h{64}\z/)

      quote = value.is_a?(Numeric) ? " (YAML read it as a number: put it in quotes)" : ""
      raise Error, "#{@path}: #{key} must be 64 hex digits, not #{value.inspect}#{quote}"
    end

    def check_log_memory_limit(value)
      return nil if value.nil?
      return value.to_s if (value.is_a?(Integer) && value.positive?) || value.to_s.match?(/\A\d+(?:[kmg]i?b)?\z/i)

      raise Error, "#{@path}: log_memory_limit must be a size in icp-cli's syntax (65536, 256kib, 2mib), not #{value.inspect}"
    end

    def check_packed_module(value)
      return nil if value.nil?
      if value.is_a?(String) && value.end_with?(".wasm")
        return File.expand_path(value, File.dirname(@path.to_s))
      end

      raise Error, "#{@path}: packed_module must be a .wasm path, relative to #{File.dirname(@path.to_s)}, not #{value.inspect}"
    end

    def check_defined_at_boot(value)
      return [] if value.nil?
      return value if value.is_a?(Array) && value.all? { _1.is_a?(String) && !_1.empty? }

      raise Error, "#{@path}: defined_at_boot must be a list of Declared Method names, such as [icrc7_name]"
    end

    public

    # The salt file: beside the packed module's canister.yaml, where the
    # packer's --rand-salt-file must name it. `out` overrides packed_module.
    def salt_file(out = @packed_module)
      raise Error, "#{@path || Config::FILE}: no packed_module: say where pack writes the module" unless out

      File.join(File.dirname(File.expand_path(out)), SALT_FILE)
    end

    private

    def name!(key, where)
      return if key.to_s.match?(NAME)

      raise Error, "#{@path}: #{where}: #{key.inspect} is not a name ENV can hold (letters, digits, _)"
    end

    # A relative path with no ., .. or empty segment, without a trailing /.
    def relative!(value, where)
      rel = value.delete_suffix("/")
      parts = rel.split("/", -1)
      if rel.empty? || rel.start_with?("/") || parts.any? { ["", ".", ".."].include?(_1) }
        raise Error, "#{@path}: #{where} must be a relative path with no . or .., not #{value.inspect}"
      end

      rel
    end

    def check_strict(value)
      return false if value.nil?
      return value if [true, false].include?(value)

      raise Error, "#{@path}: strict must be true or false, not #{value.inspect}"
    end
  end
end
