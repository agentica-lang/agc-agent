## The hub of `GET /api/event`: one observer of every session (it is not a client of any, so it never counts for the
## disconnect grace) that turns what the sessions tell into the OpenCode events (`opencode_events`) and gives each to
## the connections that want it. Nothing here waits for a client: a connection has a bounded queue, and one that
## overflows is closed, so the app opens the stream again and reads again; an observer inbox that overflows loses
## events that the hub notices, and every connection is closed rather than go on with a gap.

import Logger from "std/logger"
import Extensions from "../config/registry"
import Events from "opencode_events"
import Turn from "opencode_turn"
import Wire from "opencode_wire"

## How often an idle connection looks at whether its client has left.
TICK_MS = 1000
## What `open` refuses with: the hub has stopped, or its connections are all taken.
KIND_STOPPING = "compat.stopping"
KIND_BUSY = "compat.too_many_streams"

struct Options
  ## How long a connection may be silent before a comment goes out (the app drops a stream silent for 45 s).
  heartbeat_ms: Int = 15_000
  ## The frames a connection may be behind by. A stalled client holds at most this many (a delta frame is some 300
  ## bytes, so about 1.2 MB) until the next event closes it, and `streams_max` of them bound the whole.
  queue: Int = 4096
  ## The connections at once.
  streams_max: Int = 64
  ## How long a client may take to read a piece before it is cut off.
  send_ms: Int = 10_000
  ## The events that the observer may be behind by.
  inbox: Int = 4096
  version: String = ""
  ## What turns an event into frames; none is `Events.step`. Only a test sets it (the server never does), with one that
  ## fails, to see the hub go on.
  stepper: Optional[Fn[Events.Track, Extensions.Seen, String, Events.Stepped]] = none
end

struct Hub
  observer: Extensions.Observer
  options: Options
  joins: Channel[Join]
  counts: ATS[String, Int]
  ## The track of each session that has a turn or a failure in hand, as of its last event: what a read of the running
  ## turn gives.
  views: ATS[String, Events.Track]
end

## A connection that comes (`queue` is what its pump reads: the types it asked for, all when empty) or goes.
enum Join
  Arrive(String, List[String], Channel[Bytes])
  Leave(String)
end

## Starts the hub's task; its `observer` goes to the sessions (`Config.Options.observers`).
def start(options: Options) -> Hub
  inbox: Channel[Extensions.Seen] = Channel.new(options.inbox)
  dropped: ATS[String, Int] = ATS.new()
  joins: Channel[Join] = Channel.new(options.streams_max * 4)
  counts: ATS[String, Int] = ATS.new()
  views: ATS[String, Events.Track] = ATS.new()
  task = Task.spawn(-> { run(inbox, dropped, joins, counts, views, options) })
  Hub(
    observer: Extensions.Observer(names: Events.NAMES, inbox: inbox, dropped: dropped, task: task),
    options: options,
    joins: joins,
    counts: counts,
    views: views,
  )
end

## A new connection: the output of its stream, which starts with `server.connected`, or why it is refused (the hub
## has stopped or its task is gone: `KIND_STOPPING`; `streams_max` are open, or the hub is too busy to take another:
## `KIND_BUSY`).
def open(hub: Hub, types: List[String]) -> Result[Channel[Bytes]]
  return error("the server is stopping", kind: KIND_STOPPING) if stopped?(hub)

  taken = hub.counts.add(OPEN, 1)
  if taken > hub.options.streams_max
    _ = hub.counts.add(OPEN, -1)
    return error("too many event streams: #{hub.options.streams_max} are open", kind: KIND_BUSY)
  end

  id = OpenSSL.Random.hex(8)
  queue: Channel[Bytes] = Channel.new(hub.options.queue)
  out: Channel[Bytes] = Channel.new(OUT_PIECES)
  if queue.send(connected(), 0).ok?
    _ = hub.counts.add("#{QUEUED}#{id}", 1)
  end

  if not hub.joins.send(Join.Arrive(id, types, queue), 0).ok?
    _ = hub.counts.add(OPEN, -1)
    ATS.delete(hub.counts, "#{QUEUED}#{id}")
    return error("the server is stopping", kind: KIND_STOPPING) if stopped?(hub)

    return error("the event hub is busy, try again", kind: KIND_BUSY)
  end

  Task.spawn(-> { pump(hub, id, queue, out) })
  ok(out)
end

## The connections open now.
def connections(hub: Hub) -> Int = hub.counts.add(OPEN, 0)

## What the hub's task keeps, as of its last event: the sessions with a turn or a failure in hand, and the connections
## in its table (the ones that left are taken out at its next event).
def tracked(hub: Hub) -> Int = hub.counts.add(TRACKS, 0)

def listed(hub: Hub) -> Int = hub.counts.add(LISTED, 0)

## The track of the session's running turn as the hub's last event left it, none when the hub has stopped or the
## session has none. It takes no turn of the hub's task, so a hub that is slow or gone never holds a read.
def view(hub: Hub, session: String) -> Optional[Events.Track]
  return none if stopped?(hub)

  case hub.views.get(session)
    ok(track) -> some(track)
    error(_) -> none
  end
