require "set"
require "./mail"

module Arcana
  module Mail
    # `arcana mail <command>`: `dot-ai mail`'s commands, for a machine
    # whose carrier is Arcana. dot-ai hands it the carrier's (`deliver`,
    # `topic`, `read`, `receipts`); the agent's own (`send`, `draft`,
    # `done`, `rm`) are here too, so a machine needs no dot-ai. Each
    # prints what dot-ai's does, naming `arcana mail` where dot-ai's names
    # `dot-ai mail`.
    module Command
      USAGE = <<-USAGE
        arcana mail: .ai/ mail between the projects on this machine, with
        Arcana as its carrier (git config --global ai.carrier arcana)

          arcana mail send ADDRESS TOPIC [--re ID] [DIR] <MESSAGE
                                       send MESSAGE (standard input) to ADDRESS, @handle
                                       or '#topic', about TOPIC (a few words); --re: the
                                       id of the message it answers, or #topic:N
          arcana mail draft ADDRESS TOPIC [--re ID] [--why WHY] [--by WHO] [DIR] <MESSAGE
                                       the same, kept in .ai/mail/drafts/ instead: --why
                                       it waits on the user, or --by the helper who wrote it
          arcana mail send NAME        send a draft (once the user approves, or the lead
                                       has reviewed it)
          arcana mail done NAME...     file messages dealt with under .ai/mail/received/
          arcana mail rm NAME...       remove messages from the inbox (or drafts)
                                       without filing them
          arcana mail deliver [DIR]    deliver the outbox of the project at or above DIR
          arcana mail check [DIR]      list its inbox, oldest first (exit 1 when empty)
          arcana mail topic [TOPIC DESCRIPTION]
                                       make a topic, or list them all
          arcana mail read TOPIC [--after N] [DIR]
                                       the posts after this project's place in TOPIC,
                                       or after post N, and move the place on
          arcana mail receipts [DIR]   the mail this project sent that has been read
                                       since last asked, a line each (@oyl read NAME)
          arcana mail find [ADDRESS]   where ADDRESS's project is, or every project found

        A topic is written '#name' (quoted: the shell takes a bare # as a comment)
        or just name. NAME is a message's file name, its path, or its id.
        USAGE

      class Die < Exception; end

      # Returns the process exit code.
      def self.run(args : Array(String), output : IO = STDOUT, error : IO = STDERR, input : IO = STDIN) : Int32
        rest = args[1..]? || [] of String
        unless {"help", "-h", "--help", nil}.includes?(args[0]?)
          Mail.repo_settings(".").each { |l| error.puts "arcana mail: #{l}" }
        end
        case args[0]?
        when "send"     then send(rest, input, output, error)
        when "draft"    then compose("draft", rest, input, output, error)
        when "done"     then done(rest, output, error)
        when "rm"       then rm(rest, output, error)
        when "deliver"  then deliver(rest, output, error)
        when "check"    then check(rest, output)
        when "topic"    then topic(rest, output)
        when "read"     then read(rest, output)
        when "receipts" then receipts(rest, output)
        when "find"     then find(rest, output, error)
        when "help", "-h", "--help", nil
          output.puts USAGE
          0
        else
          error.puts USAGE
          1
        end
      rescue ex : Die
        error.puts "arcana mail: #{ex.message}"
        1
      end

      private def self.die(message : String) : NoReturn
        raise Die.new(message)
      end

      # Under any other carrier, Arcana stays out of mail.
      private def self.only_ours : Nil
        c = Mail.carrier
        die "this person's carrier is #{c} (git config ai.carrier), so Arcana stays out of mail" unless c == NAME
      end

      private def self.root_of(dir : String) : String
        Mail.project_root(dir) || die("no .ai/ at or above #{dir}")
      end

      private def self.deliver(args : Array(String), output : IO, error : IO) : Int32
        only_ours
        deliver_root(root_of(args[0]? || "."), output, error)
      end

      private def self.deliver_root(root : String, output : IO, error : IO) : Int32
        buffer = IO::Memory.new
        Mail.deliver(root, buffer, error)
        text = buffer.to_s
        output.print(text.empty? ? "nothing in the outbox\n" : text)
        text.lines.any? { |l| l.starts_with?("error: ") || l.starts_with?("left in the outbox: ") } ? 1 : 0
      end

      # `send NAME` sends a draft; `send ADDRESS TOPIC ...` a new message.
      private def self.send(args : Array(String), input : IO, output : IO, error : IO) : Int32
        if args.size == 1 && !args[0].starts_with?('@') && !args[0].starts_with?('#') && !args[0].starts_with?('-')
          send_draft(args[0], output, error)
        else
          compose("send", args, input, output, error)
        end
      end

      # Writes a message, read from `input`, to the outbox (`mode` send)
      # or drafts (`mode` draft), then delivers what it sent.
      private def self.compose(mode : String, args : Array(String), input : IO, output : IO, error : IO) : Int32
        only_ours
        draft = mode == "draft"
        to = topic = re = why = by = nil
        dir = "."
        i = 0
        while i < args.size
          a = args[i]
          flag, eq, value = a.partition('=')
          if {"--re", "--why", "--by"}.includes?(flag)
            die "#{a} is for a draft: arcana mail draft" if flag != "--re" && !draft
            unless eq == "="
              value = args[i + 1]? || ""
              i += 1
            end
            case flag
            when "--re"  then re = value
            when "--why" then why = value
            else              by = value
            end
          elsif to.nil?
            to = a
          elsif topic.nil?
            topic = a
          else
            dir = a
          end
          i += 1
        end
        unless to && topic && !to.empty? && !topic.empty?
          die draft ? "usage: arcana mail draft ADDRESS TOPIC [--re ID] [--why WHY] [--by WHO] [DIR] <MESSAGE" : "usage: arcana mail send ADDRESS TOPIC [--re ID] [DIR] <MESSAGE, or arcana mail send NAME for a draft"
        end
        if to.starts_with?('#')
          die "#{to} isn't a topic's address" unless Mail.topic_ok?(to.lchop('#'))
        else
          to = "@#{to.lchop('@')}"
          die "#{to} isn't an address" unless to.matches?(AGENT)
        end
        slug = Mail.topic_slug(topic)
        die "TOPIC says what the message is about, in a few words" if slug.empty?
        die "--re takes the id of the message it answers (its Id: line), or a topic's post (#topic:N)" if re && !re.empty? && !Mail.re_ok?(re)
        why = Mail.one_line(why || "")
        by = Mail.one_line(by || "")
        root = root_of(dir)
        die "the message goes on standard input" if input.is_a?(IO::FileDescriptor) && input.tty?
        message = input.gets_to_end
        die "the message is empty" if message.strip.empty?
        message += "\n" unless message.ends_with?('\n')
        mail = File.join(root, ".ai", "mail")
        box = File.join(mail, draft ? "drafts" : "outbox")
        Dir.mkdir_p(box) rescue die("couldn't make #{box}")
        # A name no message of this project's has yet
        name = nil
        3.times do |try|
          sleep 1.second if try > 0
          n = "#{Time.utc.to_s("%Y%m%d-%H%M%SZ")}-#{to}--#{slug}.md"
          unless {"drafts", "outbox", "sent"}.any? { |b| File.exists?(File.join(mail, b, n)) }
            name = n
            break
          end
        end
        die "couldn't find a name for it in #{box}" unless name
        text = String.build do |io|
          io << "By: " << by << "\n" unless by.empty?
          io << "Held: " << why << "\n" unless why.empty?
          io << "Re: " << re << "\n" if re && !re.empty?
          io << "\n" unless by.empty? && why.empty? && (re.nil? || re.empty?)
          io << message
        end
        die "couldn't write #{box}/#{name}" unless Mail.write_hidden(box, name, text)
        if !draft
          deliver_root(root, output, error)
        elsif !by.empty?
          output.puts "drafted: #{name}, in .ai/mail/drafts/, for the lead to review and send (arcana mail send #{name})"
          0
        else
          output.puts "drafted: #{name}, in .ai/mail/drafts/: tell the user; once they approve, arcana mail send #{name}"
          0
        end
      end

      # Sends the draft `arg`: moves it to the outbox without its `Held:`
      # line (a `By:` line stays: it's the record), and delivers.
      private def self.send_draft(arg : String, output : IO, error : IO) : Int32
        only_ours
        f = Mail.mail_file("drafts", arg) ||
            die("no draft #{arg} in .ai/mail/drafts/ (a new message takes an address and a topic: arcana mail send ADDRESS TOPIC)")
        name = File.basename(f)
        mail = File.dirname(File.dirname(f))
        box = File.join(mail, "outbox")
        die "#{name} is in the outbox already" if File.exists?(File.join(box, name))
        header, body = Mail.layout(File.read(f))
        header = header.reject(&.starts_with?("Held: "))
        text = header.empty? ? body : "#{header.join}\n#{body}"
        Dir.mkdir_p(box) rescue nil
        die "couldn't move #{name} to the outbox" unless Mail.write_hidden(box, name, text)
        File.delete(f)
        deliver_root(File.dirname(File.dirname(mail)), output, error)
      end

      private def self.done(args : Array(String), output : IO, error : IO) : Int32
        only_ours
        die "usage: arcana mail done NAME..." if args.empty?
        ok = 0
        args.each do |a|
          unless f = Mail.mail_file("inbox", a)
            error.puts "arcana mail: no message #{a} in .ai/mail/inbox/"
            ok = 1
            next
          end
          name = File.basename(f)
          received = File.join(File.dirname(File.dirname(f)), "received")
          if Mail.notice?(name)
            File.delete(f)
            output.puts "removed: #{name}: a notice from a topic isn't filed"
          elsif File.exists?(File.join(received, name))
            File.delete(f)
            output.puts "removed: #{name}: it was filed already"
          else
            begin
              Dir.mkdir_p(received)
              File.rename(f, File.join(received, name))
              output.puts "filed: .ai/mail/received/#{name}: commit it with the notes it went into"
            rescue
              error.puts "arcana mail: couldn't move #{name} to #{received}/"
              ok = 1
            end
          end
        end
        ok
      end

      private def self.rm(args : Array(String), output : IO, error : IO) : Int32
        only_ours
        die "usage: arcana mail rm NAME..." if args.empty?
        ok = 0
        args.each do |a|
          if f = Mail.mail_file("inbox", a)
            name = File.basename(f)
            File.delete(f)
            output.puts Mail.notice?(name) ? "removed: #{name}" : "removed: #{name}, not filed: its sender's receipt says so"
          elsif f = Mail.mail_file("drafts", a)
            File.delete(f)
            output.puts "removed: #{File.basename(f)} from .ai/mail/drafts/: never sent"
          else
            error.puts "arcana mail: no message #{a} in .ai/mail/inbox/ or .ai/mail/drafts/"
            ok = 1
          end
        end
        ok
      end

      private def self.check(args : Array(String), output : IO) : Int32
        dir = args[0]? || "."
        root = root_of(dir)
        die "#{root} has no .ai/mail/inbox/" unless Dir.exists?(File.join(root, ".ai", "mail", "inbox"))
        list = Mail.inbox(root)
        return 1 if list.empty?
        list.each { |n| output.puts n }
        0
      end

      private def self.topic(args : Array(String), output : IO) : Int32
        only_ours
        here = Mail.project_root(".") || (File.realpath(".") rescue Dir.current)
        home, why = Mail.topic_home(here)
        die why.not_nil! unless home
        name = args[0]?
        if name.nil? || name.empty?
          dirs = Dir.exists?(home) ? Dir.children(home).reject(&.starts_with?('.')).select { |d| Dir.exists?(File.join(home, d)) }.sort : [] of String
          output.puts "no topics yet (they are kept in #{home})" if dirs.empty?
          dirs.each do |d|
            last = Mail.posts_after(File.join(home, d), 0).last?
            output.puts "%-24s %6s posts  %s" % {"##{d}", last ? Mail.post_number(last) : 0, description(File.join(home, d))}
          end
          return 0
        end
        t = name.lchop('#')
        die "##{t} isn't a topic's name: names made like handles, joined by . (#arcana.releases)" unless Mail.topic_ok?(t)
        desc = (args[1]? || "").tr("\n\r\t", "   ").strip(' ')
        die "usage: arcana mail topic TOPIC DESCRIPTION (say what the topic is for)" if desc.empty?
        dir = File.join(home, t)
        die "##{t} already exists: #{description(dir)}" if Dir.exists?(dir)
        begin
          Dir.mkdir_p(home)
          Dir.mkdir(dir)
          File.write(File.join(dir, "description"), "#{desc}\n")
        rescue
          die "couldn't make #{dir}"
        end
        output.puts "made ##{t}"
        0
      end

      private def self.description(dir : String) : String
        path = File.join(dir, "description")
        File.exists?(path) ? (File.read_lines(path).first? || "") : ""
      end

      private def self.read(args : Array(String), output : IO) : Int32
        t = nil
        after = nil
        dir = "."
        i = 0
        while i < args.size
          a = args[i]
          if a == "--after"
            after = args[i + 1]? || ""
            i += 1
          elsif a.starts_with?("--after=")
            after = a.lchop("--after=")
          elsif t.nil?
            t = a
          else
            dir = a
          end
          i += 1
        end
        die "usage: arcana mail read TOPIC [--after N] [DIR]" unless t
        die "--after takes a post's number" if after && !after.each_char.all?(&.ascii_number?)
        only_ours
        t = "##{t.lchop('#')}"
        die "#{t} isn't a topic's address" unless Mail.topic_ok?(t.lchop('#'))
        root = root_of(dir)
        home, why = Mail.topic_home(root)
        die why.not_nil! unless home
        tdir = File.join(home, t.lchop('#'))
        die "there's no topic #{t}" unless Dir.exists?(tdir)
        place = Mail.place_of(root, t)
        from = after.try(&.to_i?) || place
        if (oldest = Mail.posts_after(tdir, 0).first?.try { |p| Mail.post_number(p) }) && oldest > from + 1
          output.print "#{t} keeps posts from #{oldest} on: #{from + 1} to #{oldest - 1} are gone\n\n"
        end
        posts = Mail.posts_after(tdir, from)
        if posts.empty?
          output.puts "no posts in #{t} after #{from}"
          return 0
        end
        posts.each do |p|
          output.puts "==> #{p} <=="
          output.print File.read(File.join(tdir, p))
          output.print "\n"
        end
        last = Mail.post_number(posts.last)
        Mail.set_place(root, t, last) if last > place
        0
      end

      private def self.receipts(args : Array(String), output : IO) : Int32
        only_ours
        root = root_of(args[0]? || ".")
        Mail.receipts(root).each { |l| output.puts l.lchop("  ") }
        0
      end

      private def self.find(args : Array(String), output : IO, error : IO) : Int32
        here = Mail.project_root(".") || (File.realpath(".") rescue Dir.current)
        map = Mail.scan(here, error)
        address = args[0]?
        if address.nil? || address.empty?
          map.each do |(a, d)|
            next unless a
            mark = Mail.configured?(d) ? "" : " (no .ai/config.yml: no mail is delivered to it)"
            output.puts "%-24s %s%s" % {a, d, mark}
          end
          map.each { |(a, d)| output.puts "(can't read the handle) #{d}/.ai/config.yml" unless a }
          map.compact_map(&.[0]).tally.each { |a, n| output.puts "two projects have the address #{a}: nothing is delivered to it" if n > 1 }
          return 0
        end
        dir, why = Mail.lookup(map, "@#{address.lchop('@')}")
        die why.not_nil! unless dir
        output.puts dir
        error.puts "arcana mail: #{dir} has no .ai/config.yml: no mail is delivered to it" unless Mail.configured?(dir)
        0
      end
    end

    # What the session hooks tell the agent when Arcana is the carrier, as
    # dot-ai's hooks do, naming dot-ai's commands where it's installed
    # (`Mail.dot_ai`) and Arcana's own where it isn't: at session start everything, at Stop only
    # what this session hasn't been told of, and at each prompt only the
    # receipts. What a session was told of is kept in
    # `$XDG_RUNTIME_DIR/arcana-mail/<session id>`, so a message the agent
    # leaves for later never loops it.
    module Notices
      # Delivers the outbox (not at a prompt), then returns what to tell,
      # empty when there's nothing.
      def self.collect(event : String, root : String, session : String?) : String
        say = String::Builder.new
        if event == "prompt"
          receipts(root, say)
          return say.to_s
        end
        buffer = IO::Memory.new
        Mail.deliver(root, buffer)
        return "" if event == "session-end"
        start = event == "session-start"
        told = told_file(session, start)
        heard = File.exists?(told) ? File.read_lines(told).to_set : Set(String).new
        untold = ->(key : String) do
          if !start && heard.includes?(key)
            false
          else
            heard << key
            File.open(told, "a", &.puts(key)) rescue nil
            true
          end
        end
        lines = buffer.to_s.lines

        sent = lines.count { |l| l.starts_with?("delivered: ") || l.starts_with?("posted: ") }
        if sent > 0
          them = sent == 1 ? "it" : "them"
          say << "Arcana sent " << count(sent, "message") << " from the outbox and filed " << them <<
            " under .ai/mail/sent/: commit " << them << ".\n"
        end
        lines.each do |l|
          next unless l.starts_with?("error: ") || l.starts_with?("left in the outbox: ") || l.starts_with?("not told: ")
          say << "Arcana: " << l << "\n" if untold.call("out:#{l}")
        end
        Mail.repo_settings(root).each do |l|
          say << "Arcana: " << l << "\n" if untold.call("repo:#{l}")
        end

        fresh = Mail.inbox(root).select { |n| untold.call("in:#{n}") }
        unless fresh.empty?
          what = start ? "#{count(fresh.size, "message")} waiting" : count(fresh.size, "new message")
          say << "You have mail: " << what << " in .ai/mail/inbox/:\n"
          fresh.each { |n| say << "  " << n << "\n" }
          if d = Mail.dot_ai
            say << "Process " << (fresh.size == 1 ? "it" : "them, oldest first,") <<
              " as the dot-ai skill says (Processing the inbox), filing each with: " << d << " mail done NAME\n"
          else
            say << "Process " << (fresh.size == 1 ? "it" : "them, oldest first,") <<
              " as the dot-ai spec says (Processing the inbox), filing each with: arcana mail done NAME\n"
          end
        end

        # New posts in the topics the project follows, each told of once
        home = Mail.topic_home(root)[0]
        posts = [] of String
        Mail.follows(root).each do |t|
          why = if !t.starts_with?('#') || !Mail.topic_ok?(t.lchop('#'))
                  "#{t} isn't a topic's address"
                elsif home.nil? || !Dir.exists?(File.join(home, t.lchop('#')))
                  "there's no topic #{t}"
                end
          if why
            say << "Arcana: mail.follow in .ai/config.yml: " << why << "\n" if untold.call("follow:#{t}")
            next
          end
          new = Mail.posts_after(File.join(home.not_nil!, t.lchop('#')), Mail.place_of(root, t))
          next if new.empty?
          next unless untold.call("topic:#{t}:#{Mail.post_number(new.last)}")
          posts << "  #{count(new.size, "new post")} in #{t}"
        end
        unless posts.empty?
          say << "New posts in the topics this project follows:\n"
          posts.each { |p| say << p << "\n" }
          if d = Mail.dot_ai
            say << "Read them with: " << d << " mail read '#topic' (the dot-ai skill: Topics).\n"
          else
            say << "Read them with: arcana mail read '#topic'.\n"
          end
        end

        # The receipts too, at session start or when Stop has something to
        # say anyway: on their own they never keep the agent going
        text = say.to_s
        if start || !text.empty?
          more = String::Builder.new
          receipts(root, more)
          text += more.to_s
        end
        text
      end

      private def self.receipts(root : String, say : String::Builder) : Nil
        told = Mail.receipts(root)
        return if told.empty?
        say << "Receipts for mail this project sent (its copies are in .ai/mail/sent/):\n"
        told.each { |l| say << l << "\n" }
      end

      private def self.count(n : Int32, word : String) : String
        n == 1 ? "1 #{word}" : "#{n} #{word}s"
      end

      # This session's record of what it was told of. Files older than a
      # week are removed at session start.
      private def self.told_file(session : String?, start : Bool) : String
        base = ENV["XDG_RUNTIME_DIR"]?.presence || ENV["TMPDIR"]?.presence || "/tmp"
        dir = File.join(base, "arcana-mail")
        Dir.mkdir_p(dir, 0o700)
        if start
          week = Time.utc - 7.days
          Dir.each_child(dir) do |n|
            path = File.join(dir, n)
            File.delete(path) if (info = File.info?(path)) && info.file? && info.modification_time < week
          end
        end
        path = File.join(dir, session.presence || "no-session")
        File.touch(path)
        path
      rescue
        File.tempname("arcana-mail-told")
      end
    end
  end
end
