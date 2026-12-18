# frozen_string_literal: true

# The estimate `install` checks the canister's balance against before its
# first call, and the reserve its freezing threshold keeps.
RSpec.describe RubyWasmIcInstaller::Cycles do
  c = described_class
  step = ->(bytes) { RubyWasmIcInstaller::Plan::Step.new(method: "install_put", args: "x" * bytes, note: "") }

  it "costs each call its message fees and an instruction allowance, and each byte its ingress fee and allowance" do
    expect(c.estimate([])).to eq(0)
    expect(c.estimate([step.(0)])).to eq(6_200_000 + 50_000_000)
    expect(c.estimate([step.(2_000_000), step.(10)])).to eq((2 * 56_200_000) + (2_500 * 2_000_010))
  end

  it "keeps what the freezing threshold needs: a day's idle burn scaled to the threshold's seconds" do
    s = c::Status.new(cycles: 0, idle_cycles_burned_per_day: 86_400_000, freezing_threshold: 2_592_000)
    expect(s.reserve).to eq(2_592_000_000)
  end

  it "finds the shortfall of the estimate plus the reserve, or none" do
    steps = [step.(1_000)]
    cost = c.estimate(steps)
    low = c::Status.new(cycles: cost, idle_cycles_burned_per_day: 86_400, freezing_threshold: 100)
    lines, short = c.check(low, steps)
    expect(short).to eq(100)
    expect(lines).to eq(["cycles: the canister has #{c.fmt(cost)}; this install's calls cost about #{c.fmt(cost)} " \
                         "(1 calls, 1_000 bytes), and 100 must stay above its freezing threshold"])
    expect(c.check(c::Status.new(cycles: cost + 100, idle_cycles_burned_per_day: 86_400, freezing_threshold: 100),
                   steps).last).to eq(0)
  end

  it "says it didn't check when there is no balance, and refuses nothing" do
    lines, short = c.check(nil, [step.(10)])
    expect(short).to eq(0)
    expect(lines.first).to start_with("cycles: not checked: icp canister status gave no balance")
  end

  it "costs an upgrade its chunk uploads and install_chunked_code, and wants install_code's instruction limit in hand" do
    u = c::Upgrade.new(bytes: (2 * 1_048_576) + 1, assumed: false)
    expect(u.chunks).to eq(3)
    expect(u.upload).to eq((4 * 6_200_000) + (2_000 * ((2 * 1_048_576) + 1)))
    expect(u.prepaid).to eq(300_005_000_000)
    expect(c::Upgrade.of(nil)).to have_attributes(bytes: 32_000_000, assumed: true)
  end

  it "adds the upgrade to the shortfall, and checks an upgrade with no install calls before it" do
    u = c::Upgrade.new(bytes: 1_000, assumed: false)
    need = u.upload + u.prepaid + 100
    lines, short = c.check(c::Status.new(cycles: need - 1, idle_cycles_burned_per_day: 86_400, freezing_threshold: 100), [], upgrade: u)
    expect(short).to eq(1)
    expect(lines.first).to eq("cycles: the canister has #{c.fmt(need - 1)}; 100 must stay above its freezing threshold")
    expect(lines.last).to start_with("cycles: the upgrade after it uploads the module (1_000 bytes, 1 chunks)")
    expect(c.check(nil, [], upgrade: c::Upgrade.of(nil)).first.first)
      .to include("assumed 32_000_000 bytes: the packed module couldn't be read")
  end

  it "reads and writes cycles as icp-cli does, with _ separators" do
    expect(c.parse("1_234_567")).to eq(1_234_567)
    expect(c.parse("0")).to eq(0)
    expect(c.parse(nil)).to be_nil
    expect(c.parse("lots")).to be_nil
    expect(c.fmt(50_000_000_000)).to eq("50_000_000_000")
    expect(c.fmt(999)).to eq("999")
  end
end