end

## Waits, for at most `wait_ms`, until every frame that the hub gave to the connections has left their queues for the
## sockets' channels. A read that waits first and takes the view after has its answer sent behind the frames that the
## view holds, so a client that reads the stream and the answer in order gets no frame of the view twice. A client that
## does not read keeps its frames queued, so the wait gives up and the answer goes without it.
def flushed(hub: Hub, wait_ms: Int) -> Bool
  deadline = Time.monotonic_ms + wait_ms
  while Time.monotonic_ms < deadline
    return true if queued(hub) <= 0

    Task.sleep(1)
  end

  queued(hub) <= 0
end

## Ends every connection and refuses the next: what the stop of the server does before it waits for its listener.
def close(hub: Hub) -> Void
  ATS.put(hub.counts, STOPPED, 1)
  hub.observer.inbox.close
end

private

OPEN = "open"
STOPPED = "stopped"
TRACKS = "tracks"
LISTED = "listed"
## The key, with a connection's id after it, of the frames waiting in its queue.
QUEUED = "queued:"
## The pieces that wait for the socket of a connection.
OUT_PIECES = 8

## A connection as the hub task knows it: the types it asked for (all when empty) and the frames waiting for it.
struct Conn
  types: List[String]
  queue: Channel[Bytes]
end

# The hub is done once it was closed or its task ended, which a crash does too: no connection is kept for a task that
# no longer gives it anything.
def stopped?(hub: Hub) -> Bool = hub.counts.add(STOPPED, 0) > 0 or not hub.observer.task.alive?

# A session's track stays only while it has a turn or a failure in hand: an idle session is the empty track, so it
# takes no entry. The tracks survive an overflow of the inbox: a turn that was running keeps its anchor, so its end is
# still named as the read names its idle row; only a turn whose end was among the lost events keeps a stale entry,
# which its session's next turn or its delete replaces (a failure outside a turn stays so until the next turn).
def kept(tracks: Map[String, Events.Track], session: String, track: Events.Track) -> Map[String, Events.Track]
  return tracks.delete(session) if Events.idle?(track)

  tracks.put(session, track)
end

# One event after the other: the translation of each session and the table of connections are state that only this
# task touches. The connections that came or went are read before each event, so a connection that was told it is open
# misses none after it.
def run(
  inbox: Channel[Extensions.Seen],
  dropped: ATS[String, Int],
  joins: Channel[Join],
  counts: ATS[String, Int],
  views: ATS[String, Events.Track],
  options: Options,
) -> Void
  tracks: Map[String, Events.Track] = {}
  conns: Map[String, Conn] = {}
  serial = 0
  while true
    conns = arrivals(conns, joins, counts)
    if Extensions.take_dropped(dropped) > 0
      Logger.warning("the OpenCode event hub fell behind: its connections are closed so the clients read again")
      close_all(conns)
      conns = {}
      tracks = lost_tracks(tracks)
      for session in tracks.keys
        shown(views, session, tracks)
      end
    end

    case inbox.recv(TICK_MS)
      ok(seen) ->
        conns = arrivals(conns, joins, counts)
        case stepped_in_task(tracks.get(seen.session).unwrap_or(Events.Track()), seen, options)
          ok(stepped) ->
            tracks = kept(tracks, seen.session, stepped.track)
            for frame in stepped.frames
              serial = serial + 1
              conns = give(conns, counts, frame, serial)
            end

            shown(views, seen.session, tracks)

          error(e) ->
            Logger.warning("the OpenCode event hub could not translate an event of #{seen.session}: #{e.message}")
            close_all(conns)
            conns = {}
            tracks = tracks.delete(seen.session)
            shown(views, seen.session, tracks)
        end

        ATS.put(counts, TRACKS, tracks.size)
        ATS.put(counts, LISTED, conns.size)

      error(_) -> nil
    end

    break if inbox.closed? and inbox.empty?
  end

  # No connection joins from here on, and those that already did are told: closing first leaves none out.
  ATS.put(counts, STOPPED, 1)
  joins.close
  close_all(arrivals(conns, joins, counts))
end

# The view of a session after its last event: given after the frames, so a view that a read takes has its frames
# queued already.
def shown(views: ATS[String, Events.Track], session: String, tracks: Map[String, Events.Track]) -> Void
  case tracks.get(session)
    some(track) -> ATS.put(views, session, track)
    none -> ATS.delete(views, session)
  end
end

# The translation of one event runs in a task of its own, so an event that it cannot translate ends that task and not
# the hub's: the connections are closed (a gap is left in what they were told) and the session starts over.
def stepped_in_task(track: Events.Track, seen: Extensions.Seen, options: Options) -> Result[Events.Stepped]
  task = Task.spawn(-> { translated(track, seen, options) })
  Task.await(task)
end

def translated(track: Events.Track, seen: Extensions.Seen, options: Options) -> Result[Events.Stepped]
  case options.stepper
    some(step) -> ok(step.call(track, seen, options.version))
    none -> ok(Events.step(track, seen, options.version))
  end
