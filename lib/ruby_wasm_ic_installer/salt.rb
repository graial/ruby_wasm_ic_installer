# frozen_string_literal: true

require "fileutils"
require "securerandom"

module RubyWasmIcInstaller
  # The salt file icp-cli feeds the module as RAND_SALT. icp-cli reads a
  # `{ path: }` variable's file as text when it loads the project, for every
  # command, so the salt is 64 hex characters (256 bits), never raw bytes:
  # 0.7.1 wrote raw bytes, and every icp command then failed.
  module Salt
    FORMAT = /\A\h{64}\z/

    module_function

    # Writes a fresh salt, mode 0600. Never printed.
    def write(path)
      FileUtils.mkdir_p(File.dirname(path))
      File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { _1.write(SecureRandom.hex(32)) }
      File.chmod(0o600, path)
      path
    end

    # Whether the file holds a salt icp-cli can read (a trailing newline is
    # allowed, as a hand-written one has).
    def valid?(path)
      File.binread(path).chomp.match?(FORMAT)
    end
  end
end
