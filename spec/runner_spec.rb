# frozen_string_literal: true

# The one way out to a canister (W29, Q13): `icp canister call` with the
# arguments in a file, raw bytes in and hex out.
RSpec.describe RubyWasmIcInstaller::Runner do
  let(:ok) { instance_double(Process::Status, success?: true) }
  let(:bad) { instance_double(Process::Status, success?: false) }

  it "calls icp canister call with --args-file in bin format and -o hex, passing icp options through" do
    seen = nil
    spawn = lambda do |*argv|
      seen = argv
      i = argv.index("--args-file")
      expect(File.binread(argv[i + 1])).to eq("DIDL\x00\x00".b)
      ["4449444c0000\n", "", ok]
    end
    r = described_class.new(canister: "app", icp: "/bin/icp", icp_args: ["-e", "ic", "--identity", "me"], spawn: spawn)
    expect(r.call("installed", "DIDL\x00\x00".b, query: true)).to eq("DIDL\x00\x00".b)
    expect(seen.values_at(0..4)).to eq(["/bin/icp", "canister", "call", "app", "installed"])
    expect(seen.drop(5).reject { _1.end_with?(".bin") })
      .to eq(["--args-file", "--args-format", "bin", "-o", "hex", "--query", "-e", "ic", "--identity", "me"])
  end

  it "sends an update without --query" do
    seen = nil
    r = described_class.new(canister: "app", spawn: ->(*argv) { seen = argv; ["00", "", ok] })
    r.call("install_put", "x")
    expect(seen).not_to include("--query")
    expect(seen.first).to eq("icp")
  end

  it "reads icp-cli's output as UTF-8 under any locale, as a US-ASCII locale tags it" do
    err = "Error: Canister called `ic0.trap` with message: 'refused: no gem at café-1.0.0'.\n".b.force_encoding("US-ASCII")
    r = described_class.new(canister: "app", spawn: ->(*) { ["", err, bad] })
    expect { r.call("install_commit", "x") }.to raise_error(described_class::CallError) { |e|
      expect(e.refusal).to eq("no gem at café-1.0.0")
      expect(e.message).to include("café-1.0.0")
    }
  end

  it "raises with the canister's refusal when the call traps with refused:" do
    err = "Error: Canister called `ic0.trap` with message: 'refused: only a controller may install code'.\n"
    r = described_class.new(canister: "app", spawn: ->(*) { ["", err, bad] })
    expect { r.call("install_put", "x") }.to raise_error(described_class::CallError) { |e|
      expect(e.refusal).to eq("only a controller may install code")
      expect(e.message).to start_with("icp canister call install_put failed (icp-cli's message follows):\nError: Canister called")
    }
  end

  it "raises with stdout when stderr is empty, and with no refusal for another failure" do
    r = described_class.new(canister: "app", spawn: ->(*) { ["network unreachable", "", bad] })
    expect { r.call("installed", "x") }.to raise_error(described_class::CallError,
                                                         "icp canister call installed failed (icp-cli's message follows):\nnetwork unreachable") { |e|
      expect(e.refusal).to be_nil
    }
  end

  it "raises when the reply is not hex" do
    r = described_class.new(canister: "app", spawn: ->(*) { ["(\"hello\")", "", ok] })
    expect { r.call("installed", "x") }.to raise_error(described_class::CallError, /not hex/)
  end

  it "runs icp through Open3 by default" do
    expect(Open3).to receive(:capture3).with("icp", "canister", "call", "app", "installed", any_args)
                                       .and_return(["00", "", ok])
    expect(described_class.new(canister: "app").call("installed", "x")).to eq("\x00".b)
  end

  describe "#deploy" do
    it "runs icp deploy in upgrade mode with the passthrough args" do
      seen = nil
      r = described_class.new(canister: "app", icp_args: ["-e", "ic"], spawn: ->(*argv) { (seen = argv) && ["done", "", ok] })
      expect(r.deploy).to eq("done")
      expect(seen).to eq(%w[icp deploy app --mode upgrade -e ic])
    end

    it "passes --yes only when asked, before the passthrough args" do
      seen = nil
      r = described_class.new(canister: "app", icp_args: ["-e", "ic"], spawn: ->(*argv) { (seen = argv) && ["", "", ok] })
      r.deploy(yes: true)
      expect(seen).to eq(%w[icp deploy app --mode upgrade --yes -e ic])
    end

    it "raises Breaking with the check's method lines when icp's Candid check stops the upgrade" do
      err = "ERROR Candid interface compatibility check failed for canister 'app'.\n\n" \
            "ERROR Method build_info_minimal_info is only in the expected type\nERROR Use --yes to bypass this check.\n"
      r = described_class.new(canister: "app", spawn: ->(*) { ["", err, bad] })
      expect { r.deploy }.to raise_error(described_class::Breaking) { |e|
        expect(e.details).to eq(["ERROR Method build_info_minimal_info is only in the expected type"])
        expect(e.message).to start_with("icp deploy app --mode upgrade failed (icp-cli's message follows):")
      }
      r = described_class.new(canister: "app", spawn: ->(*) { ["", err, bad] })
      expect { r.deploy(yes: true) }.to raise_error(described_class::CallError) { expect(_1).not_to be_a(described_class::Breaking) }
    end

    it "gives icp's message under the header when it fails" do
      r = described_class.new(canister: "app", spawn: ->(*) { ["", "cannot read rand_salt", bad] })
      expect { r.deploy }.to raise_error(described_class::CallError,
                                         "icp deploy app --mode upgrade failed (icp-cli's message follows):\ncannot read rand_salt")
    end
  end

  describe "metadata" do
    it "reads a metadata section with icp canister metadata, or nil when icp fails" do
      seen = nil
      r = described_class.new(canister: "app", icp_args: ["-e", "ic"], spawn: ->(*argv) { (seen = argv) && ["service : {}\n", "", ok] })
      expect(r.metadata("candid:service")).to eq("service : {}\n")
      expect(seen).to eq(%w[icp canister metadata app candid:service -e ic])
      expect(described_class.new(canister: "a", spawn: ->(*) { ["", "no", bad] }).metadata("candid:service")).to be_nil
    end
  end

  describe "module_hash" do
    it "reads icp canister status --json's module_hash, as hex without 0x" do
      seen = nil
      r = described_class.new(canister: "app", icp_args: ["-e", "ic"],
                              spawn: ->(*argv) { (seen = argv) && ['{"id":"x","module_hash":"0xABcd"}', "", ok] })
      expect(r.module_hash).to eq("abcd")
      expect(seen).to eq(%w[icp canister status app --json -e ic])
    end

    it "is nil when there is no module, icp fails, or it says something else" do
      expect(described_class.new(canister: "a", spawn: ->(*) { ['{"module_hash":null}', "", ok] }).module_hash).to be_nil
      expect(described_class.new(canister: "a", spawn: ->(*) { ["", "no", bad] }).module_hash).to be_nil
      expect(described_class.new(canister: "a", spawn: ->(*) { ["not json", "", ok] }).module_hash).to be_nil
    end
  end

  describe "cycles_status" do
    let(:json) do
      '{"id":"x","status":"Running","settings":{"freezing_threshold":"2_592_000"},"module_hash":null,' \
        '"cycles":"3_100_000_000_000","reserved_cycles":"0","idle_cycles_burned_per_day":"86_400_000"}'
    end

    it "reads the balance, the idle burn and the freezing threshold from icp canister status --json" do
      seen = nil
      s = described_class.new(canister: "app", icp_args: ["-e", "ic"], spawn: ->(*argv) { (seen = argv) && [json, "", ok] })
                         .cycles_status
      expect(s.to_h).to eq(cycles: 3_100_000_000_000, idle_cycles_burned_per_day: 86_400_000,
                           freezing_threshold: 2_592_000)
      expect(seen).to eq(%w[icp canister status app --json -e ic])
    end

    it "is nil when icp fails (not a controller), says something else, or leaves a figure out" do
      expect(described_class.new(canister: "a", spawn: ->(*) { ["", "not a controller", bad] }).cycles_status).to be_nil
      expect(described_class.new(canister: "a", spawn: ->(*) { ["not json", "", ok] }).cycles_status).to be_nil
      expect(described_class.new(canister: "a", spawn: ->(*) { ['{"id":"x","module_hash":null}', "", ok] }).cycles_status)
        .to be_nil
    end
  end

  it "passes --cycles to a deploy that creates" do
    seen = nil
    r = described_class.new(canister: "app", spawn: ->(*argv) { (seen = argv) && ["", "", ok] })
    r.deploy(mode: nil, cycles: "2t")
    expect(seen).to eq(%w[icp deploy app --cycles 2t])
  end
end
