## The hub of `GET /api/event`: one observer of every session (it is not a client of any, so it never counts for the
## disconnect grace) that turns what the sessions tell into the OpenCode events (`opencode_events`) and gives each to
## the connections that want it. Nothing here waits for a client: a connection has a bounded queue, and one that
## overflows is closed, so the app opens the stream again and reads again; an observer inbox that overflows loses
## events that the hub notices, and every connection is closed rather than go on with a gap.

import Logger from "std/logger"
import Extensions from "../config/registry"
import Events from "opencode_events"
import Wire from "opencode_wire"

## How often an idle connection looks at whether its client has left.
TICK_MS = 1000
## What `open` refuses with: the hub has stopped, or its connections are all taken.
KIND_STOPPING = "compat.stopping"
KIND_BUSY = "compat.too_many_streams"

struct Options
  ## How long a connection may be silent before a comment goes out (the app drops a stream silent for 45 s).
  heartbeat_ms: Int = 15_000
  ## The events a connection may be behind by.
  queue: Int = 256
  ## The connections at once.
  streams_max: Int = 64
  ## How long a client may take to read a piece before it is cut off.
  send_ms: Int = 10_000
  ## The events that the observer may be behind by.
  inbox: Int = 4096
  version: String = ""
end

struct Hub
  observer: Extensions.Observer
  options: Options
  joins: Channel[Join]
  counts: ATS[String, Int]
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
  task = Task.spawn(-> { run(inbox, dropped, joins, counts, options) })
  Hub(
    observer: Extensions.Observer(names: Events.NAMES, inbox: inbox, dropped: dropped, task: task),
    options: options,
    joins: joins,
    counts: counts,
  )
end

## A new connection: the output of its stream, which starts with `server.connected`, or why it is refused (the hub
## has stopped, or `streams_max` are open).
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
  _ = queue.send(connected(), 0)
  if not hub.joins.send(Join.Arrive(id, types, queue), 0).ok?
    _ = hub.counts.add(OPEN, -1)
    return error("the server is stopping", kind: KIND_STOPPING)
  end

  Task.spawn(-> { pump(hub, id, queue, out) })
  ok(out)
end

## The connections open now.
def connections(hub: Hub) -> Int = hub.counts.add(OPEN, 0)

## Ends every connection and refuses the next: what the stop of the server does before it waits for its listener.
def close(hub: Hub) -> Void
  ATS.put(hub.counts, STOPPED, 1)
  hub.observer.inbox.close
end

private

OPEN = "open"
STOPPED = "stopped"
## The pieces that wait for the socket of a connection.
OUT_PIECES = 8

## A connection as the hub task knows it: the types it asked for (all when empty) and the frames waiting for it.
struct Conn
  types: List[String]
  queue: Channel[Bytes]
end

def stopped?(hub: Hub) -> Bool = hub.counts.add(STOPPED, 0) > 0

# One event after the other: the translation of each session and the table of connections are state that only this
# task touches. The connections that came or went are read before each event, so a connection that was told it is open
# misses none after it.
def run(
  inbox: Channel[Extensions.Seen],
  dropped: ATS[String, Int],
  joins: Channel[Join],
  counts: ATS[String, Int],
  options: Options,
) -> Void
  tracks: Map[String, Events.Track] = {}
  conns: Map[String, Conn] = {}
  serial = 0
  while true
    conns = arrivals(conns, joins)
    if Extensions.take_dropped(dropped) > 0
      Logger.warning("the OpenCode event hub fell behind: its connections are closed so the clients read again")
      close_all(conns)
      conns = {}
      tracks = {}
    end

    case inbox.recv(TICK_MS)
      ok(seen) ->
        conns = arrivals(conns, joins)
        stepped = Events.step(tracks.get(seen.session).unwrap_or(Events.Track()), seen, options.version)
        tracks = tracks.put(seen.session, stepped.track)
        if seen.name == "session_ended"
          tracks = tracks.delete(seen.session)
        end

        for frame in stepped.frames
          serial = serial + 1
          conns = give(conns, frame, serial)
        end

      error(_) -> nil
    end

    break if inbox.closed? and inbox.empty?
  end

  # No connection joins from here on, and those that already did are told: closing first leaves none out.
  ATS.put(counts, STOPPED, 1)
  joins.close
  close_all(arrivals(conns, joins))
end

def arrivals(conns: Map[String, Conn], joins: Channel[Join]) -> Map[String, Conn]
  table = conns
  more = true
  while more
    case joins.recv(0)
      ok(Join.Arrive(id, types, queue)) -> table = table.put(id, Conn(types: types, queue: queue))
      ok(Join.Leave(id)) -> table = table.delete(id)
      error(_) -> more = false
    end
  end

  table
end

# The frame to the connections that want it; one whose queue is full is closed (and forgotten): its client reads again.
def give(conns: Map[String, Conn], frame: Events.Frame, serial: Int) -> Map[String, Conn]
  bytes = "data: #{envelope(frame, serial)}\n\n".bytes
  kept = conns
  for id in conns.keys
    conn = conns.get(id).unwrap_or(Conn(types: [], queue: Channel.new(1)))
    wanted = conn.types.empty? or conn.types.include?(frame.type)
    if wanted and not conn.queue.send(bytes, 0).ok?
      conn.queue.close
      kept = kept.delete(id)
    end
  end

  kept
end

def envelope(frame: Events.Frame, serial: Int) -> String
  now = Time.now_ms
  id = frame.id
  if id.empty?
    id = "evt_#{format("%012x", now)}#{format("%06x", serial)}"
  end

  head = "{\"id\":#{Wire.quoted(id)},\"created\":#{now},\"type\":#{Wire.quoted(frame.type)}"
  "#{head},\"location\":{\"directory\":#{Wire.quoted(frame.directory)}},\"data\":#{frame.data}}"
end

def connected() -> Bytes
  stream = OpenSSL.Random.hex(16)
  tail = "#{stream.slice(12, 3)}-8#{stream.slice(15, 3)}-#{stream.slice(18, 12)}"
  id = "#{stream.slice(0, 8)}-#{stream.slice(8, 4)}-4#{tail}"
  event = "{\"id\":\"evt_#{OpenSSL.Random.hex(13)}\",\"type\":\"server.connected\",\"data\":{\"stream\":\"#{id}\"}}"
  "data: #{event}\n\n".bytes
end

# The task of a connection: it moves frames from the queue to the socket's channel, says it is there while nothing
# happens, and ends when its client left (the server closes `out`), could not keep up, or the hub closed the queue.
def pump(hub: Hub, id: String, queue: Channel[Bytes], out: Channel[Bytes]) -> Void
  wait = [hub.options.heartbeat_ms, TICK_MS].min.unwrap!
  last = Time.monotonic_ms
  alive = true
  while alive and not out.closed?
    case queue.recv(wait)
      ok(bytes) ->
        alive = out.send(bytes, hub.options.send_ms).ok?
        last = Time.monotonic_ms

      error(_) ->
        if queue.closed? and queue.empty?
          alive = false
        elsif Time.monotonic_ms - last >= hub.options.heartbeat_ms
          alive = out.send(": heartbeat\n\n".bytes, hub.options.send_ms).ok?
          last = Time.monotonic_ms
        end
    end
  end

  queue.close
  out.close
  _ = hub.joins.send(Join.Leave(id), 0)
  _ = hub.counts.add(OPEN, -1)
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
