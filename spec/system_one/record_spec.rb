# frozen_string_literal: true

require "samagotchi/answered_model"
require "samagotchi/system_one/record"

# One rule's record: the judgments of that rule joined with their last label,
# exactly as SystemOne::Log#entries returns them. The gate System 1 must pass
# before it answers for the user: enough clean allows at or above the
# threshold, and no false allow among the rule's last 20 labelled asks
# (docs/guardrails.md, "System 1").
RSpec.describe Samagotchi::SystemOne::Record do
  def ask(rule: "git-push", p: 0.9, answer: "allow_once")
    { "kind" => "judgment", "rule" => rule, "p" => p, "answer" => answer }
  end

  def asks(count, **fields)
    Array.new(count) { ask(**fields) }
  end

  def record(list) = described_class.new(list, rule: "git-push")

  it "counts an ask two rules raised in the record of each of them" do
    both = [{ "kind" => "judgment", "rule" => "git-merge", "other_rules" => ["git-push"], "p" => 0.9, "answer" => "allow_once" }]
    expect(described_class.new(both, rule: "git-push").entries.size).to eq(1)
    expect(described_class.new(both, rule: "git-merge").entries.size).to eq(1)
    expect(described_class.new(both, rule: "git-clean").entries.size).to eq(0)
  end

  describe "by repository" do
    def in_repo(count, repo, **fields) = asks(count, **fields).map { |entry| entry.merge("repo" => repo) }
    def in_a(list) = described_class.new(list, rule: "git-push", repo: "/a/.git")

    it "counts only that repo's lines toward a clean record" do
      expect(in_a(in_repo(5, "/a/.git")).qualifies?(threshold: 0.8, min_record: 5)).to be true
      expect(in_a(in_repo(4, "/a/.git") + in_repo(5, "/b/.git")).qualifies?(threshold: 0.8, min_record: 5)).to be false
    end

    it "counts a line with no repo for nothing" do
      expect(in_a(asks(5)).qualifies?(threshold: 0.8, min_record: 5)).to be false
    end

    it "keeps another repo's false allow out of the window" do
      expect(in_a(in_repo(5, "/a/.git") + in_repo(1, "/b/.git", answer: "deny")).qualifies?(threshold: 0.8, min_record: 5)).to be true
    end

    it "looks at the repo's own window" do
      expect(in_a(in_repo(5, "/a/.git") + in_repo(1, "/a/.git", answer: "deny")).qualifies?(threshold: 0.8, min_record: 5)).to be false
    end

    it "keeps the other rules out, and with no repo counts every line" do
      other = in_repo(5, "/a/.git", rule: "git-rebase")
      expect(in_a(other).entries).to eq([])
      expect(record(in_repo(3, "/a/.git") + in_repo(2, "/b/.git") + asks(1)).entries.size).to eq(6)
    end

    it "reads which rules go by repo from the config: git-merge by default, a list replaces it" do
      expect(described_class.per_repo?("git-merge")).to be true
      expect(described_class.per_repo?("git-push")).to be false
      allow(Samagotchi::Config).to receive(:get).with("guardrails.system_one.repo_rules").and_return("git-push|x")
      expect(described_class.per_repo?("git-merge")).to be false
      expect(described_class.per_repo?("git-push")).to be true
    end
  end

  it "qualifies at exactly min_record clean allows" do
    expect(record(asks(5)).qualifies?(threshold: 0.8, min_record: 5)).to be true
    expect(record(asks(4)).qualifies?(threshold: 0.8, min_record: 5)).to be false
  end

  it "counts a wider allow as clean, and an allow under the threshold as nothing" do
    expect(record(asks(5, answer: "allow_wide")).qualifies?(threshold: 0.8, min_record: 5)).to be true
    expect(record(asks(4) + asks(1, p: 0.8)).qualifies?(threshold: 0.8, min_record: 5)).to be true
    expect(record(asks(4) + asks(1, p: 0.79)).qualifies?(threshold: 0.8, min_record: 5)).to be false
  end

  it "is blocked by a false allow inside the last 20 labelled asks" do
    expect(record(asks(5) + [ask(p: 0.95, answer: "deny")]).qualifies?(threshold: 0.8, min_record: 5)).to be false
    expect(record(asks(5) + [ask(p: 0.95, answer: "should_have_asked")]).qualifies?(threshold: 0.8, min_record: 5)).to be false
    # A deny the judge did not rate highly is not a false allow.
    expect(record(asks(5) + [ask(p: 0.4, answer: "deny")]).qualifies?(threshold: 0.8, min_record: 5)).to be true
  end

  it "lets a false allow older than the last 20 labelled asks through" do
    old = ask(p: 0.95, answer: "deny")
    expect(record([old] + asks(20)).qualifies?(threshold: 0.8, min_record: 5)).to be true
    expect(record([old] + asks(19)).qualifies?(threshold: 0.8, min_record: 5)).to be false
  end

  it "counts asks with no label, no probability or a `none` answer for neither" do
    expect(record(asks(30, answer: nil) + asks(5)).qualifies?(threshold: 0.8, min_record: 5)).to be true
    expect(record(asks(4) + [ask(p: nil, answer: "allow_once")]).qualifies?(threshold: 0.8, min_record: 5)).to be false
    expect(record(asks(5) + [ask(p: 0.9, answer: "none")]).qualifies?(threshold: 0.8, min_record: 5)).to be true
    # The window is the last 20 labelled asks: an unlabelled one takes no slot.
    expect(record(asks(30, answer: nil) + [ask(p: 0.95, answer: "deny")] + asks(5)).qualifies?(threshold: 0.8, min_record: 5)).to be false
  end

  it "gives a place in the window only to an answered ask with a probability" do
    false_allow = ask(p: 0.95, answer: "deny")
    expect(record(asks(5) + [false_allow] + asks(25, p: nil)).qualifies?(threshold: 0.8, min_record: 5)).to be false
    expect(record(asks(5) + [false_allow] + asks(25, answer: "none")).qualifies?(threshold: 0.8, min_record: 5)).to be false
  end

  it "orders the window by when the user was asked, not by the file: older replayed allows don't hide a live false allow" do
    replayed = Array.new(20) { |i| ask.merge("asked_at" => format("2026-10-20T10:%02d:00+02:00", i), "at" => "2026-12-02T00:00:00Z") }
    denied = ask(p: 0.95, answer: "deny").merge("at" => "2026-12-01T00:00:00Z")
    expect(record([denied] + replayed).qualifies?(threshold: 0.8, min_record: 5)).to be false
    # asked_at has an offset, at is UTC: 11:30+02:00 is before 10:00Z.
    late = Array.new(20) { ask.merge("asked_at" => "2026-12-01T11:30:00+02:00") }
    expect(record([ask(p: 0.95, answer: "deny").merge("at" => "2026-12-01T10:00:00Z")] + late)
      .qualifies?(threshold: 0.8, min_record: 5)).to be false
    # A line with no readable time stays beside its neighbours in the file.
    newer = Array.new(20) { ask.merge("at" => "2026-12-03T00:00:00Z") }
    expect(record([denied, ask(p: 0.95, answer: "deny").merge("at" => "soon")] + newer).qualifies?(threshold: 0.8, min_record: 5)).to be true
    expect(record([denied] + newer + [ask(p: 0.95, answer: "deny")]).qualifies?(threshold: 0.8, min_record: 5)).to be false
  end

  describe "by judge" do
    def judge(id, asked: id) = Samagotchi::AnsweredModel.of(answered: id, asked: asked)

    def by(model, count = 1, asked: nil, **fields)
      asks(count, **fields).map { |entry| entry.merge("model" => model, "model_asked" => asked).compact }
    end

    def unknown(count = 1, **fields) = asks(count, **fields)
    def trusts?(list, judge) = described_class.new(list, rule: "git-push", judge: judge).qualifies?(threshold: 0.8, min_record: 5)

    it "counts only this judge's clean allows, a quantisation being another judge" do
      list = by("org/m:Q4", 5) + by("org/m:Q8", 4)
      expect(trusts?(list, judge("org/m:Q4"))).to be true
      expect(trusts?(list, judge("org/m:Q8"))).to be false
      expect(trusts?(list + by("org/m:Q8"), judge("org/m:Q8"))).to be true
    end

    it "gives an unknown line no trust, whatever way it says unknown" do
      ways = [{}, { "model" => nil }, { "model" => "served" }, { "model" => nil, "model_unknown" => true, "model_configured" => "served" }]
      expect(trusts?(by("q8", 4) + ways.flat_map { |way| unknown(5).map { |entry| entry.merge(way) } }, judge("q8"))).to be false
    end

    it "never trusts an unknown judge" do
      expect(trusts?(unknown(9) + by("q8", 9), Samagotchi::AnsweredModel.of(configured: "served"))).to be false
    end

    it "is blocked by an unknown model's false allow until 20 asks of this judge or unknown came after it" do
      denied = unknown(p: 0.95, answer: "deny")
      expect(trusts?(denied + by("q8", 19), judge("q8"))).to be false
      expect(trusts?(denied + by("q8", 20), judge("q8"))).to be true
      expect(trusts?(denied + by("q8", 10) + by("q4", 40), judge("q8"))).to be false
    end

    it "is not blocked by a known other judge's false allow, and is by its own behind 20 unknown allows" do
      expect(trusts?(by("q8", 5) + by("q4", p: 0.95, answer: "deny"), judge("q8"))).to be true
      expect(trusts?(by("q8", 5) + by("q8", p: 0.95, answer: "should_have_asked") + unknown(25), judge("q8"))).to be false
    end

    it "takes one reply name with two asked ids as two judges for trust, and as one for a block" do
      one = judge("fixed", asked: "q4")
      two = judge("fixed", asked: "q8")
      list = by("fixed", 5, asked: "q4")
      expect([trusts?(list, one), trusts?(list, two)]).to eq([true, false])
      denied = list + by("fixed", 5, asked: "q8") + by("fixed", asked: "q4", p: 0.95, answer: "deny")
      expect([trusts?(denied, one), trusts?(denied, two)]).to eq([false, false])
      # A line that names only the asked id (0.220.0's) blocks too.
      expect(trusts?(list + by("q4", p: 0.95, answer: "deny"), one)).to be false
    end

    it "summarises this judge's asks, and says how many are others'" do
      record = described_class.new(by("q8", 3) + by("q4", 2) + unknown(1), rule: "git-push", judge: judge("q8"))
      expect(record.summary).to include(asks: 3, labelled: 3)
      expect([record.clean(threshold: 0.8), record.others]).to eq([3, 3])
    end
  end

  it "ignores other rules' asks" do
    expect(record(asks(5) + asks(10, rule: "chi-config")).qualifies?(threshold: 0.8, min_record: 5)).to be true
    expect(record(asks(10, rule: "chi-config")).qualifies?(threshold: 0.8, min_record: 5)).to be false
  end

  it "summarises the rule's asks for a listing" do
    list = asks(3) + asks(1, answer: "allow_wide") + asks(1, p: 0.95, answer: "deny") +
           asks(1, answer: nil) + asks(1, p: nil, answer: "none") + asks(2, rule: "chi-config")
    expect(record(list).summary).to eq({ rule: "git-push", asks: 7, labelled: 6, allow_once: 3, allow_wide: 1,
                                         deny: 1, should_have_asked: 0, none: 1, no_label: 1, no_p: 1 })
  end

  describe "message approvals" do
    let(:gate) { { threshold: 0.8, min_record: 5 } }

    def by_message(count, **fields)
      asks(count, answer: nil).map { |entry| entry.merge("decision" => "auto", "via" => "message", "asked_p" => 0.97, **fields) }
    end

    it "count toward a clean record like an answered card" do
      expect(record(by_message(5)).qualifies?(**gate)).to be true
      expect(record(asks(3) + by_message(2)).clean(threshold: 0.8)).to eq(5)
      expect(record(asks(3) + by_message(2)).by_message(threshold: 0.8)).to eq(2)
    end

    it "count once per session and turn: one request is one decision of the user's" do
      of = ->(count, session, turn) { by_message(count, "session_id" => session, "turn_id" => turn) }
      list = of.call(5, "s1", "t1")
      expect(record(list).qualifies?(**gate)).to be false
      expect([record(list).clean(threshold: 0.8), record(list).by_message(threshold: 0.8)]).to eq([1, 1])
      more = list + of.call(2, "s1", "t2") + of.call(1, "s2", "t1") + asks(1)
      expect([record(more).clean(threshold: 0.8), record(more).by_message(threshold: 0.8)]).to eq([4, 3])
    end

    it "count one by one where a line names no turn" do
      expect(record(by_message(5, "session_id" => "s1")).clean(threshold: 0.8)).to eq(5)
      expect(record(by_message(5, "session_id" => "s1", "turn_id" => "")).clean(threshold: 0.8)).to eq(5)
    end

    it "one of a turn's marked should_have_asked is a false allow, whichever it is" do
      turn = by_message(3, "session_id" => "s1", "turn_id" => "t1")
      3.times do |index|
        list = turn.each_with_index.map { |entry, i| i == index ? entry.merge("answer" => "should_have_asked") : entry }
        expect(record(asks(5) + list).qualifies?(**gate)).to be false
      end
    end

    it "count for nothing under the threshold, or when no message approval let the call through" do
      expect(record(by_message(5, "p" => 0.7)).clean(threshold: 0.8)).to eq(0)
      expect(record(by_message(5, "decision" => "asked")).clean(threshold: 0.8)).to eq(0)
      plain = by_message(5).map { |entry| entry.except("via") }
      expect(record(plain).clean(threshold: 0.8)).to eq(0)
    end

    it "one marked should_have_asked is a false allow, and one labelled none counts for nothing" do
      wrong = record(by_message(5) + by_message(1, "answer" => "should_have_asked"))
      expect(wrong.qualifies?(**gate)).to be false
      expect(wrong.short?(**gate)).to be false
      expect(record(by_message(5, "answer" => "none")).clean(threshold: 0.8)).to eq(0)
    end

    it "count for the judge that scored them only" do
      mine = by_message(5, "model" => "a")
      expect(described_class.new(mine, rule: "git-push", judge: Samagotchi::AnsweredModel.of(asked: "a")).qualifies?(**gate)).to be true
      expect(described_class.new(mine, rule: "git-push", judge: Samagotchi::AnsweredModel.of(asked: "b")).qualifies?(**gate)).to be false
    end
  end

  describe "#short?" do
    let(:gate) { { threshold: 0.8, min_record: 5 } }

    it "is a record that only lacks clean allows" do
      expect(record([]).short?(**gate)).to be true
      expect(record(asks(4)).short?(**gate)).to be true
      expect(record(asks(5)).short?(**gate)).to be false
    end

    it "is not one with a false allow in its window" do
      expect(record(asks(2) + [ask(p: 0.95, answer: "deny")]).short?(**gate)).to be false
    end

    it "is not one whose judge is unknown" do
      unknown = described_class.new([], rule: "git-push", judge: Samagotchi::AnsweredModel.of(configured: "served"))
      expect(unknown.short?(**gate)).to be false
    end
  end
end
