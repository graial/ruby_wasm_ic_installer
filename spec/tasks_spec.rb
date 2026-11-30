# frozen_string_literal: true

require "rake"
require "ruby_wasm_ic_installer/tasks"

# The Rake tasks (0.7.0, decision 16): under ic: by default, bare on request,
# each a call of the command of the same name.
RSpec.describe RubyWasmIcInstaller::Tasks do
  around do |ex|
    saved = Rake.application
    Rake.application = Rake::Application.new
    ex.run
  ensure
    Rake.application = saved
  end

  def define(**opts)
    t = described_class.new(canister: "backend", app: "backend", out: "deploy/backend.wasm", exe: "rwi", icp: "icp", **opts)
    ran = @ran = []
    t.define_singleton_method(:sh) { |cmd| ran << cmd }
    t
  end

  it "defines the tasks under ic:" do
    define
    expect(Rake::Task.tasks.map(&:name)).to contain_exactly(
      "ic:setup", "ic:pack", "ic:did", "ic:deploy", "ic:gems", "ic:secrets:set", "ic:network:start", "ic:network:stop", "ic:logs"
    )
  end

  it "calls the command of the same name, with the icp environment" do
    define
    Rake::Task["ic:deploy"].invoke("ic")
    Rake::Task["ic:pack"].invoke
    Rake::Task["ic:did"].invoke
    Rake::Task["ic:setup"].invoke
    Rake::Task["ic:gems"].invoke
    Rake::Task["ic:secrets:set"].invoke("RAILS_MASTER_KEY")
    Rake::Task["ic:network:start"].invoke
    Rake::Task["ic:network:stop"].invoke
    Rake::Task["ic:logs"].invoke
    expect(@ran).to eq(["rwi deploy backend --out deploy/backend.wasm -e ic", "rwi pack backend --out deploy/backend.wasm",
                        "rwi pack backend --did", "rwi setup backend --yes",
                        "rwi install backend --upgrade", "rwi secrets set backend RAILS_MASTER_KEY",
                        "icp network start -d", "icp network stop", "icp canister logs backend"])
  end

  it "needs a name for secrets:set" do
    define
    expect { Rake::Task["ic:secrets:set"].invoke }.to raise_error(ArgumentError, /needs a name/)
  end

  it "defines bare names with namespace: nil" do
    define(namespace: nil)
    expect(Rake::Task.tasks.map(&:name)).to include("deploy", "pack", "setup", "secrets:set", "network:start")
  end
end
