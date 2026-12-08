# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"
require "spec_helper"
require "support/participants_bundle"
require "samagotchi/share_command"
require "samagotchi/participants"
require "samagotchi/web/running"
require "samagotchi/web/public_url"
require_relative "support/remote_backend"
require_relative "support/invite_start"

# chi share: invite a participant to review a session, list them, revoke
# them, on this machine and through chi --remote (RemoteBackend.both).
RSpec.describe Samagotchi::ShareCommand, :participants_installed do
  include InviteStart

  let(:tmpdir) { Dir.mktmpdir("share") }
  let(:state_dir) { File.join(tmpdir, "samagotchi", "sessions") }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir)) }
  let(:session) { new_session }
  # An invite starts a session with no worker: the ids it started.
  let!(:started) { stub_invite_start }

  # No chi web of this machine's answers (a real one may run on the port).
  before do
    allow(Samagotchi::Web::InfoProbe).to receive(:call).and_return(:free)
    # This machine's own addresses: the LAN IP a probe answers must be one.
    allow(Socket).to receive(:ip_address_list).and_return([Addrinfo.ip("127.0.0.1"), Addrinfo.ip("192.0.2.5")])
  end

  after { FileUtils.rm_rf(tmpdir) }

  # A session to share (an older chi's review session by default: it is
  # shared as any session, warning included).
  def new_session(review: { "subjects" => ["plan.md"] })
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir, review: review).tap do |session|
      session.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(session.id, state_dir: state_dir))
    end
  end

  # What chi share printed on stderr besides the share warning every
  # invite prints (ShareTerms::WARNING).
  def other_err = err.string.lines.grep_v(/\Achi share: warning: \h{8}: a participant's turns act /).join

  it "prints the usage for no arguments and --help" do
    expect(described_class.new([], stdout: out, stderr: err).run).to eq(0)
    expect(out.string).to start_with("Usage: chi share ID --name NAME")
  end

  # Behind an auth proxy that names the signed-in user (X-Forwarded-Email):
  # this machine's config for the local backend, the remote's chi web's
  # public_url for the remote one.
  describe "bound links (--identity)" do
    let(:header) { "X-Forwarded-Email" }
    let(:public_url) { Samagotchi::Web::PublicUrl.from_config(url: "https://4567.pod.test", identity_header: header) }

    def run_with(access, *argv)
      described_class.new(argv, stdout: out, stderr: err, state_dir: state_dir, access: access, tty: false).run
    end

    shared_examples "binds links behind the proxy" do
      it "binds the link, says so, and lists it bound; no warning" do
        expect(run_with(access, session.id, "--name", "Alex", "--identity", "Alex@Corp.Test")).to eq(0), err.string
        grant = grants.list.first
        expect(grant.identity).to eq("alex@corp.test")
        expect(out.string.lines[0]).to end_with("· cap $2.00 · bound to alex@corp.test\n")
        expect(out.string.lines[1]).to match(%r{\Ahttps://4567\.pod\.test/#code=chc_\S+&s=#{session.id}$})
        expect(other_err).to eq("")

        out.truncate(0)
        out.rewind
        expect(run_with(access, "ls", session.id)).to eq(0)
        expect(out.string.lines[1].split(/\s{2,}/)[3]).to eq("alex@corp.test · bound")
        out.truncate(0)
        out.rewind
        run_with(access, "ls", "--format", "json")
        expect(JSON.parse(out.string).first).to include("identity" => "alex@corp.test")
      end

      it "warns when a link could be bound and isn't (decision B), naming the header" do
        expect(run_with(access, session.id, "--name", "Alex")).to eq(0), err.string
        expect(grants.list.first.identity).to be_nil
        warning = format(described_class::UNBOUND_WARNING, header: header)
        expect(other_err).to eq("chi share: warning: #{warning}\n")
        expect(warning).to include("--identity EMAIL")
      end
    end

    context "with this machine's config" do
      let(:access) { nil }

      before do
        allow(Samagotchi::Config).to receive(:get).and_call_original
        allow(Samagotchi::Config).to receive(:get).with("web.public_url").and_return(public_url.origin)
        allow(Samagotchi::Config).to receive(:get).with("web.proxy.identity_header").and_return(header)
      end

      it_behaves_like "binds links behind the proxy"
    end

    context "with a running chi web --tunnel's (web.json records its identity header)" do
      let(:access) { nil }

      before do
        running = Samagotchi::Web::Running.path(state_dir: state_dir)
        Samagotchi::Web::Running.record(port: 4999, path: running, public_url: public_url.origin, identity_header: header)
        allow(Samagotchi::Web::InfoProbe).to receive(:call).with("127.0.0.1", 4999, timeout: anything)
                                                           .and_return({ "app" => "chi-web", "pid" => Process.pid })
      end

      it_behaves_like "binds links behind the proxy"
    end

    context "through chi --remote, the remote's chi web behind its proxy" do
      let(:app) do
        Samagotchi::Web::App.new(manager: Samagotchi::SessionManager, state_dir: state_dir, bridge_wait_timeout: 0,
                                 lan: { ip: RemoteBackend::LAN_IP, token: RemoteBackend::TOKEN }, public_url: public_url,
                                 public_token: RemoteBackend::TOKEN)
      end
      let(:access) { RemoteBackend.access(state_dir: state_dir, app: app) }

      it_behaves_like "binds links behind the proxy"
    end

    it "never asks a remote chi web without bound grants (it would issue a link anyone could open)" do
      app = RemoteBackend.app(state_dir: state_dir)
      transport = RemoteBackend::RackTransport.new(app)
      old = lambda do |method, path, **opts|
        reply = transport.call(method, path, **opts)
        next reply unless path == "/api/info"

        json = reply.json.merge("features" => reply.json["features"] - ["bound_grants"], "version" => "0.119.0")
        Samagotchi::SessionAccess::HTTPTransport::Reply.of(200, JSON.generate(json))
      end
      access = Samagotchi::SessionAccess::Remote.new(RemoteBackend.entry, transport: old, sleeper: ->(_) {})

      expect { run_with(access, session.id, "--name", "Alex", "--identity", "alex@corp.test") }
        .to raise_error(Samagotchi::SessionAccess::RemoteTooOld, /remote studio runs chi 0\.119\.0, too old for this command/)
      expect(transport.requests.map(&:first)).not_to include(:post)
      expect(grants.list).to eq([])
    end
  end

  RemoteBackend.both(self) do
    def run(*argv, tty: false)
      described_class.new(argv, stdout: out, stderr: err, state_dir: state_dir, access: backend_access(state_dir), tty: tty).run
    end

    describe "chi share ID --name NAME" do
      it "invites them: one line, the link once, how to end it; only a digest is kept" do
        expect(run(session.id[0, 8], "--name", "Alex", "--expires", "3d")).to eq(0), err.string

        grant = grants.list(session_id: session.id).first
        lines = out.string.lines.map(&:chomp)
        expires = Time.iso8601(grant.expires_at).localtime.strftime("%Y-%m-%d %H:%M")
        expect(lines[0]).to eq("#{grant.id}  Alex (participant) · session #{session.id[0, 8]} · expires #{expires} · cap $2.00")
        token = lines[1][/token=(chp_[^#]+)#/, 1]
        expect(grants.lookup(token)&.id).to eq(grant.id)
        expect(lines[1]).to end_with("#s=#{session.id}")
        expect(lines[2]).to eq("(shown once: chi keeps only its digest; chi share revoke #{session.id[0, 8]} #{grant.id} ends it)")
        expect(Time.iso8601(grant.expires_at) - Time.iso8601(grant.created_at)).to eq(3 * 86_400)
        expect(File.read(grants.path)).not_to include(token)
      end

      it "warns, naming its tool outputs, that a participant's turns act; an older chi's review session alike" do
        session.review = nil
        session.messages = [{ role: "user", content: "go" }, { role: "tool_response", content: "out" },
                            { role: "tool", content: "out2" }]
        session.save(state_dir: state_dir)
        expect(run(session.id, "--name", "Alex")).to eq(0), err.string
        short = session.id[0, 8]
        expect(err.string).to eq("chi share: warning: #{Samagotchi::ShareTerms.of(session).warning}\n")
        expect(err.string).to include("#{short}: a participant's turns act").and include("(2 tool outputs so far)")
        expect(grants.list(session_id: session.id).last.role).to eq("participant")

        err.truncate(0)
        err.rewind
        session.review = { "subjects" => ["plan.md"] }
        session.save(state_dir: state_dir)
        expect(run(session.id, "--name", "Kim")).to eq(0), err.string
        expect(err.string).to include("#{short}: a participant's turns act")
        expect(grants.list(session_id: session.id).last.role).to eq("participant")
      end

      it "names the remote's LAN address in a remote's link" do
        skip "the local link is this machine's chi web's" unless backend == :remote

        run(session.id, "--name", "Alex")
        expect(out.string.lines[1]).to start_with("http://#{RemoteBackend::LAN_IP}:4567/?token=chp_")
        expect(out.string).not_to include("isn't on the LAN")
      end

      it "says when the link opens on that machine only (no LAN chi web)", local_only: "the probe is this machine's" do
        run(session.id, "--name", "Alex")
        expect(out.string.lines[1]).to start_with("http://127.0.0.1:4567/?token=chp_")
        expect(out.string).to include("chi web isn't on the LAN there (web.host: lan): this link opens on that machine only")
      end

      # Whatever answers on the port may be another user's listener: a LAN
      # address that isn't this machine's never goes into a link.
      it "doesn't name a LAN address the probe answers unless it is this machine's", local_only: "the probe is this machine's" do
        allow(Samagotchi::Web::InfoProbe).to receive(:call).and_return({ "app" => "chi-web", "lan" => "192.0.2.66" })

        run(session.id, "--name", "Alex")
        expect(out.string.lines[1]).to start_with("http://127.0.0.1:4567/?token=chp_")
        expect(out.string).not_to include("192.0.2.66")
        expect(out.string).to include("this link opens on that machine only")
      end

      it "names the port the running chi web recorded, not web.port's", local_only: "the probe is this machine's" do
        Samagotchi::Web::Running.record(port: 4999, path: Samagotchi::Web::Running.path(state_dir: state_dir))
        allow(Samagotchi::Web::InfoProbe).to receive(:call).with("127.0.0.1", 4999, timeout: anything)
                                                           .and_return({ "app" => "chi-web", "lan" => "192.0.2.5" })

        run(session.id, "--name", "Alex")
        expect(out.string.lines[1]).to start_with("http://192.0.2.5:4999/?token=chp_")
        expect(out.string).not_to include("isn't on the LAN")
      end

      # From this machine's config, never from what answers on the port (it
      # may be another user's listener).
      it "names this config's web.public_url behind a proxy, a one-time code in the fragment", local_only: "the probe is this machine's" do
        allow(Samagotchi::Config).to receive(:get).and_call_original
        allow(Samagotchi::Config).to receive(:get).with("web.public_url").and_return("https://4567.pod.test")
        allow(Samagotchi::Web::InfoProbe).to receive(:call)
          .and_return({ "app" => "chi-web", "lan" => "192.0.2.66", "public_url" => "https://evil.example" })

        run(session.id, "--name", "Alex")
        link = out.string.lines[1]
        expect(link).to match(%r{\Ahttps://4567\.pod\.test/#code=chc_\S+&s=#{session.id}$})
        token = out.string[/chp_[A-Za-z0-9_-]{43}/]
        expect(link).not_to include("chp_") if token
        code = link[/code=([^&]+)/, 1]
        expect(Samagotchi::Web::LinkCodes.for_grants(grants.path).redeem(code)&.first).to eq(:grant)
        expect(out.string).not_to include("isn't on the LAN")
      end

      # chi web --tunnel's public_url is no config's: the one its web.json
      # records, only while that same process answers on its port.
      it "names a running chi web --tunnel's recorded public_url while that chi web answers", local_only: "the probe is this machine's" do
        running = Samagotchi::Web::Running.path(state_dir: state_dir)
        Samagotchi::Web::Running.record(port: 4999, path: running, public_url: "https://chi-host.example-tailnet.ts.net")
        answer = { "app" => "chi-web", "pid" => Process.pid, "lan" => nil }
        allow(Samagotchi::Web::InfoProbe).to receive(:call).with("127.0.0.1", 4999, timeout: anything) { answer }

        run(session.id, "--name", "Alex")
        expect(out.string.lines[1]).to match(%r{\Ahttps://chi-host\.example-tailnet\.ts\.net/#code=chc_\S+&s=#{session.id}$})

        # Another process on the port (a reused pid, another state dir's chi web): today's link.
        answer = { "app" => "chi-web", "pid" => Process.pid + 1, "lan" => nil }
        out.truncate(0)
        out.rewind
        run(session.id, "--name", "Sam")
        expect(out.string.lines[1]).to start_with("http://127.0.0.1:4999/?token=chp_")
      end

      it "falls back to web.port when nothing answers on the recorded port", local_only: "the probe is this machine's" do
        Samagotchi::Web::Running.record(port: 4999, path: Samagotchi::Web::Running.path(state_dir: state_dir))
        allow(Samagotchi::Web::InfoProbe).to receive(:call).with("127.0.0.1", 4567, timeout: anything)
                                                           .and_return({ "app" => "chi-web", "lan" => "192.0.2.5" })

        run(session.id, "--name", "Alex")
        expect(out.string.lines[1]).to start_with("http://192.0.2.5:4567/?token=chp_")
      end

      it "prints a QR code at a terminal, and has no --agent" do
        expect(run(session.id, "--name", "Bot", tty: true)).to eq(0), err.string
        expect(out.string.lines.size).to be > 10
        expect(run(session.id, "--name", "Bot", "--agent")).to eq(2)
      end

      it "refuses usage errors (exit 2) and an unknown session (exit 1)" do
        expect(run(session.id)).to eq(2)
        expect(run(session.id, "--name", "A", "--expires", "40d")).to eq(2)
        expect(run(session.id, "--name", "A", "--expires", "soon")).to eq(2)
        expect(run(session.id, "--name", " [ ] ")).to eq(2)
        expect(run("ffffffff", "--name", "A")).to eq(1)
        expect(err.string.lines.map(&:chomp)).to eq([
          "chi share: --name NAME: who the link is for (see chi share --help)",
          "chi share: --expires takes Nh or Nd, 1h to 30d (e.g. 3d) (see chi share --help)",
          "chi share: --expires takes Nh or Nd, 1h to 30d (e.g. 3d) (see chi share --help)",
          "chi share: a participant needs a name (see chi share --help)",
          "chi share: no session ffffffff"
        ])
        expect(grants.list).to eq([])
      end

      it "takes --cap in dollars, and refuses one out of range" do
        expect(run(session.id, "--name", "Alex", "--cap", "5.5")).to eq(0), err.string
        expect(grants.list.first.spend_cap).to eq(5.5)
        expect(out.string.lines[0]).to end_with("· cap $5.50\n")
        expect(run(session.id, "--name", "Kim", "--cap", "1001")).to eq(2)
        expect(run(session.id, "--name", "Kim", "--cap", "lots")).to eq(2)
        expect(other_err.lines.map(&:chomp).uniq).to eq(["chi share: #{described_class::CAP_USAGE} (see chi share --help)"])
        expect(grants.list.size).to eq(1)
      end

      it "refuses --identity on a chi web with no proxy that names the user (the link would never open)" do
        expect(run(session.id, "--name", "Alex", "--identity", "alex@corp.test")).to eq(2)
        expect(err.string).to eq("chi share: #{Samagotchi::Grants::Unbindable.new.message} (see chi share --help)\n")
        expect(grants.list).to eq([])
      end

      it "refuses an --identity that isn't one address" do
        expect(run(session.id, "--name", "Alex", "--identity", "alex")).to eq(2)
        expect(err.string).to include(Samagotchi::Grants::BadIdentity.new.message)
        expect(grants.list).to eq([])
      end

      it "refuses an archived session, starting nothing" do
        Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
        expect(run(session.id, "--name", "A")).to eq(2)
        expect(err.string).to include("is archived: unarchive it to invite anyone")
        expect(started).to eq([])
      end

      it "starts a session with no worker, then prints today's lines" do
        expect(run(session.id, "--name", "Alex")).to eq(0), err.string
        expect(started).to eq([session.id])
        expect(out.string.lines[2]).to start_with("(shown once: chi keeps only its digest")
        expect(other_err).to eq("")
      end

      it "starts nothing for a session a worker runs" do
        stub_live_worker(session.id)
        expect(run(session.id, "--name", "Alex")).to eq(0), err.string
        expect(started).to eq([])
        expect(other_err).to eq("")
      end

      it "says once on stderr when the worker isn't up in time; the link stands" do
        stub_invite_start(up: false)
        expect(run(session.id, "--name", "Alex")).to eq(0), err.string
        expect(grants.list(session_id: session.id).size).to eq(1)
        expect(out.string.lines[2]).to start_with("(shown once: chi keeps only its digest")
        expect(other_err).to eq("chi share: #{format(Samagotchi::LaunchMode::BRIDGE_LATE, session.id)}\n")
      end

      it "invites to a session its terminal runs (chi scratch, a one-turn chi run), starting nothing, silently" do
        scratch = new_session.tap { |made| made.scratch = true }.tap { |made| made.save(state_dir: state_dir) }
        expect(run(scratch.id, "--name", "Alex")).to eq(0), err.string
        expect(started).to eq([])

        allow(Samagotchi::SessionManager).to receive(:resume_session).and_raise(Samagotchi::SessionManager::OwnedByTUI, session.id)
        expect(run(session.id, "--name", "Bo")).to eq(0), err.string
        expect(grants.list.map(&:name)).to contain_exactly("Alex", "Bo")
        expect(other_err).to eq("")
      end
    end

    describe "chi share ls" do
      it "lists one session's or every session's participants, never a token, as text or JSON" do
        a = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir)
        other = new_session
        Samagotchi::Participants.invite(grants, session_id: other.id, name: "Kim", state_dir: state_dir)

        expect(run("ls")).to eq(0), err.string
        lines = out.string.lines.map(&:rstrip)
        expect(lines[0].split(/\s{2,}/))
          .to eq(["SESSION", "PARTICIPANT", "NAME", "IDENTITY", "ROLE", "CREATED", "EXPIRES", "LAST USED", "CAP",
                  "STATE"])
        expect(lines.size).to eq(3)
        expect(lines[1].split(/\s{2,}/).values_at(0, 1, 2, 3, 4, 7, 8, 9))
          .to eq([session.id[0, 8], a.grant.id, "Alex", "-", "participant", "-", "$2.00", "active"])
        expect(out.string).not_to include(a.token)

        out.truncate(0)
        out.rewind
        expect(run("ls", session.id[0, 8], "--format", "json")).to eq(0)
        rows = JSON.parse(out.string)
        expect(rows.map { |row| row["name"] }).to eq(["Alex"])
        expect(rows.first["role"]).to eq("participant")
        expect(rows.first.keys).not_to include("digest", "token")
      end

      it "says when there are none" do
        expect(run("ls", session.id)).to eq(0)
        expect(out.string).to eq("no participants in #{session.id[0, 8]} (chi share #{session.id[0, 8]} --name NAME invites one)\n")
      end
    end

    # R2: an invite needs the participants bundle (ShareTerms); the links
    # there are still listed, capped and revoked.
    describe "without the participants bundle" do
      before { ParticipantsBundle.uninstall! }

      it "refuses an invite in ShareTerms' words (exit 1), issuing no link; ls, cap and revoke still work" do
        expect(run(session.id[0, 8], "--name", "Alex")).to eq(1)
        expect(err.string).to eq("chi share: #{Samagotchi::ShareTerms::NOT_INSTALLED_REFUSAL}\n")
        expect(out.string).to eq("")
        expect(grants.list).to eq([])

        a = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir)
        err.truncate(0)
        err.rewind
        expect(run("ls", session.id)).to eq(0)
        expect(out.string).to include("Alex")
        # This machine's line; a remote's sharing is that machine's to say (its invite refuses).
        expect(err.string).to eq(backend == :local ? "chi share ls: #{Samagotchi::ShareTerms::NOT_INSTALLED_REFUSAL}\n" : "")
        expect(run("cap", session.id, a.grant.id, "3")).to eq(0)
        expect(run("revoke", session.id, a.grant.id)).to eq(0)
        expect(out.string.lines.last).to eq("#{a.grant.id}  Alex  revoked\n")

        err.truncate(0)
        err.rewind
        expect(run("ls", session.id)).to eq(0)
        expect(err.string).to eq("")
      end
    end

    describe "chi share cap" do
      it "sets an active participant's cap, from their next turn; refuses another session's or a bad one" do
        a = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir)
        expect(run("cap", session.id[0, 8], a.grant.id, "$10")).to eq(0), err.string
        expect(out.string).to eq("#{a.grant.id}  Alex  cap $10.00\n")
        expect(grants.find(a.grant.id).spend_cap).to eq(10.0)
        expect(Samagotchi::Participants.read(session.id, state_dir: state_dir).first.cap).to eq(10.0)

        other = new_session
        expect(run("cap", other.id, a.grant.id, "3")).to eq(2)
        expect(run("cap", session.id, a.grant.id, "1001")).to eq(2)
        expect(run("cap", session.id, "alex", "3")).to eq(2)
        expect(err.string.lines.map(&:chomp)).to eq([
          "chi share cap: #{Samagotchi::Participants.no_participant(a.grant.id, other.id)} (see chi share cap --help)",
          "chi share cap: #{described_class::CAP_USAGE} (see chi share cap --help)",
          "chi share cap: not a participant: alex (chi share ls lists them) (see chi share cap --help)"
        ])
        expect(grants.find(a.grant.id).spend_cap).to eq(10.0)
      end
    end

    describe "chi share revoke" do
      it "revokes one participant, a session's, or every one with --all" do
        a = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir)
        Samagotchi::Participants.invite(grants, session_id: session.id, name: "Sam", state_dir: state_dir)
        other = new_session
        Samagotchi::Participants.invite(grants, session_id: other.id, name: "Kim", state_dir: state_dir)

        expect(run("revoke", session.id, a.grant.id)).to eq(0), err.string
        expect(out.string).to eq("#{a.grant.id}  Alex  revoked\n")
        expect(run("revoke", session.id[0, 8])).to eq(0)
        expect(out.string.lines.last).to end_with("Sam  revoked\n")
        expect(run("revoke", "--all")).to eq(0)
        expect(out.string.lines.last).to end_with("Kim  revoked\n")
        expect(run("revoke", "--all")).to eq(0)
        expect(out.string.lines.last).to eq("nothing to revoke\n")
        expect(grants.list.map { |g| g.state(grants.now) }.uniq).to eq([:revoked])
      end

      it "refuses a bad participant id or mixed arguments (exit 2)" do
        expect(run("revoke")).to eq(2)
        expect(run("revoke", session.id, "alex")).to eq(2)
        expect(run("revoke", session.id, "--all")).to eq(2)
        expect(err.string).to include("chi share revoke: not a participant: alex (chi share ls lists them)")
      end
    end
  end

  # L-P5: a grants store that doesn't read is refused in one line, exit 1,
  # and left as it was (never rewritten with only the new grant).
  describe "a grants store that can't be read" do
    it "refuses invite, ls and revoke in one line naming the file (exit 1), and keeps the file" do
      Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir)
      File.write(grants.path, "{ not json")
      allow(Samagotchi::Log).to receive(:warn)
      [["--name", "Sam"], ["ls", session.id], ["revoke", session.id]].each do |words|
        argv = words.first.start_with?("-") ? [session.id, *words] : words
        err.truncate(0)
        err.rewind
        expect(described_class.new(argv, stdout: out, stderr: err, state_dir: state_dir).run).to eq(1)
        expect(err.string.lines.size).to eq(1)
        expect(err.string).to include("#{grants.path} can't be read (not JSON): chi won't write over it")
      end
      expect(File.read(grants.path)).to eq("{ not json")
    end
  end

  describe "a participant's token through --remote" do
    it "is refused the owner's share routes in its one message (Dispatch prints it, exit 1)" do
      issued = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Bot", state_dir: state_dir)
      access = RemoteBackend.access(state_dir: state_dir, token: issued.token)
      expect { described_class.new(["ls", session.id], stdout: out, stderr: err, access: access).run }
        .to raise_error(Samagotchi::SessionAccess::NotPermitted,
                        "#{RemoteBackend.entry.label}: a participant can't do that: only the session's owner can")
    end
  end
end
