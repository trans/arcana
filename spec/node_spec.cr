require "./spec_helper"
require "file_utils"
require "socket"

# This machine's Arcana as a node of a federation: its config and key,
# `arcana node`, and two nodes exchanging the handles they host, each
# taking a list only from a listed peer.

private def free_port : Int32
  s = TCPServer.new("127.0.0.1", 0)
  port = s.local_address.port
  s.close
  port
end

# Two machines in one process: each a state directory, and projects
# under an `ai.path` (the person's git config, shared, as one person's
# machines would be configured alike).
private def two_machines(&)
  root = File.tempname("arcana-node-spec")
  saved = {"GIT_CONFIG_GLOBAL" => ENV["GIT_CONFIG_GLOBAL"]?}
  projects = File.join(root, "projects")
  Dir.mkdir_p(projects)
  File.write(File.join(root, "gitconfig"), "[ai]\n\tpath = #{projects}\n")
  ENV["GIT_CONFIG_GLOBAL"] = File.join(root, "gitconfig")
  begin
    yield root, projects
  ensure
    saved.each { |k, v| v ? (ENV[k] = v) : ENV.delete(k) }
    FileUtils.rm_rf(root)
  end
end

private def project(projects : String, handle : String, keyed : Bool = true) : String
  dir = File.join(projects, handle)
  Dir.mkdir_p(File.join(dir, ".ai", "mail", "inbox"))
  File.write(File.join(dir, ".ai", "config.yml"), "handle: #{handle}\n")
  Arcana::Key.generate.save(File.join(dir, ".ai", "arcana.key")) if keyed
  dir
end

private def node_cmd(dir : String) : {Int32, String, String}
  o = IO::Memory.new
  e = IO::Memory.new
  code = Arcana::Node::Command.run([] of String, o, e, dir)
  {code, o.to_s, e.to_s}
end

private def node_cmd(dir : String, *args : String) : {Int32, String, String}
  o = IO::Memory.new
  e = IO::Memory.new
  code = Arcana::Node::Command.run(args.to_a.map(&.as(String)), o, e, dir)
  {code, o.to_s, e.to_s}
end

# Makes `dir` node `name` listening on `port`, returning its public key.
private def make_node(dir : String, name : String, port : Int32) : String
  node_cmd(dir, "init", name, "--listen", "127.0.0.1:#{port}")[0].should eq(0)
  Arcana::Node.key(dir).public_key
end

describe Arcana::Node::Command do
  it "makes a machine a node, lists peers, and refuses what isn't one" do
    two_machines do |root, _|
      dir = File.join(root, "a")
      node_cmd(dir)[2].should contain("this machine isn't a node yet")
      node_cmd(dir, "init", "Laptop")[2].should contain("isn't a node's name")
      code, said, _ = node_cmd(dir, "init", "laptop")
      code.should eq(0)
      key = Arcana::Node.key(dir).public_key
      said.should contain("node laptop: key #{key}")
      File.info(File.join(dir, "node.key")).permissions.value.should eq(0o600)
      node_cmd(dir, "init", "other")[2].should contain("this machine is node laptop already")

      other = Arcana::Key.generate.public_key
      node_cmd(dir, "peer", "server", "ftp://x", other)[2].should contain("isn't an http:// URL")
      node_cmd(dir, "peer", "server", "http://h:1", "nope")[2].should contain("isn't a public key")
      node_cmd(dir, "peer", "server", "http://h:1", key)[2].should contain("that key is this node's own")
      node_cmd(dir, "peer", "laptop", "http://h:1", other)[2].should contain("this node's own name")
      node_cmd(dir, "peer", "server", "http://h:1", other)[1].should contain("listed peer server")
      node_cmd(dir, "peer", "spare", "http://h:2", other)[2].should contain("listed already, for server")

      shown = node_cmd(dir)[1]
      shown.should contain("node:   laptop")
      shown.should contain("listen: 127.0.0.1:19119")
      shown.should contain("server       http://h:1  (not heard from yet)")

      node_cmd(dir, "unpeer", "server")[0].should eq(0)
      node_cmd(dir)[1].should contain("peers:  none")
      node_cmd(dir, "unpeer", "server")[2].should contain("isn't a peer of this node")
    end
  end
end

