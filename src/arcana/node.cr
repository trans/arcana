require "digest/sha256"
require "http/client"
require "http/server"
require "json"
require "yaml"
require "./agent_config"
require "./mail"

module Arcana
  # This machine's Arcana as a node of a federation: a bus on each
  # machine, peering (`.ai/memory/federation.md` in the notes). A node has
  # a name, a key pair of its own (not a project's), and peers, each
  # listed by name, URL and public key, pinned by hand. Peers talk on a
  # listener of their own, apart from the local API, which stays behind
  # `LocalGuard`; every request there is signed with the calling node's
  # key, and every reply with the answering node's, so neither side
  # takes a handle list from anyone but a listed peer.
  #
  # Peers exchange the handles each hosts, with their projects' public
  # keys, each list only when the other side lacks it (`Runtime`), and
  # carry mail for each other's handles (`node_mail.cr`).
  #
  # Both files live in the state directory (`ARCANA_STATE_DIR`, by default
  # `~/.arcana`): the config, `node.yml`, and the key, `node.key`.
  #
  #   name: laptop
  #   listen: 127.0.0.1:19119
  #   peers:
  #     server:
  #       url: http://127.0.0.1:29119
  #       key: ed25519:...
  module Node
    NAME = /\A[a-z][a-z0-9-]*\z/

    # The port a node listens on for peers, unless its config says.
    PORT = 19119

    # How often a node rescans what it hosts (`ai.path`), sending its
    # list to its peers only when that changed.
    RESCAN = 60.seconds

    # How long a node lets a peer go unheard from before calling it with
    # just its list's digest, which also finds a peer come back.
    HEARTBEAT = 5.minutes

    # What a node signs over its reply to a peer's request.
    REPLY = "arcana-peer-reply-1"

    HANDLES_PATH = "/peer/handles"
    MAIL_PATH    = "/peer/mail"

    # How long a node waits before trying an unreachable peer's mail
    # again, at first and at most: doubling in between.
    RETRY_FIRST = 5.seconds
    RETRY_MOST  = 5.minutes

    def self.state_dir : String
      ENV["ARCANA_STATE_DIR"]?.presence || File.join(Path.home, ".arcana")
    end

    record Peer, name : String, url : String, key : String

    # The node's config, `node.yml`. A node without a name isn't one yet:
    # `arcana node init NAME` makes it one.
    class Config
      getter path : String
      property name : String?
      property listen : String?
      getter peers : Hash(String, Peer)

      def initialize(@path : String, @name : String? = nil, @listen : String? = nil,
                     @peers : Hash(String, Peer) = {} of String => Peer)
      end

      def self.load(dir : String = Node.state_dir) : Config
        path = File.join(dir, "node.yml")
        return new(path) unless File.exists?(path)
        y = YAML.parse(File.read(path))
        peers = {} of String => Peer
        y["peers"]?.try(&.as_h?).try &.each do |k, v|
          name = k.as_s
          url = v["url"]?.try(&.as_s?) || raise Error.new("#{path}: peer #{name} has no url")
          key = v["key"]?.try(&.as_s?) || raise Error.new("#{path}: peer #{name} has no key")
          peers[name] = Peer.new(name, url, key)
        end
        new(path, y["name"]?.try(&.as_s?), y["listen"]?.try(&.as_s?), peers)
      rescue ex : YAML::ParseException
        raise Error.new("#{path}: #{ex.message}")
      end

      def save : Nil
        Dir.mkdir_p(File.dirname(@path))
        text = String.build do |io|
          io << "# This machine's Arcana node: `arcana node help`\n"
          io << "name: " << @name << "\n" if @name
          io << "listen: " << @listen << "\n" if @listen
          unless @peers.empty?
            io << "peers:\n"
            @peers.keys.sort.each do |n|
              p = @peers[n]
              io << "  " << n << ":\n    url: " << p.url << "\n    key: " << p.key << "\n"
            end
          end
        end
        File.write(@path, text)
      end

      # The peer whose public key is `key`.
      def peer_by_key(key : String) : Peer?
        @peers.each_value.find { |p| p.key == key }
      end

      # The listener's host and port.
      def listen_at : {String, Int32}
        l = @listen || "127.0.0.1:#{PORT}"
        host, _, port = l.rpartition(':')
        host = "127.0.0.1" if host.empty?
        {host.lchop('[').rchop(']'), port.to_i? || PORT}
      end
    end

    def self.key(dir : String = state_dir) : Key
      Dir.mkdir_p(dir)
      Key.load_or_create(File.join(dir, "node.key"))
    end

    # A handle a node hosts, with its project's public key (nil when the
    # project has none yet).
    record Hosted, handle : String, key : String? do
      include JSON::Serializable
    end

    # The handles this node hosts: the projects found under `ai.path`
    # (the person's own git config), then the agents registered on its
    # bus, each handle once. A project's key is its `.ai/arcana.key`.
    def self.hosted(directory : Directory? = nil) : Array(Hosted)
      found = {} of String => Hosted
      unless Mail.ai_paths.empty?
        Mail.scan(Dir.current).each do |(address, dir)|
          next unless address && Mail.configured?(dir)
          next if found.has_key?(address)
          key = begin
            AgentConfig.load(dir).key.try(&.public_key)
          rescue
            nil
          end
          found[address] = Hosted.new(address, key)
        end
      end
      if d = directory
        d.list.each do |l|
          next unless l.kind.agent? && l.address.starts_with?('@') && !found.has_key?(l.address)
          found[l.address] = Hosted.new(l.address, d.key_for(l.address))
        end
      end
      found.values.sort_by(&.handle)
    end

    # A peer's handles as it last sent them, and when.
    struct List
      include JSON::Serializable
      getter node : String
      getter handles : Array(Hosted)
      getter at : Time

      def initialize(@node, @handles, @at = Time.utc)
      end
    end

    # The handle lists peers sent, kept as `peers/<name>.json` in the
    # state directory, so `arcana node handles` reads them without the
    # server.
    def self.save_list(list : List, dir : String = state_dir) : Nil
      d = File.join(dir, "peers")
      Dir.mkdir_p(d)
      tmp = File.join(d, ".#{list.node}.json.#{Process.pid}")
      File.write(tmp, list.to_json)
      File.rename(tmp, File.join(d, "#{list.node}.json"))
    end

    def self.lists(config : Config, dir : String = state_dir) : Hash(String, List)
      found = {} of String => List
      config.peers.each_key do |n|
        path = File.join(dir, "peers", "#{n}.json")
        next unless File.exists?(path)
        found[n] = List.from_json(File.read(path)) rescue next
      end
      found
    end

    # A handle more than one node hosts. With the same key on each, it is
    # one project in two places (a move in progress, or a copy left
    # behind); with different keys, two projects, and bare `@handle`
    # can't say which (federation.md, Same handle on two nodes).
    record Clash, handle : String, where : Array({String, String?}) do
      def same_project? : Bool
        keys = where.map(&.[1])
        !keys.includes?(nil) && keys.uniq.size == 1
      end
    end

    def self.clashes(own_name : String, own : Array(Hosted), lists : Hash(String, List)) : Array(Clash)
      by = {} of String => Array({String, String?})
      own.each { |h| (by[h.handle] ||= [] of {String, String?}) << {own_name, h.key} }
      lists.each { |n, l| l.handles.each { |h| (by[h.handle] ||= [] of {String, String?}) << {n, h.key} } }
      by.select { |_, w| w.size > 1 }.map { |h, w| Clash.new(h, w) }.sort_by(&.handle)
    end

    # -- The peer protocol ---------------------------------------------------

    # A list's digest: the first 16 hex digits of the SHA-256 of its
    # canonical JSON, so two nodes compare lists without sending them.
    def self.digest(handles : Array(Hosted)) : String
      items = handles.sort_by(&.handle).map do |h|
        JSON::Any.new({"handle" => JSON::Any.new(h.handle), "key" => JSON::Any.new(h.key)})
      end
      Digest::SHA256.hexdigest(Canonical.json(JSON::Any.new(items)))[0, 16]
    end

    # What a node sends a peer: its name, its list's digest, the digest
    # of the peer's list it holds (nil for none), and its list, when the
    # peer isn't known to hold it.
    record Request, node : String, digest : String, known : String?, handles : Array(Hosted)? do
      include JSON::Serializable
    end

    # What a peer answers: its name, its list's digest, whether it now
    # holds the caller's list, and its own list, when the caller's is out
    # of date.
    record Reply, node : String, digest : String, have : Bool, handles : Array(Hosted)? do
      include JSON::Serializable
    end

    def self.reply_proof(nonce : String, body : String) : String
      Canonical.json({
        "v"     => JSON::Any.new(REPLY),
        "nonce" => JSON::Any.new(nonce),
        "body"  => JSON::Any.new(Digest::SHA256.hexdigest(body)),
      })
    end

    # A running node: its config, key and what its peers last sent. The
    # listener answers peers; `exchange` calls them.
    #
    # A node sends its handle list only when a peer lacks it: when the
    # list changes (a registration on the bus, `changed`, or the rescan
    # of `ai.path` every `RESCAN` finding a project come or go), and when
    # a peer is first reached or reached again. Otherwise every
    # `HEARTBEAT` it sends just its list's digest, and the digest of the
    # peer's list it holds; each side sends its list only when the other's
    # digest says it's out of date.
    class Runtime
      getter config : Config
      getter key : Key
      getter dir : String
      property directory : Directory?
      property log : IO? = STDERR
      # Full lists this node has taken from peers, and peers' requests it
      # has answered, for the specs.
      getter lists_taken = 0
      getter requests = 0
      @nonces = Signing::Nonces.new
      @failing = {} of String => String
      @server : HTTP::Server?
      @list : Array(Hosted)?
      # Per peer: the digest of this node's list it last held, and when
      # it last answered.
      @sent = {} of String => String
      @answered = {} of String => Time
      @wake = Channel(Nil).new(1)
      # Per peer whose mail couldn't go: when to try again, and the wait
      # before that.
      @retry_at = {} of String => Time
      @backoff = {} of String => Time::Span
      # The bus, for mail from a peer to an agent registered here.
      property bus : Bus?
      # Messages this node has filed from peers, for the specs.
      getter mail_taken = 0

      def initialize(@config : Config, @key : Key, @dir : String = Node.state_dir, @directory : Directory? = nil)
      end

      # The runtime for this machine's node, or nil when it isn't one.
      def self.load(dir : String = Node.state_dir, directory : Directory? = nil) : Runtime?
        config = Config.load(dir)
        return nil unless config.name
        new(config, Node.key(dir), dir, directory)
      end

      def name : String
        @config.name.not_nil!
      end

      # This node's list, as last found (`rescan`).
      def list : Array(Hosted)
        @list || rescan
      end

      # Finds this node's handles afresh.
      def rescan : Array(Hosted)
        @list = Node.hosted(@directory)
      end

      # Listens for peers, in a fiber of its own.
      def start : Nil
        host, port = @config.listen_at
        server = HTTP::Server.new { |ctx| handle(ctx) }
        server.bind_tcp(host, port)
        @server = server
        spawn { server.listen }
      end

      def stop : Nil
        @server.try(&.close)
      end

      # Says something this node hosts may have changed (a registration),
      # so the loop rescans now rather than at its next turn.
      def changed : Nil
        select
        when @wake.send(nil)
        else
        end
      end

      # Rescans and brings each peer up to date that needs it, now and
      # then at each `rescan` (or sooner, on `changed`), in a fiber.
      def run(rescan_every : Time::Span = RESCAN) : Nil
        spawn do
          loop do
            begin
              tick
              flush
            rescue ex
              @log.try &.puts("Node: #{ex.message}")
            end
            wait = rescan_every
            @retry_at.each_value { |t| wait = {wait, {t - Time.utc, 10.milliseconds}.max}.min }
            select
            when @wake.receive
            when timeout(wait)
            end
          end
        end
      end

      # One turn: a peer is called when it lacks this node's list, when
      # it couldn't be reached last time, or when it hasn't answered for
      # a `HEARTBEAT`.
      def tick(now : Time = Time.utc) : Nil
        d = Node.digest(rescan)
        @config.peers.each_value do |p|
          heard = @answered[p.name]?
          due = @sent[p.name]? != d || @failing.has_key?(p.name) || heard.nil? || now - heard >= HEARTBEAT
          exchange(p) if due
        end
      end

      # Brings `peer` up to date with this node's list, and this node with
      # its: sends the list only if the peer isn't known to hold it, and
      # asks for the peer's only if the one held here is out of date. Nil
      # once done, else why not (said once on `log` until it works again).
      def exchange(peer : Peer) : String?
        own = list
        d = Node.digest(own)
        why = call(peer, own, d, full: @sent[peer.name]? != d)
        # It says it lacks the list after all (it lost it, say): once more, whole
        why = call(peer, own, d, full: true) if why == LACKS
        if why
          @log.try &.puts("Node: peer #{peer.name}: #{why}") unless @failing[peer.name]? == why
          @failing[peer.name] = why
        elsif @failing.delete(peer.name)
          @log.try &.puts("Node: peer #{peer.name}: reached again")
          @retry_at.delete(peer.name) # its mail goes now
          @backoff.delete(peer.name)
        end
        why
      end

      private LACKS = "it lacks this node's list"

      private def call(peer : Peer, own : Array(Hosted), d : String, full : Bool) : String?
        known = Node.lists(@config, @dir)[peer.name]?.try { |l| Node.digest(l.handles) }
        body = Request.new(name, d, known, full ? own : nil).to_json
        r, why = post(peer, HANDLES_PATH, body)
        unless r
          @sent.delete(peer.name) # it may come back without it
          return why
        end
        why = check_reply(peer, r, d)
        return why if why
        @answered[peer.name] = Time.utc
        nil
      end

      # Posts `body` to `peer`'s listener at `path`, signed with this
      # node's key: the reply's body once its signature shows it is
      # `peer`'s, else nil and why not.
      private def post(peer : Peer, path : String, body : String) : {String?, String?}
        uri = URI.parse(peer.url)
        bus = "#{uri.host}:#{uri.port || 80}"
        headers = Signing.sign_request(@key, "POST", bus, path, body)
        headers["Content-Type"] = "application/json"
        client = nil
        begin
          client = HTTP::Client.new(uri)
          client.connect_timeout = 5.seconds
          client.read_timeout = 10.seconds
          r = client.post(path, headers: headers, body: body)
          unless r.status.ok?
            said = (JSON.parse(r.body)["error"]?.try(&.as_s?) rescue nil) || r.status.to_s
            return {nil, "it refused this node: #{said}"}
          end
          sig = r.headers[Signing::SIGNATURE_HEADER]? || return {nil, "its reply isn't signed"}
          return {nil, "its reply is signed with a key other than the one listed for it"} unless r.headers[Signing::KEY_HEADER]? == peer.key
          return {nil, "its reply's signature doesn't match its key"} unless Key.verify(peer.key, sig, Node.reply_proof(headers[Signing::NONCE_HEADER], r.body))
          {r.body, nil}
        rescue ex : IO::Error | Socket::Error
          {nil, "can't reach it at #{peer.url}: #{ex.message}"}
        ensure
          client.try(&.close)
        end
      end

      private def check_reply(peer : Peer, body : String, d : String) : String?
        reply = Reply.from_json(body)
        return "it calls itself #{reply.node}, not #{peer.name}" unless reply.node == peer.name
        if handles = reply.handles
          return "its list doesn't match its digest" unless Node.digest(handles) == reply.digest
          Node.save_list(List.new(peer.name, handles), @dir)
          @lists_taken += 1
        end
        unless reply.have
          @sent.delete(peer.name)
          return LACKS
        end
        @sent[peer.name] = d
        nil
      rescue ex : JSON::ParseException | JSON::SerializableError
        "its reply isn't a node's: #{ex.message}"
      end

      # Answers a peer's request on the listener: only signed requests
      # from listed peers, each once, to the peer routes.
      def handle(ctx : HTTP::Server::Context) : Nil
        req = ctx.request
        unless req.method == "POST" && req.path.in?(HANDLES_PATH, MAIL_PATH)
          return refuse(ctx, :not_found, "a node's listener answers only its peers' #{HANDLES_PATH} and #{MAIL_PATH}")
        end
        body = req.body.try(&.gets_to_end) || ""
        host = req.headers["Host"]? || ""
        signed = begin
          Signing.signed_request(req.headers, "POST", host, req.resource, body)
        rescue ex : Error
          return refuse(ctx, :unauthorized, ex.message)
        end
        return refuse(ctx, :unauthorized, "a request to a node must be signed with its peer's node key") unless signed
        peer = @config.peer_by_key(signed.key) ||
               return refuse(ctx, :forbidden, "#{signed.key} isn't the key of a peer of node #{name}")
        return refuse(ctx, :unauthorized, "that request was seen already") unless @nonces.fresh?(signed.nonce)
        @requests += 1
        claimed = JSON.parse(body)["node"]?.try(&.as_s?)
        unless claimed == peer.name
          return refuse(ctx, :forbidden, "that key is listed here for #{peer.name}, not #{claimed}")
        end
        if @failing.delete(peer.name)
          @log.try &.puts("Node: peer #{peer.name}: reached again")
          @retry_at.delete(peer.name)
          @backoff.delete(peer.name)
        end
        answer = req.path == MAIL_PATH ? take_mail(peer, body) : answer_handles(peer, body)
        ctx.response.content_type = "application/json"
        ctx.response.headers[Signing::KEY_HEADER] = @key.public_key
        ctx.response.headers[Signing::SIGNATURE_HEADER] = @key.sign(Node.reply_proof(signed.nonce, answer))
        ctx.response.print answer
      rescue ex : Refused
        refuse(ctx, :bad_request, ex.message)
      rescue ex : Error
        refuse(ctx, :service_unavailable, ex.message)
      rescue ex : JSON::ParseException | JSON::SerializableError | TypeCastError | KeyError
        refuse(ctx, :bad_request, "not a node's request: #{ex.message}")
      end

      # The reply to a peer's handle list request.
      private def answer_handles(peer : Peer, body : String) : String
        q = Request.from_json(body)
        if handles = q.handles
          raise Refused.new("that list doesn't match its digest") unless Node.digest(handles) == q.digest
          Node.save_list(List.new(peer.name, handles), @dir)
          @lists_taken += 1
        end
        held = Node.lists(@config, @dir)[peer.name]?
        have = !held.nil? && Node.digest(held.handles) == q.digest
        own = list
        d = Node.digest(own)
        Reply.new(name, d, have, q.known == d ? nil : own).to_json
      end

      # A request refused as malformed (400, unsigned).
      class Refused < Exception; end

      private def refuse(ctx : HTTP::Server::Context, status : HTTP::Status, message : String?) : Nil
        ctx.response.status = status
        ctx.response.content_type = "application/json"
        ctx.response.print({error: message}.to_json)
      end
    end

    # `arcana node <command>`: make this machine a node, list its peers,
    # and show the handles each node hosts.
    module Command
      USAGE = <<-USAGE
        arcana node: this machine's Arcana as a node, peering with others

          arcana node                  this node: its name, key, listener and peers
          arcana node init NAME [--listen HOST:PORT]
                                       make this machine a node named NAME (lowercase
                                       letters, digits and -, chosen by you, not the host
                                       name: it shows in mail records); peers reach it at
                                       HOST:PORT (default 127.0.0.1:19119, this machine only)
          arcana node peer NAME URL KEY
                                       list a peer: its name, its listener's URL, and its
                                       key, as `arcana node` prints it there
          arcana node unpeer NAME      stop listing a peer
          arcana node handles          the handles this node and each peer host, and any
                                       handle on two nodes

        The config is node.yml and the key node.key, in ARCANA_STATE_DIR (by
        default ~/.arcana). A running server reads them at its start.
        USAGE

      class Die < Exception; end

      def self.run(args : Array(String), output : IO = STDOUT, error : IO = STDERR, dir : String = Node.state_dir) : Int32
        case args[0]?
        when nil, "show" then show(dir, output)
        when "init"      then init(args[1..], dir, output)
        when "peer"      then peer(args[1..], dir, output)
        when "unpeer"    then unpeer(args[1..], dir, output)
        when "handles"   then handles(dir, output)
        when "help", "-h", "--help"
          output.puts USAGE
          0
        else
          error.puts USAGE
          1
        end
      rescue ex : Die | Error
        error.puts "arcana node: #{ex.message}"
        1
      end

      private def self.die(message : String) : NoReturn
        raise Die.new(message)
      end

      private def self.named(dir : String) : Config
        c = Config.load(dir)
        die "this machine isn't a node yet: arcana node init NAME" unless c.name
        c
      end

      private def self.show(dir : String, output : IO) : Int32
        c = named(dir)
        host, port = c.listen_at
        lists = Node.lists(c, dir)
        output.puts "node:   #{c.name}"
        output.puts "key:    #{Node.key(dir).public_key}"
        output.puts "listen: #{host}:#{port}"
        if c.peers.empty?
          output.puts "peers:  none (arcana node peer NAME URL KEY)"
        else
          output.puts "peers:"
          c.peers.keys.sort.each do |n|
            p = c.peers[n]
            heard = lists[n]?.try { |l| "heard from #{l.at.to_s("%Y-%m-%d %H:%M:%SZ")}, #{l.handles.size} handle#{l.handles.size == 1 ? "" : "s"}" } || "not heard from yet"
            waiting = Spool.waiting(n, dir)
            unless waiting.empty?
              since = Time.unix_ms(File.basename(waiting.first).split('-', 2)[0].to_i64? || 0)
              heard += "; #{waiting.size} message#{waiting.size == 1 ? "" : "s"} waiting for it since #{since.to_s("%Y-%m-%d %H:%M:%SZ")}"
            end
            output.puts "  %-12s %s  (%s)" % {n, p.url, heard}
          end
        end
        0
      end

      private def self.init(args : Array(String), dir : String, output : IO) : Int32
        name = nil
        listen = nil
        i = 0
        while i < args.size
          a = args[i]
          if a == "--listen"
            listen = args[i + 1]? || die("--listen takes HOST:PORT")
            i += 1
          elsif a.starts_with?("--listen=")
            listen = a.lchop("--listen=")
          else
            name = a
          end
          i += 1
        end
        die "usage: arcana node init NAME [--listen HOST:PORT]" unless name
        die "#{name} isn't a node's name: lowercase letters, digits and -, starting with a letter" unless name.matches?(NAME)
        if l = listen
          _, colon, port = l.rpartition(':')
          die "--listen takes HOST:PORT" if colon.empty? || !port.to_i?
        end
        c = Config.load(dir)
        if (old = c.name) && old != name
          die "this machine is node #{old} already (edit #{c.path} to rename it, and tell its peers)"
        end
        die "#{name} is listed as a peer of this node" if c.peers.has_key?(name)
        c.name = name
        c.listen = listen if listen
        c.save
        output.puts "node #{name}: key #{Node.key(dir).public_key}"
        output.puts "Give each peer this name, this machine's URL and that key (arcana node peer); restart the server to listen."
        0
      end

      private def self.peer(args : Array(String), dir : String, output : IO) : Int32
        die "usage: arcana node peer NAME URL KEY" unless args.size == 3
        name, url, key = args
        c = named(dir)
        die "#{name} isn't a node's name" unless name.matches?(NAME)
        die "#{name} is this node's own name" if name == c.name
        uri = URI.parse(url)
        die "#{url} isn't an http:// URL with a host" unless uri.scheme.in?("http", "https") && uri.host.presence
        die "#{key} isn't a public key (ed25519:...)" unless Key.valid_public_key?(key)
        die "that key is this node's own" if key == Node.key(dir).public_key
        if (other = c.peer_by_key(key)) && other.name != name
          die "that key is listed already, for #{other.name}"
        end
        replaced = c.peers.has_key?(name)
        c.peers[name] = Peer.new(name, url, key)
        c.save
        output.puts "#{replaced ? "changed" : "listed"} peer #{name}: #{url}; restart the server to reach it"
        0
      end

      private def self.unpeer(args : Array(String), dir : String, output : IO) : Int32
        die "usage: arcana node unpeer NAME" unless args.size == 1
        c = named(dir)
        die "#{args[0]} isn't a peer of this node" unless c.peers.delete(args[0])
        c.save
        File.delete?(File.join(dir, "peers", "#{args[0]}.json"))
        output.puts "no longer listing peer #{args[0]}"
        0
      end

      private def self.handles(dir : String, output : IO) : Int32
        c = named(dir)
        own = Node.hosted
        lists = Node.lists(c, dir)
        output.puts "#{c.name} (this node):"
        output.puts "  (none: ai.path finds no projects)" if own.empty?
        own.each { |h| output.puts "  #{h.handle}#{h.key ? "" : "  (no key yet)"}" }
        c.peers.keys.sort.each do |n|
          if l = lists[n]?
            output.puts "#{n} (as of #{l.at.to_s("%Y-%m-%d %H:%M:%SZ")}):"
            output.puts "  (none)" if l.handles.empty?
            l.handles.each { |h| output.puts "  #{h.handle}#{h.key ? "" : "  (no key yet)"}" }
          else
            output.puts "#{n}: not heard from yet"
          end
        end
        Node.clashes(c.name.not_nil!, own, lists).each do |x|
          nodes = x.where.map(&.[0]).join(" and ")
          if x.same_project?
            output.puts "#{x.handle} is on #{nodes} with the same key: one project in two places (moving, or a copy left behind)"
          else
            output.puts "#{x.handle} is on #{nodes} with different keys: two projects, so bare #{x.handle} can't say which"
          end
        end
        0
      end
    end
  end
end