end

# Every session's track after events were lost: the turn it is in, none of what it held of it.
def lost_tracks(tracks: Map[String, Events.Track]) -> Map[String, Events.Track]
  table = tracks
  for session in tracks.keys
    table = table.put(session, Events.lost(tracks.get(session).unwrap_or(Events.Track())))
  end

  table
end

def arrivals(conns: Map[String, Conn], joins: Channel[Join], counts: ATS[String, Int]) -> Map[String, Conn]
  table = conns
  more = true
  while more
    case joins.recv(0)
      ok(Join.Arrive(id, types, queue)) -> table = table.put(id, Conn(types: types, queue: queue))
      ok(Join.Leave(id)) ->
        table = table.delete(id)
        ATS.delete(counts, "#{QUEUED}#{id}")
      error(_) -> more = false
    end
  end

  table
end

# The frame to the connections that want it; one whose queue is full is closed (and forgotten): its client reads again.
# One whose queue is closed already is forgotten too. The bytes are made only when a connection wants them.
def give(conns: Map[String, Conn], counts: ATS[String, Int], frame: Turn.Frame, serial: Int) -> Map[String, Conn]
  table = conns
  bytes: Optional[Bytes] = none
  for id in conns.keys
    for conn in option_list(conns.get(id))
      if conn.queue.closed?
        # Its pump ended and its `Leave` was lost (the joiner queue was full): a filter that never matches would
        # keep it.
        table = table.delete(id)
      elsif conn.types.empty? or conn.types.include?(frame.type)
        if bytes.none?
          bytes = some("data: #{envelope(frame, serial)}\n\n".bytes)
        end

        if conn.queue.send(bytes.unwrap!, 0).ok?
          counts.add("#{QUEUED}#{id}", 1)
        else
          conn.queue.close
          table = table.delete(id)
        end
      end
    end
  end

  table
end

def envelope(frame: Turn.Frame, serial: Int) -> String
  now = Time.now_ms
  id = frame.id
  if id.empty?
    id = "evt_#{format("%012x", now)}#{format("%06x", serial)}"
  end

  head = "{\"id\":#{Wire.quoted(id)},\"created\":#{now},\"type\":#{Wire.quoted(frame.type)}"
  where = ""
  if not frame.directory.empty?
    where = ",\"location\":{\"directory\":#{Wire.quoted(frame.directory)}}"
  end

  "#{head}#{where},\"data\":#{frame.data}}"
end

def connected() -> Bytes
  stream = OpenSSL.Random.hex(16)
  tail = "#{stream.slice(12, 3)}-8#{stream.slice(15, 3)}-#{stream.slice(18, 12)}"
  id = "#{stream.slice(0, 8)}-#{stream.slice(8, 4)}-4#{tail}"
  event = "{\"id\":\"evt_#{OpenSSL.Random.hex(13)}\",\"type\":\"server.connected\",\"data\":{\"stream\":\"#{id}\"}}"
  "data: #{event}\n\n".bytes
end

# The task of a connection: it moves frames from the queue to the socket's channel, says it is there while nothing
# happens, and ends when its client left (the server closes `out`), could not take a piece in `send_ms`, the hub
# closed the queue and it is empty (the last frames of a stop reach the client first), or the hub's task crashed (it
# never closes the queue then). It frees the slot before it closes `out`, so a reader that sees `out` end sees the slot
# free.
def pump(hub: Hub, id: String, queue: Channel[Bytes], out: Channel[Bytes]) -> Void
  wait = [hub.options.heartbeat_ms, TICK_MS].min.unwrap!
  last = Time.monotonic_ms
  alive = true
  while alive and not out.closed?
    case queue.recv(wait)
      ok(bytes) ->
        alive = out.send(bytes, hub.options.send_ms).ok?
        hub.counts.add("#{QUEUED}#{id}", -1)
        last = Time.monotonic_ms

      error(_) ->
        if queue.closed? and queue.empty?
          alive = false
        elsif not queue.closed? and not hub.observer.task.alive?
          alive = false
        elsif Time.monotonic_ms - last >= hub.options.heartbeat_ms
          alive = out.send(": heartbeat\n\n".bytes, hub.options.send_ms).ok?
          last = Time.monotonic_ms
        end
    end
  end

  queue.close
  _ = hub.joins.send(Join.Leave(id), 0)
  _ = hub.counts.add(OPEN, -1)
  ATS.delete(hub.counts, "#{QUEUED}#{id}")
  out.close
end

# The frames that the hub gave to the connections and the pumps have not passed on yet.
def queued(hub: Hub) -> Int
  waiting = 0
  for key in hub.counts.keys().select { |name| name.start_with?(QUEUED) }
    waiting = waiting + [hub.counts.get(key).unwrap_or(0), 0].max.unwrap!
  end

  waiting
end

def close_all(conns: Map[String, Conn]) -> Void
  for id in conns.keys
    for conn in option_list(conns.get(id))
      conn.queue.close
    end
  end
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end