describe Arcana::Node::Runtime do
  it "exchanges handle lists with a listed peer, both ways, and says which handles clash" do
    two_machines do |root, projects|
      project(projects, "alpha")
      project(projects, "beta", keyed: false)
      a, b = File.join(root, "a"), File.join(root, "b")
      pa, pb = free_port, free_port
      ka = make_node(a, "laptop", pa)
      kb = make_node(b, "server", pb)
      node_cmd(a, "peer", "server", "http://127.0.0.1:#{pb}", kb)
      node_cmd(b, "peer", "laptop", "http://127.0.0.1:#{pa}", ka)

      na = Arcana::Node::Runtime.load(a).not_nil!
      nb = Arcana::Node::Runtime.load(b).not_nil!
      na.log = nil
      nb.log = nil
      nb.start
      begin
        sleep 50.milliseconds
        na.exchange(na.config.peers["server"]).should be_nil
        # Each now has the other's list, kept on disk
        got = Arcana::Node.lists(nb.config, b)["laptop"]
        got.handles.map(&.handle).should eq(["@alpha", "@beta"])
        got.handles.find!(&.handle.==("@beta")).key.should be_nil
        Arcana::Node.lists(na.config, a)["server"].handles.size.should eq(2)

        # Both machines find the same projects here (one ai.path), so
        # every handle is on both nodes with the same key: one project
        said = node_cmd(a, "handles")[1]
        said.should contain("server (as of ")
        said.should contain("@alpha is on laptop and server with the same key: one project in two places")
        said.should contain("@beta is on laptop and server with different keys")
      ensure
        nb.stop
      end
    end
  end

  it "sends a list only when the peer lacks it, and otherwise just digests, at each heartbeat" do
    two_machines do |root, projects|
      project(projects, "alpha")
      a, b = File.join(root, "a"), File.join(root, "b")
      pa, pb = free_port, free_port
      ka = make_node(a, "laptop", pa)
      kb = make_node(b, "server", pb)
      node_cmd(a, "peer", "server", "http://127.0.0.1:#{pb}", kb)
      node_cmd(b, "peer", "laptop", "http://127.0.0.1:#{pa}", ka)
      na = Arcana::Node::Runtime.load(a).not_nil!
      nb = Arcana::Node::Runtime.load(b).not_nil!
      na.log = nil
      nb.log = nil
      nb.start
      begin
        sleep 50.milliseconds
        server = na.config.peers["server"]
        na.exchange(server).should be_nil
        {na.lists_taken, nb.lists_taken}.should eq({1, 1})

        # Nothing changed: digests only, both ways
        na.exchange(server).should be_nil
        {na.lists_taken, nb.lists_taken}.should eq({1, 1})

        # A project comes: laptop's list goes, server's doesn't come back
        project(projects, "gamma")
        na.rescan
        na.exchange(server).should be_nil
        {na.lists_taken, nb.lists_taken}.should eq({1, 2})
        Arcana::Node.lists(nb.config, b)["laptop"].handles.map(&.handle).should eq(["@alpha", "@gamma"])

        # server lost laptop's list: it says so, and gets it whole
        File.delete(File.join(b, "peers", "laptop.json"))
        na.exchange(server).should be_nil
        nb.lists_taken.should eq(3)

        # A turn calls a peer only when due: not now, but after a heartbeat
        asked = nb.requests
        na.tick
        nb.requests.should eq(asked)
        na.tick(Time.utc + Arcana::Node::HEARTBEAT)
        nb.requests.should eq(asked + 1)
        nb.lists_taken.should eq(3)
      ensure
        nb.stop
      end
    end
  end

  it "carries mail to a peer, filed in its project's inbox once, and bounces what the peer refuses" do
    two_machines do |root, projects|
      alpha = project(projects, "alpha")
      beta = project(projects, "beta")
      akey = Arcana::AgentConfig.load(alpha).key.not_nil!
      a, b = File.join(root, "a"), File.join(root, "b")
      pa, pb = free_port, free_port
      ka = make_node(a, "laptop", pa)
      kb = make_node(b, "server", pb)
      node_cmd(a, "peer", "server", "http://127.0.0.1:#{pb}", kb)
      node_cmd(b, "peer", "laptop", "http://127.0.0.1:#{pa}", ka)
      na = Arcana::Node::Runtime.load(a).not_nil!
      nb = Arcana::Node::Runtime.load(b).not_nil!
      na.log = nil
      nb.log = nil
      nb.start
      letter = ->(from : String, to : String, id : String) do
        Arcana::Envelope.new(from: from, to: to, subject: "hello-there", id: id,
          payload: JSON.parse(%({"text":"Hi.\\n"})))
      end
      inbox = ->(dir : String) { Dir.children(File.join(dir, ".ai", "mail", "inbox")).sort }
      begin
        sleep 50.milliseconds
        na.exchange(na.config.peers["server"]).should be_nil

        # Held for server, which hosts @beta (as each node here hosts both)
        na.forward(letter.call("@alpha", "@beta", "abcdef12").signed(akey)).should eq({"server", nil})
        Arcana::Node::Spool.waiting("server", a).size.should eq(1)
        node_cmd(a)[1].should contain("1 message waiting for it since")
        na.flush
        Arcana::Node::Spool.waiting("server", a).should be_empty
        nb.mail_taken.should eq(1)
        got = inbox.call(beta)
        got.size.should eq(1)
        got[0].should match(/\A\d{8}-\d{6}Z-@alpha--hello-there-abcdef12\.md\z/)
        text = File.read(File.join(beta, ".ai", "mail", "inbox", got[0]))
        text.should contain("From: @alpha\nTo: @beta\n")
        text.should contain("Subject: hello-there\nId: abcdef12\nVia: arcana\n\nHi.\n")

        # Sent again (a retry): filed once
        na.forward(letter.call("@alpha", "@beta", "abcdef12").signed(akey))
        na.flush
        inbox.call(beta).size.should eq(1)

        # What this node won't take
        na.forward(letter.call("@alpha", "@beta", "abcdef13")).should eq({nil, "the message isn't signed with @alpha's key"})
        na.forward(letter.call("@ghost", "@beta", "abcdef14"))[1].not_nil!.should contain("@ghost isn't a handle node laptop hosts")
        na.forward(letter.call("@alpha", "@nobody", "abcdef15")).should eq({nil, nil})

        # What server refuses goes back to its sender as a notice
        Arcana::Node::Spool.add("server", letter.call("@alpha", "@nobody", "abcdef16").signed(akey), a)
        forged = Arcana::Key.generate
        Arcana::Node::Spool.add("server", letter.call("@alpha", "@beta", "abcdef17").signed(forged), a)
        na.flush
        Arcana::Node::Spool.waiting("server", a).should be_empty
        notices = inbox.call(alpha)
        notices.size.should eq(2)
        notices.each(&.[17].should(eq('#')))
        said = notices.map { |n| File.read(File.join(alpha, ".ai", "mail", "inbox", n)) }.join
        said.should contain("Node server refused your message abcdef16 to @nobody (hello-there): no project or agent on node server has the address @nobody.")
        said.should contain("refused your message abcdef17 to @beta (hello-there): it isn't signed with @alpha's key, as node laptop lists it.")
        inbox.call(beta).size.should eq(1)
      ensure
        nb.stop
      end

      # server down: the mail waits, tried again only once due
      na.forward(letter.call("@alpha", "@beta", "abcdef18").signed(akey)).should eq({"server", nil})
      na.flush
      Arcana::Node::Spool.waiting("server", a).size.should eq(1)
      na.failing("server").not_nil!.should contain("can't reach it")
      nb = Arcana::Node::Runtime.load(b).not_nil!
      nb.log = nil
      nb.start
      begin
        sleep 50.milliseconds
        na.flush
        Arcana::Node::Spool.waiting("server", a).size.should eq(1)
        na.flush(Time.utc + Arcana::Node::RETRY_FIRST)
        Arcana::Node::Spool.waiting("server", a).should be_empty
        inbox.call(beta).size.should eq(2)
      ensure
        nb.stop
      end
    end
  end

  it "takes mail the bus has no mailbox for to the node, for the peer that hosts its address" do
    two_machines do |root, projects|
      alpha = project(projects, "alpha")
      project(projects, "beta")
      akey = Arcana::AgentConfig.load(alpha).key.not_nil!
      a, b = File.join(root, "a"), File.join(root, "b")
      pa, pb = free_port, free_port
      ka = make_node(a, "laptop", pa)
      kb = make_node(b, "server", pb)
      node_cmd(a, "peer", "server", "http://127.0.0.1:#{pb}", kb)
      node_cmd(b, "peer", "laptop", "http://127.0.0.1:#{pa}", ka)
      na = Arcana::Node::Runtime.load(a).not_nil!
      nb = Arcana::Node::Runtime.load(b).not_nil!
      na.log = nil
      nb.log = nil
      nb.start
      port = free_port
      server = Arcana::Server.new(Arcana::Bus.new, Arcana::Directory.new, host: "127.0.0.1", port: port)
      server.forwarder = ->(e : Arcana::Envelope) { na.forward(e) }
      server.start_in_background
      begin
        na.exchange(na.config.peers["server"]).should be_nil
        e = Arcana::Envelope.new(from: "@alpha", to: "@beta", subject: "hi", id: "0badcafe",
          payload: JSON.parse(%({"text":"Hi."}))).signed(akey)
        client = HTTP::Client.new("127.0.0.1", port)
        r = client.post("/deliver", headers: HTTP::Headers{"Content-Type" => "application/json"}, body: e.to_json)
        JSON.parse(r.body)["node"].should eq("server")
        Arcana::Node::Spool.waiting("server", a).size.should eq(1)

        r = client.post("/deliver", headers: HTTP::Headers{"Content-Type" => "application/json"},
          body: Arcana::Envelope.new(from: "@alpha", to: "@beta", id: "0badcaff", payload: JSON.parse(%({"text":"x"}))).to_json)
        r.status_code.should eq(404)
        r.body.should contain("isn't signed with @alpha's key")
      ensure
        server.stop
        nb.stop
      end
    end
  end

  it "is refused by a node that doesn't list it as a peer" do
    two_machines do |root, _|
      a, b = File.join(root, "a"), File.join(root, "b")
      pb = free_port
      make_node(a, "laptop", free_port)
      kb = make_node(b, "server", pb)
      node_cmd(a, "peer", "server", "http://127.0.0.1:#{pb}", kb)
      na = Arcana::Node::Runtime.load(a).not_nil!
      nb = Arcana::Node::Runtime.load(b).not_nil!
      na.log = nil
      nb.log = nil
      nb.start
      begin
        sleep 50.milliseconds
        na.exchange(na.config.peers["server"]).not_nil!.should contain("isn't the key of a peer of node server")
        Arcana::Node.lists(nb.config, b).should be_empty
      ensure
        nb.stop
      end
    end
  end

  it "answers only signed requests from peers, once each" do
    two_machines do |root, _|
      a, b = File.join(root, "a"), File.join(root, "b")
      pa, pb = free_port, free_port
      make_node(a, "laptop", pa)
      kb = make_node(b, "server", pb)
      node_cmd(b, "peer", "laptop", "http://127.0.0.1:#{pa}", Arcana::Node.key(a).public_key)
      node_cmd(a, "peer", "server", "http://127.0.0.1:#{pb}", Arcana::Key.generate.public_key)
      nb = Arcana::Node::Runtime.load(b).not_nil!
      nb.log = nil
      nb.start
      begin
        sleep 50.milliseconds
        client = HTTP::Client.new("127.0.0.1", pb)
        none = [] of Arcana::Node::Hosted
        body = Arcana::Node::Request.new("laptop", Arcana::Node.digest(none), nil, none).to_json
        r = client.post("/peer/handles", body: body)
        r.status_code.should eq(401)
        r.body.should contain("must be signed")

        bus = "127.0.0.1:#{pb}"
        headers = Arcana::Signing.sign_request(Arcana::Node.key(a), "POST", bus, "/peer/handles", body)
        r = client.post("/peer/handles", headers: headers, body: body)
        r.status_code.should eq(200)
        Arcana::Key.verify(kb, r.headers["Arcana-Signature"], Arcana::Node.reply_proof(headers["Arcana-Nonce"], r.body)).should be_true
        client.post("/peer/handles", headers: headers, body: body).body.should contain("seen already")

        lying = Arcana::Node::Request.new("other", Arcana::Node.digest(none), nil, none).to_json
        headers = Arcana::Signing.sign_request(Arcana::Node.key(a), "POST", bus, "/peer/handles", lying)
        client.post("/peer/handles", headers: headers, body: lying).body.should contain("listed here for laptop, not other")

        wrong = Arcana::Node::Request.new("laptop", "0000000000000000", nil, none).to_json
        headers = Arcana::Signing.sign_request(Arcana::Node.key(a), "POST", bus, "/peer/handles", wrong)
        client.post("/peer/handles", headers: headers, body: wrong).body.should contain("doesn't match its digest")

        client.get("/directory").status_code.should eq(404)

        # laptop listed server under another key, so it won't take the reply
        na = Arcana::Node::Runtime.load(a).not_nil!
        na.log = nil
        na.exchange(na.config.peers["server"]).not_nil!.should contain("signed with a key other than the one listed for it")
      ensure
        nb.stop
      end
    end
  end
end
