# frozen_string_literal: true

require "yaml"

module RubyWasmIcInstaller
  # The developer's declaration of what the canister is meant to run, read
  # from `.ruby_wasm_ic_installer.yml` in the icp project (or --config):
  #
  #   build: full          # minimal | full
  #   release: 0.13.0      # the ruby_wasm_builder Release
  #   verify: [roda]       # require names `verify` checks on the canister
  #   strict: true         # refuse, not warn, on a linked version or an assumed target
  #   application: rails   # the Installed Application: one folder, sent whole
  #   keep: 3              # prune keeps what the last 3 generations that ran name
  #   exclude:             # Excluded Gems: neither sent nor refused, with a reason
  #     nokogiri: HTML parsing isn't used on the canister
  #   exclude: excluded_gems.yml   # or a file beside this one: each top-level key a
  #                                # gem, its `why:` the reason, other keys ignored
  #
  # Every key is optional. The file is the desired state; the canister is the
  # observed state; the Installer reconciles them and keeps no state of its own.
  class Config
    FILE = ".ruby_wasm_ic_installer.yml"
    BUILDS = %w[minimal full].freeze
    KEYS = %w[build release verify strict application keep exclude].freeze
    KEEP = 3

    attr_reader :build, :release, :verify, :strict, :application, :keep, :exclude, :path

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
      @verify = check_verify(data["verify"])
      @strict = check_strict(data["strict"])
      @application = check_application(data["application"])
      @keep = check_keep(data["keep"])
      @exclude = check_exclude(data["exclude"])
    end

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

    private

    def check_verify(value)
      return [] if value.nil?
      return value if value.is_a?(Array) && value.all?(String)

      raise Error, "#{@path}: verify must be a list of require names"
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
      raise Error, "#{@path}: exclude: no file at #{file}" unless File.file?(file)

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

    def check_strict(value)
      return false if value.nil?
      return value if [true, false].include?(value)

      raise Error, "#{@path}: strict must be true or false, not #{value.inspect}"
    end
  end
end
