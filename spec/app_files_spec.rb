# frozen_string_literal: true

require "open3"

# The Installed Application as the Installer reads it off chain: one folder of
# the icp project, what git would track in it, named by a digest of its
# contents.
RSpec.describe RubyWasmIcInstaller::AppFiles do
  around do |ex|
    Dir.mktmpdir do |dir|
      @project = dir
      @rails = File.join(dir, "rails")
      git("init", "-q", dir)
      write("rails/config.ru", "run App\n")
      write("rails/config/application.rb", "class App; end\n")
      write("rails/app/views/books/index.html.erb", "<h1>Books</h1>\n")
      write("backend/app.rb", "require 'x'\n")
      ex.run
    end
  end

  def git(*args)
    out, status = Open3.capture2e("git", *args)
    raise out unless status.success?

    out
  end

  def write(rel, body)
    path = File.join(@project, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, body)
  end

  def prepare(folder = @rails) = described_class.new(folder).prepare

  it "sends what git would track: tracked files, and new ones that .gitignore doesn't exclude" do
    write("rails/.gitignore", "/log/*\n/tmp/*\n/storage/*\n")
    write("rails/log/development.log", "noise")
    write("rails/tmp/cache/x", "noise")
    git("-C", @project, "add", "rails/config.ru")
    app = prepare
    expect(app.files.keys).to eq(%w[.gitignore app/views/books/index.html.erb config.ru config/application.rb])
    expect(app.files["config.ru"]).to eq("run App\n")
  end

  it "leaves out a tracked file that is gone from the folder" do
    git("-C", @project, "add", "rails")
    File.delete(File.join(@rails, "config.ru"))
    expect(prepare.files.keys).not_to include("config.ru")
  end

  it "is named by a digest of its paths and contents, the same for the same tree" do
    a = prepare
    expect(a.digest).to match(/\A[0-9a-f]{12}\z/)
    expect(a.name_version).to eq("application/#{a.digest}")
    expect(prepare.digest).to eq(a.digest)
    write("rails/config.ru", "run Other\n")
    expect(prepare.digest).not_to eq(a.digest)
    expect(a.bytes).to eq(a.files.values.sum(&:bytesize))
  end

  it "refuses a folder outside a git work tree" do
    Dir.mktmpdir do |bare|
      FileUtils.mkdir_p(File.join(bare, "rails"))
      File.write(File.join(bare, "rails", "config.ru"), "")
      expect { prepare(File.join(bare, "rails")) }
        .to raise_error(described_class::Refused, /rails is not in a git work tree: the Installer sends what git would track/)
    end
  end

  it "refuses a folder that isn't there, or holds nothing git would track" do
    expect { prepare(File.join(@project, "nope")) }.to raise_error(described_class::Refused, /no folder at .*nope/)
    FileUtils.mkdir_p(File.join(@project, "empty"))
    expect { prepare(File.join(@project, "empty")) }.to raise_error(described_class::Refused, /nothing in .*empty that git would track and export/)
  end

  it "refuses an Application, and a folder inside one, which the packer packs whole" do
    expect { prepare(File.join(@project, "backend")) }
      .to raise_error(described_class::Refused, /backend holds app.rb: it is an Application/)
    write("backend/rails/config.ru", "")
    expect { prepare(File.join(@project, "backend/rails")) }
      .to raise_error(described_class::Refused, /inside the Application .*backend, which the packer packs whole/)
  end

  it "refuses Rails' keys even when git tracks them" do
    write("rails/config/master.key", "secret")
    write("rails/config/credentials/production.key", "secret")
    git("-C", @project, "add", "-f", "rails/config/master.key", "rails/config/credentials/production.key")
    expect { prepare }.to raise_error(described_class::Refused) { |e|
      expect(e.message).to include("config/master.key", "config/credentials/production.key", "never sent",
                                   "secrets set CANISTER RAILS_MASTER_KEY")
    }
  end

  it "leaves unsent what .gitattributes marks export-ignore, and says so" do
    write("rails/.gitattributes", "test/** export-ignore\nexcluded_gems.yml export-ignore\n")
    write("rails/test/models/book_test.rb", "# frozen_string_literal: true\n")
    write("rails/excluded_gems.yml", "nokogiri:\n  why: no\n")
    git("-C", @project, "add", ".")
    app = prepare
    expect(app.files.keys).not_to include("test/models/book_test.rb", "excluded_gems.yml")
    expect(app.files.keys).to include(".gitattributes", "config.ru")
    expect(app.unexported).to eq(["excluded_gems.yml", "test/models/book_test.rb"])
  end

  it "leaves unsent what ignore: names, as git pathspec globs, and says so apart from export-ignore" do
    write("rails/.gitattributes", "excluded_gems.yml export-ignore\n")
    write("rails/test/models/book_test.rb", "# frozen_string_literal: true\n")
    write("rails/storage/.keep", "")
    write("rails/lib/notes.md", "")
    write("rails/excluded_gems.yml", "nokogiri:\n  why: no\n")
    git("-C", @project, "add", ".")
    app = described_class.new(@rails, ignore: ["test", "storage/**", "*.md"]).prepare
    expect(app.ignored).to eq(["storage/.keep", "test/models/book_test.rb"]) # *.md: the top folder only
    expect(app.unexported).to eq(["excluded_gems.yml"])
    expect(app.files.keys).to include("lib/notes.md", "config.ru")
    expect(described_class.new(@rails, ignore: ["test/**", "excluded_gems.yml"]).prepare.unexported).to eq([])
  end

  it "doesn't refuse Rails' keys that ignore: or export-ignore leave unsent" do
    write("rails/config/master.key", "secret")
    git("-C", @project, "add", "-f", "rails/config/master.key")
    expect(described_class.new(@rails, ignore: ["config/master.key"]).prepare.ignored).to eq(["config/master.key"])
  end

  it "doesn't refuse Rails' keys that export-ignore leaves unsent" do
    write("rails/.gitattributes", "config/master.key export-ignore\n")
    write("rails/config/master.key", "secret")
    git("-C", @project, "add", "-f", "rails/config/master.key")
    expect(prepare.unexported).to eq(["config/master.key"])
  end

  it "refuses a symlink that leads out of the folder, and follows one that stays inside" do
    File.symlink("config.ru", File.join(@rails, "inside.ru"))
    expect(prepare.files["inside.ru"]).to eq("run App\n")
    File.symlink("../backend/app.rb", File.join(@rails, "outside.rb"))
    expect { prepare }.to raise_error(described_class::Refused, /outside.rb leads outside .*rails/)
  end

  it "checks the magic comments of .rb files, as for gems" do
    write("rails/lib/bad.rb", "# encoding: utf-16le\n")
    expect { prepare }.to raise_error(RubyWasmIcInstaller::MagicComment::Refused, %r{application/lib/bad.rb})
  end
end
