# frozen_string_literal: true

module RubyWasmIcInstaller
  # The check `pack` makes before it packs (0.8.1, ADR 0005): every Declared
  # Method needs a top-level method in the packed code, or the Base Module
  # traps when the module is installed, in its own check:
  #
  #   ic-interface.rb declares NAME, and app.rb defines no top-level method NAME
  #
  # The rule is the Base Module's, not any Server's: whoever writes the method
  # (a Server's setup, the Installer's own block, the developer) doesn't matter.
  #
  # The declared names come from the packer's own --did, so they are exactly
  # the service's methods, the gateway's two included and a Callee's left out.
  # The defined names come from reading the packed `.rb` files, not running
  # them: a `def NAME` or `define_method(:NAME` at the start of a line, which
  # is how a top-level method is written. A method defined any other way is
  # missed and refused, so the config's `defined_at_boot:` names the ones the
  # developer vouches for; the Base Module still checks those at boot.
  class DeclaredMethods
    DEF = /^def[ \t]+(?!self\.)([A-Za-z_]\w*[?!=]?)/
    DEFINE_METHOD = /^define_method[ \t(]*:"?([A-Za-z_]\w*[?!=]?)/
    SERVICE = /^service\s*:\s*\{(.*)^\}/m
    METHOD = /^\s*"((?:[^"\\]|\\.)*)"\s*:\s*\(/

    class Missing < Error; end

    # The service's method names, in the order the .did lists them.
    def self.declared(did)
      body = did.to_s[SERVICE, 1] or return []
      body.scan(METHOD).flatten
    end

    # The top-level method names the packed `.rb` files define, by reading
    # them. ic-interface.rb holds only Declarations, so it is left out.
    def self.defined(app_dir)
      Dir.glob("**/*.rb", File::FNM_DOTMATCH, base: app_dir).sort.flat_map do |rel|
        next [] if rel == "ic-interface.rb"

        path = File.join(app_dir, rel)
        next [] unless File.file?(path) && !File.symlink?(path)

        text = File.binread(path).force_encoding(Encoding::UTF_8).scrub
        text.scan(DEF).flatten + text.scan(DEFINE_METHOD).flatten
      end.uniq
    end

    def initialize(app_dir, did, defined_at_boot: [])
      @app_dir = app_dir
      @declared = self.class.declared(did)
      @defined = self.class.defined(app_dir)
      @at_boot = defined_at_boot
    end

    # The Declared Methods with no top-level method, in declaration order.
    def missing = @declared - @defined - @at_boot

    # Names in defined_at_boot: that it doesn't need: found by the scan, or
    # not declared at all.
    def needless = @at_boot.select { @defined.include?(_1) || !@declared.include?(_1) }

    # Notes for the needless entries; raises Missing naming every missing
    # method, in the Base Module's words, and how to fix it.
    def check!(io)
      needless.each do |name|
        why = @declared.include?(name) ? "pack found its top-level def" : "ic-interface.rb doesn't declare it"
        io.puts("note: defined_at_boot: lists #{name}, but #{why}: remove it, so the check covers it again")
      end
      return if missing.empty?

      lines = missing.map { "ic-interface.rb declares #{_1}, and app.rb defines no top-level method #{_1}" }
      raise Missing, <<~TEXT.chomp
        #{lines.join("\n")}
        nothing was packed: the Base Module would trap installing this module (#{missing.size} Declared \
        Method(s) with no top-level method). Define each as a top-level method in app.rb or a file it loads \
        (`def #{missing.first}(...)` at the start of a line), re-run the setup that writes them, or remove the \
        Declaration. If a method is defined in a way pack can't read, list it under defined_at_boot: in #{Config::FILE}.
      TEXT
    end
  end
end
