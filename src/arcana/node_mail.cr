require "./node"

module Arcana
  module Node
    # The mail a node holds for a peer until the peer has it: a file per
    # message, `spool/<peer>/<time>-<id>.json` in the state directory,
    # the message's envelope as its sender signed it. On disk, never only
    # in memory, so a restart or crash loses none of it.
    module Spool
      def self.dir(peer : String, state : String = Node.state_dir) : String
        File.join(state, "spool", peer)
      end

      def self.add(peer : String, envelope : Envelope, state : String = Node.state_dir) : Nil
        d = dir(peer, state)
        Dir.mkdir_p(d)
        name = "#{Time.utc.to_unix_ms}-#{envelope.id || Random::Secure.hex(4)}.json"
        tmp = File.join(d, ".#{name}")
        File.write(tmp, envelope.to_json)
        File.rename(tmp, File.join(d, name))
      end

      # The files waiting for `peer`, oldest first.
      def self.waiting(peer : String, state : String = Node.state_dir) : Array(String)
        d = dir(peer, state)
        return [] of String unless Dir.exists?(d)
        Dir.children(d).reject(&.starts_with?('.')).sort.map { |n| File.join(d, n) }
      end
    end

    # A message a node carries to a peer: the sending node's name and the
    # message's envelope, its sender's signature in it.
    record MailRequest, node : String, envelope : JSON::Any do
      include JSON::Serializable
    end

    # The peer's answer: filed (or filed already), or refused and why. A
    # refusal is for good: the message goes back to its sender. A peer
    # that can't be reached, or fails otherwise, is tried again.
    record MailReply, node : String, ok : Bool, error : String? do
      include JSON::Serializable
    end

    # The subject as an outbound file's name has it (`Mail.topic_slug`).
    SUBJECT = /\A[a-z0-9._-]{0,80}\z/

    # Who a notice of mail a peer refused is from (a `#` sender: a
    # notice, not mail, which `done` removes).
    BOUNCE_FROM = "#node"

    class Runtime
      # Takes a message for a handle a peer hosts, holding it in that
      # peer's spool until the peer has it: {the peer's name, nil} once
      # held; {nil, nil} when no peer hosts the handle; {nil, why} when
      # it can't go. Only a handle this node hosts sends, signed with its
      # key if it has one, which is what the peer checks too.
      def forward(envelope : Envelope) : {String?, String?}
        to = envelope.to
        return {nil, nil} unless to.matches?(Mail::AGENT)
        at = Node.lists(@config, @dir).select { |_, l| l.handles.any?(&.handle.==(to)) }
        return {nil, nil} if at.empty?
        if at.size > 1
          keys = at.values.map { |l| l.handles.find!(&.handle.==(to)).key }.uniq
          unless keys.size == 1 && keys[0]
            return {nil, "#{to} is on nodes #{at.keys.sort.join(" and ")} as two projects: nothing is delivered to it"}
          end
        end
        # One project in two places: the newer listing
        peer = at.max_by { |_, l| l.at }[0]

        from = envelope.from
        own = list.find(&.handle.==(from)) || rescan.find(&.handle.==(from))
        return {nil, "#{from} isn't a handle node #{name} hosts, so it can't send to another node"} unless own
        if (k = own.key) && envelope.signer != k
          return {nil, "the message isn't signed with #{from}'s key"}
        end
        return {nil, "the message has no id"} unless envelope.id

        e = envelope
        e.verified = false
        Spool.add(peer, e, @dir)
        changed # the loop sends it now
        {peer, nil}
      end

      # Why `peer` couldn't be reached last time, or nil.
      def failing(peer : String) : String?
        @failing[peer]?
      end

      # Sends each peer the mail its spool holds, oldest first, but not
      # before a peer that couldn't be reached is due again (`RETRY_FIRST`,
      # doubling up to `RETRY_MOST`). Filed or refused, a message leaves
      # the spool; refused, it goes back to its sender (`bounce`).
      def flush(now : Time = Time.utc) : Nil
        @config.peers.each_value do |p|
          next if (t = @retry_at[p.name]?) && now < t
          Spool.waiting(p.name, @dir).each do |path|
            text = File.read(path) rescue next
            why, refused = send_mail(p, text)
            if why && !refused
              wait = @backoff[p.name]?.try { |b| {b * 2, RETRY_MOST}.min } || RETRY_FIRST
              @backoff[p.name] = wait
              @retry_at[p.name] = now + wait
              @log.try &.puts("Node: peer #{p.name}: #{why}; its mail waits") unless @failing[p.name]? == why
              @failing[p.name] = why
              break
            end
            @retry_at.delete(p.name)
            @backoff.delete(p.name)
            bounce(p, text, why) if why
            File.delete?(path)
          end
        end
      end

      # {nil, false} once `peer` has the message; {why, true} when it
      # refused it; {why, false} when it may take it later.
      private def send_mail(peer : Peer, text : String) : {String?, Bool}
        body = MailRequest.new(name, JSON.parse(text)).to_json
        reply, why = post(peer, MAIL_PATH, body)
        return {why, false} unless reply
        r = MailReply.from_json(reply)
        return {"it calls itself #{r.node}, not #{peer.name}", false} unless r.node == peer.name
        r.ok ? {nil, false} : {r.error || "it refused the message", true}
      rescue ex : JSON::ParseException | JSON::SerializableError
        {"its reply isn't a node's: #{ex.message}", false}
      end

      # Answers a peer's message: files it, or refuses it and says why.
      # A failure that may pass (a disk full) raises, so the peer tries
      # again.
      private def take_mail(peer : Peer, body : String) : String
        raw = MailRequest.from_json(body).envelope
        envelope = begin
          Envelope.from_json(raw)
        rescue ex : KeyError | TypeCastError | Time::Format::Error
          return MailReply.new(name, false, "it isn't a message: #{ex.message}").to_json
        end
        why = file_mail(peer, envelope)
        @mail_taken += 1 unless why
        MailReply.new(name, why.nil?, why).to_json
      end

      # Files a message from `peer`: into its project's inbox, as a
      # delivery on this machine would, telling its session; else to an
      # agent registered on the bus. Nil once filed (or filed before),
      # else why it is refused.
      private def file_mail(peer : Peer, e : Envelope) : String?
        from, to = e.from, e.to
        return "#{from} isn't a handle" unless from.matches?(Mail::AGENT)
        return "#{to} isn't a handle" unless to.matches?(Mail::AGENT)
        id = e.id || return "it has no id"
        return "its id isn't a message's" unless id.matches?(/\A[0-9a-f]{8,64}\z/)
        topic = e.subject
        return "its subject isn't one an outbound file's name has" unless topic.matches?(SUBJECT)
        text = e.payload.as_h?.try(&.["text"]?).try(&.as_s?) || return "it has no text"

        # The sender is one node `peer` hosts, signed with the key it lists
        listed = Node.lists(@config, @dir)[peer.name]?.try &.handles.find(&.handle.==(from))
        return "#{from} isn't on node #{peer.name}'s list as node #{name} has it" unless listed
        if (k = listed.key) && e.signer != k
          return "it isn't signed with #{from}'s key, as node #{peer.name} lists it"
        end

        map = Mail.ai_paths.empty? ? [] of {String?, String} : Mail.scan(Dir.current)
        dir, why = Mail.lookup(map, to)
        if dir
          return "node #{name} doesn't carry mail for its projects (its ai.carrier)" unless Mail.carries?
          inbox = File.join(dir, ".ai", "mail", "inbox")
          return "#{to} on node #{name} has no .ai/mail/inbox/" unless Mail.configured?(dir) && Dir.exists?(inbox)
          return nil if Mail.has_id?(inbox, id) || Mail.has_id?(File.join(dir, ".ai", "mail", "received"), id)
          t = e.timestamp.to_utc
          stamp = t.to_s("%Y%m%d-%H%M%SZ")
          inbox_name = "#{stamp}-#{from}--#{topic.empty? ? "" : "#{topic}-"}#{id}.md"
          re = e.re.try { |r| r if Mail.re_ok?(r) }
          m = Mail::Outgoing.new(from, to, topic, id, re, t.to_s("%Y-%m-%dT%H:%M:%SZ"), text, inbox_name)
          raise Error.new("couldn't write to #{to}'s inbox") unless Mail.write_hidden(inbox, inbox_name, Mail.inbox_text(m))
          Mail::Sessions.tell_project(dir, @log || IO::Memory.new)
          return nil
        end
        if (b = @bus) && b.has_mailbox?(to)
          e.verified = !listed.key.nil?
          return nil if b.send?(e)
        end
        # Two projects here with the address: the lookup says so
        return why if why && map.any? { |entry| entry[0] == to }
        "no project or agent on node #{name} has the address #{to}"
      end

      # Tells the sender of a message `peer` refused, by a notice in its
      # project's inbox, or in the log when it has none here.
      private def bounce(peer : Peer, text : String, why : String) : Nil
        e = Envelope.from_json(text) rescue return
        map = Mail.ai_paths.empty? ? [] of {String?, String} : Mail.scan(Dir.current)
        dir, _ = Mail.lookup(map, e.from)
        inbox = dir.try { |d| File.join(d, ".ai", "mail", "inbox") }
        unless dir && inbox && Mail.carries? && Dir.exists?(inbox)
          @log.try &.puts("Node: peer #{peer.name} refused #{e.from}'s message #{e.id} to #{e.to}: #{why}")
          return
        end
        now = Time.utc
        id = e.id || "00000000"
        name = "#{now.to_s("%Y%m%d-%H%M%SZ")}-#{BOUNCE_FROM}--undeliverable-#{id}.md"
        about = e.subject.empty? ? "" : " (#{e.subject})"
        message = "Node #{peer.name} refused your message #{id} to #{e.to}#{about}: #{why}.\n" \
                  "It won't be tried again; your copy is in .ai/mail/sent/.\n"
        m = Mail::Outgoing.new(BOUNCE_FROM, e.from, "undeliverable", id, nil, now.to_s("%Y-%m-%dT%H:%M:%SZ"), message, name)
        Mail.write_hidden(inbox, name, Mail.inbox_text(m))
        Mail::Sessions.tell_project(dir, @log || IO::Memory.new)
      end
    end
  end
end
