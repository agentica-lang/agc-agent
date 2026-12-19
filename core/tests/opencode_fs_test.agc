import HTTP from "std/http"
import Exchange from "../src/providers/exchange"
import H from "support/harness"

AUTH = HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")
JSON_TYPE = HTTP.Header(name: "Content-Type", value: "application/json")

struct Reply
  status: Int
  text: String
end

def call(h: H.Harness, method: String, path: String, body: String, headers: List[HTTP.Header]) -> Result[Reply]
  options = HTTP.ClientOptions(timeout_ms: 10000)
  got = try Exchange.whole(method, "#{h.compat_url}#{path}", body.bytes, headers, options)
  ok(Reply(status: got.status, text: try String.from_bytes(got.body)))
end

def get(h: H.Harness, path: String) -> Result[Reply] = call(h, "GET", path, "", [AUTH])

def at(h: H.Harness, route: String, query: String) -> Result[Reply]
  get(h, "/api/fs/#{route}?location%5Bdirectory%5D=#{h.work}#{query}")
end

def data(h: H.Harness, entries: List[String]) -> String
  "{\"location\":{\"directory\":\"#{h.work}\"},\"data\":[#{entries.join(",")}]}"
end

def dir(path: String) -> String = "{\"path\":\"#{path}\",\"type\":\"directory\"}"

def file(path: String) -> String = "{\"path\":\"#{path}\",\"type\":\"file\"}"

def touch(path: String) -> Result[Void] = File.write_text(path, "x")

def paths_of(reply: Reply) -> Result[List[String]]
  items = JSON.get(try JSON.parse(reply.text), "data").unwrap_or(JSON.from([""]))
  case JSON.node(items)
    JSON.Node.Array(list) ->
      ok(list.map { |item| JSON.string(JSON.get(item, "path").unwrap_or(JSON.from(""))).unwrap_or("") })

    _ -> ok([])
  end
end

def test_machine_reads_require_a_ticket_for_a_visible_session_file() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", deny: ["read_file(*.pem)"])) do |h|
    body = "{\"location\":{\"directory\":\"#{h.work}\"}}"
    _ = try call(h, "POST", "/api/session", body, [AUTH, JSON_TYPE])
    try Dir.mkdir("#{h.work}/notes")
    try touch("#{h.work}/notes/a.txt")
    try touch("#{h.work}/notes/b.txt")
    try touch("#{h.work}/notes/key.pem")
    try touch("#{h.base}/outside.txt")
    try File.symlink("#{h.base}/outside.txt", "#{h.work}/notes/link")
    base = "/api/experimental/machine/file"
    dir = "#{h.work}/notes"
    listed = try get(h, "#{base}/list?path=#{dir}")
    try Test.eq(try paths_of(listed), ["#{dir}/a.txt", "#{dir}/b.txt"])
    issued = try call(h, "POST", "#{base}/ticket?path=#{dir}/a.txt", "", [AUTH])
    grant = try JSON.get(try JSON.parse(issued.text), "data")
    url = try JSON.string(try JSON.get(grant, "url"))
    try Test.assert(try JSON.int(try JSON.get(grant, "expires")) > Time.now_ms, "ticket already expired")
    try Test.eq((try call(h, "GET", url, "", [])).text, "x")
    try Test.eq((try get(h, "#{base}/read?path=#{dir}/a.txt")).status, 401)
    try Test.eq((try get(h, url.replace("a.txt", "b.txt"))).status, 401)
    try Test.eq((try get(h, "#{url}bad")).status, 401)
    for name in ["key.pem", "link", "../../outside.txt"]
      try Test.eq((try call(h, "POST", "#{base}/ticket?path=#{dir}/#{name}", "", [AUTH])).status, 404)
    end

    ok()
  end
end

# A machine listing of a folder inside two sessions hides a child by the deny rules of either: the rule of the
# outer session (`sub/*.pem` in `/work`) hides `key.pem` in `/work/sub` even though the inner session's own rules
# do not name it, as the ticketed read already refuses it.
def test_a_machine_listing_is_hidden_by_every_containing_sessions_rules() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", deny: ["read_file(sub/*.pem)"])) do |h|
    try Dir.mkdir("#{h.work}/sub")
    try touch("#{h.work}/sub/key.pem")
    try touch("#{h.work}/sub/note.txt")
    _ = try H.new_session(h)
    _ = try H.new_session_in(h, "#{h.work}/sub")
    listed = try get(h, "/api/experimental/machine/file/list?path=#{h.work}/sub")
    try Test.eq(listed.status, 200)
    try Test.eq(try paths_of(listed), ["#{h.work}/sub/note.txt"])
    Test.eq(
      (try call(h, "POST", "/api/experimental/machine/file/ticket?path=#{h.work}/sub/key.pem", "", [AUTH])).status,
      404,
    )
  end
end

# A ticket that has lived out its time reads nothing: with a zero lifetime the grant is already expired at the
# read, and the answer is the 401 of a missing ticket, not the file.
def test_an_expired_machine_ticket_reads_nothing() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", compat_ticket_ms: 0)) do |h|
    body = "{\"location\":{\"directory\":\"#{h.work}\"}}"
    _ = try call(h, "POST", "/api/session", body, [AUTH, JSON_TYPE])
    try touch("#{h.work}/a.txt")
    issued = try call(h, "POST", "/api/experimental/machine/file/ticket?path=#{h.work}/a.txt", "", [AUTH])
    try Test.eq(issued.status, 200)
    url = try JSON.string(try JSON.get(try JSON.get(try JSON.parse(issued.text), "data"), "url"))
    Test.eq((try call(h, "GET", url, "", [])).status, 401)
  end
end

# A ticketed file replaced by a link out of the session folder between issuance and read is refused: the read
# rechecks the real path against the grant, so the link's target is never served.
def test_a_ticket_does_not_serve_a_file_swapped_for_a_link() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    body = "{\"location\":{\"directory\":\"#{h.work}\"}}"
    _ = try call(h, "POST", "/api/session", body, [AUTH, JSON_TYPE])
    try touch("#{h.work}/a.txt")
    try File.write_text("#{h.base}/outside.txt", "outside")
    issued = try call(h, "POST", "/api/experimental/machine/file/ticket?path=#{h.work}/a.txt", "", [AUTH])
    url = try JSON.string(try JSON.get(try JSON.get(try JSON.parse(issued.text), "data"), "url"))
    try Path.remove("#{h.work}/a.txt")
    try File.symlink("#{h.base}/outside.txt", "#{h.work}/a.txt")
    read = try call(h, "GET", url, "", [])
    try Test.eq(read.status, 404)
    Test.assert(not read.text.include?("outside"), "the link target was served: #{read.text}")
  end
end

# `fs/list`, as the folder picker of the app calls it: folders first, then files, each by name; a folder of the
# location, one outside it (paths from the location, `..` included), a missing folder, a file named as a folder and a
# missing location; what a deny rule hides, a link and a broken link are not listed; the password is needed. A folder
# of the list has no session yet, and the app can start one in it.
def test_the_list_answers_the_children_of_any_folder() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", deny: ["read_file(*.pem)"])) do |h|
    try Dir.mkdir("#{h.work}/b_dir")
    try Dir.mkdir("#{h.work}/A_dir")
    try Dir.mkdir("#{h.work}/.hidden_dir")
    try Dir.mkdir("#{h.work}/node_modules")
    try Dir.mkdir("#{h.base}/outside/o_dir")
    try touch("#{h.work}/zeta.txt")
    try touch("#{h.work}/Alpha.txt")
    try touch("#{h.work}/secret.pem")
    try touch("#{h.work}/b_dir/inner.txt")
    try touch("#{h.base}/outside/o.txt")
    try File.symlink("nowhere", "#{h.work}/broken")
    try File.symlink("loop", "#{h.work}/loop")
    try File.symlink("b_dir", "#{h.work}/to_dir")

    here = try at(h, "list", "")
    try Test.eq(here.status, 200)
    try Test.eq(
      here.text,
      data(
        h,
        [dir(".hidden_dir/"), dir("A_dir/"), dir("b_dir/"), dir("node_modules/"), file("Alpha.txt"), file("zeta.txt")],
      ),
    )

    inner = try at(h, "list", "&path=b_dir")
    try Test.eq(inner.text, data(h, [file("b_dir/inner.txt")]))
    outside = try at(h, "list", "&path=#{h.base}/outside")
    try Test.eq(outside.text, data(h, [dir("../outside/o_dir/"), file("../outside/o.txt")]))
    dotted = try at(h, "list", "&path=../outside/")
    try Test.eq(dotted.text, outside.text)

    nothing = try at(h, "list", "&path=nope")
    try Test.eq(nothing.status, 404)
    try Test.eq(
      nothing.text,
      "{\"_tag\":\"FileNotFoundError\",\"path\":\"nope\",\"message\":\"Directory not found: nope\"}",
    )

    try Test.eq((try at(h, "list", "&path=zeta.txt")).status, 404)
    lost = try get(h, "/api/fs/list?location%5Bdirectory%5D=#{h.work}/nope")
    try Test.eq(lost.status, 404)
    try Test.assert(lost.text.include?("\"_tag\":\"LocationNotFoundError\""), "the missing location: #{lost.text}")

    noauth = try call(h, "GET", "/api/fs/list?location%5Bdirectory%5D=#{h.work}", "", [])
    try Test.eq(noauth.status, 401)

    picked = try call(
      h,
      "POST",
      "/api/session",
      "{\"id\":\"ses_picked\",\"location\":{\"directory\":\"#{h.work}/b_dir\"}}",
      [AUTH, JSON_TYPE],
    )

    try Test.eq(picked.status, 200)
    try Test.assert(picked.text.include?("\"directory\":\"#{h.work}/b_dir\""), "the session: #{picked.text}")
    ok()
  end
end

# The location itself is never hidden: a catch-all deny (`.*`, which matches the `.` of the location) still lists
# the children it does not hide, one by one.
def test_the_list_lists_the_location_itself_under_a_catch_all_deny() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", deny: ["read_file(.*)"])) do |h|
    try touch("#{h.work}/visible.txt")
    try touch("#{h.work}/.dotfile")

    here = try at(h, "list", "")
    try Test.eq(here.status, 200)
    try Test.eq(here.text, data(h, [file("visible.txt")]))

    dotted = try at(h, "list", "&path=.")
    try Test.eq(dotted.status, 200)
    try Test.eq(dotted.text, here.text)
    ok()
  end
end

# The cap of a list falls after sorting: `Dir.list` answers in sorted (bytewise) order, so a folder named last
# (`zzz_last_dir`, created last) is past the first 5000 raw names but is the first entry by the answer's order
# (folders first). Capping the raw names would leave it out; capping the sorted entries keeps it and drops the
# last files by name.
def test_the_list_caps_at_5000_after_sorting() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    for i in 0..5000
      try touch("#{h.work}/f#{i}.txt")
    end

    try Dir.mkdir("#{h.work}/zzz_last_dir")

    listed = try at(h, "list", "")
    try Test.eq(listed.status, 200)
    paths = try paths_of(listed)
    try Test.eq(paths.size, 5000)
    try Test.eq(paths[0], "zzz_last_dir/")
    try Test.assert(paths.include?("f0.txt"), "the first file by name is answered: #{paths.take(3)}")
    try Test.assert(not paths.include?("f999.txt"), "the last file by name is past the cap")
    ok()
  end
end

# `fs/find`, as the picker calls it: a name that starts with the query first, then a path that holds it, then the
# letters in order; `type` and `limit` apply; the folders of dependencies are not walked; a bad query is a 400.
def test_the_find_ranks_the_folders_under_the_location() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    try Dir.mkdir("#{h.work}/src/lib")
    try Dir.mkdir("#{h.work}/deep/main_stuff")
    try Dir.mkdir("#{h.work}/main_folder")
    try Dir.mkdir("#{h.work}/node_modules/main_dep")
    try touch("#{h.work}/src/main.agc")
    try touch("#{h.work}/main_folder/x.txt")
    try touch("#{h.work}/node_modules/main_dep/index.js")

    folders = try at(h, "find", "&query=main&type=directory")
    try Test.eq(folders.status, 200)
    try Test.eq(folders.text, data(h, [dir("main_folder/"), dir("deep/main_stuff/")]))
    try Test.eq((try at(h, "find", "&query=main&type=directory&limit=1")).text, data(h, [dir("main_folder/")]))
    try Test.eq(
      (try at(h, "find", "&query=main&type=file")).text,
      data(h, [file("src/main.agc"), file("main_folder/x.txt")]),
    )

    try Test.eq(try paths_of(try at(h, "find", "&query=MNFL")), ["main_folder/", "main_folder/x.txt"])
    try Test.eq((try at(h, "find", "&query=")).text, data(h, []))
    try Test.eq((try at(h, "find", "&query=main&type=link")).status, 400)
    try Test.eq((try at(h, "find", "&query=main&limit=0")).status, 400)
    try Test.eq((try at(h, "find", "")).status, 400)
    try Test.eq((try call(h, "GET", "/api/fs/find?query=main", "", [])).status, 401)
    ok()
  end
end

# A folder a deny rule hides, named as the folder to list, is answered as missing: neither its name nor the names
# inside it come back, neither spelled as itself nor through a link that names it.
def test_the_list_answers_missing_for_a_folder_a_deny_rule_hides() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", deny: ["read_file(secrets)", "read_file(vault)"])) do |h|
    try Dir.mkdir("#{h.work}/secrets/sub")
    try Dir.mkdir("#{h.work}/vault/sub")
    try touch("#{h.work}/secrets/api_key.txt")
    try touch("#{h.work}/secrets/sub/api_key.txt")
    try touch("#{h.work}/vault/key.txt")
    try touch("#{h.work}/vault/sub/key.txt")
    try File.symlink("vault", "#{h.work}/to_vault")

    named = try at(h, "list", "&path=secrets")
    try Test.eq(named.status, 404)
    try Test.eq(
      named.text,
      "{\"_tag\":\"FileNotFoundError\",\"path\":\"secrets\",\"message\":\"Directory not found: secrets\"}",
    )

    try Test.assert(not named.text.include?("api_key"), "no name inside leaks: #{named.text}")

    linked = try at(h, "list", "&path=to_vault")
    try Test.eq(linked.status, 404)
    try Test.assert(not linked.text.include?("key.txt"), "no name inside leaks: #{linked.text}")

    # A rule that names the folder (`secrets`, not `secrets/*`) hides what is under it too, spelled either way.
    nested = try at(h, "list", "&path=secrets/sub")
    try Test.eq(nested.status, 404)
    try Test.assert(not nested.text.include?("api_key"), "no name inside leaks: #{nested.text}")

    nested_linked = try at(h, "list", "&path=to_vault/sub")
    try Test.eq(nested_linked.status, 404)
    try Test.assert(not nested_linked.text.include?("key.txt"), "no name inside leaks: #{nested_linked.text}")

    here = try at(h, "list", "")
    try Test.assert(not here.text.include?("secrets"), "the hidden folder is not listed: #{here.text}")
    ok()
  end
end

# A link named as the folder is followed, as before, but the hiding of its children is judged on the real path too:
# a rule against the target's children hides them under the link's spelling, and the spellings that come back are
# still the ones of the request.
def test_the_list_hides_by_the_real_path_through_a_link() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", deny: ["read_file(b_dir/*)"])) do |h|
    try Dir.mkdir("#{h.work}/b_dir")
    try touch("#{h.work}/b_dir/inner.txt")
    try touch("#{h.work}/b_dir/also.txt")
    try File.symlink("b_dir", "#{h.work}/to_dir")

    linked = try at(h, "list", "&path=to_dir")
    try Test.eq(linked.status, 200)
    try Test.eq(linked.text, data(h, []))

    named = try at(h, "list", "&path=b_dir")
    try Test.eq(named.text, data(h, []))
    ok()
  end
end

# `fs/find` under a deny rule: the hidden file and the hidden folder (with what is inside it) are not found; a
# missing location is a 404; a limit that is not a positive number is a 400 and a huge one just caps nothing; a
# `type` in capital letters is a 400; two hits of one score come back by name.
def test_the_find_honors_deny_rules_and_rejects_a_bad_limit() -> Result[Void]
  deny = ["read_file(secret.txt)", "read_file(secretdir)"]
  H.using(H.Setup(replies: [], compat_password: "secret", deny: deny)) do |h|
    try Dir.mkdir("#{h.work}/secretdir")
    try touch("#{h.work}/secret.txt")
    try touch("#{h.work}/secretnote.txt")
    try touch("#{h.work}/secretdir/secret_inner.txt")
    try touch("#{h.work}/main_b.txt")
    try touch("#{h.work}/main_a.txt")

    found = try at(h, "find", "&query=secret")
    try Test.eq(found.status, 200)
    try Test.eq(found.text, data(h, [file("secretnote.txt")]))

    lost = try get(h, "/api/fs/find?location%5Bdirectory%5D=#{h.work}/nope&query=main")
    try Test.eq(lost.status, 404)
    try Test.assert(lost.text.include?("\"_tag\":\"LocationNotFoundError\""), "the missing location: #{lost.text}")

    try Test.eq((try at(h, "find", "&query=main&limit=abc")).status, 400)
    try Test.eq((try at(h, "find", "&query=main&limit=-1")).status, 400)
    try Test.eq((try at(h, "find", "&query=main&type=FILE")).status, 400)
    tied = try at(h, "find", "&query=main&type=file&limit=1000000")
    try Test.eq(tied.status, 200)
    try Test.eq(tied.text, data(h, [file("main_a.txt"), file("main_b.txt")]))
    ok()
  end
end

# `fs/read`, which the app calls for a Markdown image: the bytes of an image of the location, one in a folder below it
# with a name that needs escapes, and one outside it, as the app asks for an absolute path (its folder is the
# location). What is no image, whatever its name, not a regular file, missing or hidden by a deny rule, by its path,
# through a link or with its own folder as the location, is not given; the password is needed.
def test_the_read_gives_images_only() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", deny: ["read_file(private/**)"])) do |h|
    png = Bytes.concat([
      Bytes.from_list([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).unwrap!,
      Bytes.from_list((1..200_000).map { |i| i % 256 }).unwrap!,
    ])

    try Dir.mkdir("#{h.work}/docs")
    try Dir.mkdir("#{h.work}/private")
    try Dir.mkdir("#{h.base}/outside")
    for path in ["#{h.work}/a.png", "#{h.work}/docs/50% ñ.png", "#{h.work}/private/p.png", "#{h.base}/outside/o.png"]
      try write_bytes(path, png)
    end

    try touch("#{h.work}/notes.txt")
    try touch("#{h.work}/fake.png")
    try File.symlink("private/p.png", "#{h.work}/link.png")

    shown = try read(h, h.work, "a.png", [AUTH])
    try Test.eq(shown.status, 200)
    try Test.eq(shown.body, png)
    try Test.eq(HTTP.header_values(shown.headers, "content-type"), ["image/png"])
    try Test.eq((try read(h, h.work, "docs/50%25%20%C3%B1.png", [AUTH])).body, png)
    try Test.eq((try read(h, "#{h.base}/outside", "o.png", [AUTH])).body, png)

    for name in ["notes.txt", "fake.png", "nope.png", "private/p.png", "link.png", "docs"]
      refused = try read(h, h.work, name, [AUTH])
      try Test.eq("#{name} #{refused.status}", "#{name} 404")
      try Test.assert((try String.from_bytes(refused.body)).include?("FileNotFoundError"), name)
    end

    _ = try H.new_session(h)
    try Test.eq((try read(h, "#{h.work}/private", "p.png", [AUTH])).status, 404)
    try Test.eq((try read(h, "/dev", "ptmx", [AUTH])).status, 404)
    Test.eq((try read(h, h.work, "a.png", [])).status, 401)
  end
end

def read(h: H.Harness, location: String, path: String, headers: List[HTTP.Header]) -> Result[HTTP.Response]
  url = "#{h.compat_url}/api/fs/read/#{path}?location%5Bdirectory%5D=#{location}"
  Exchange.whole("GET", url, "".bytes, headers, HTTP.ClientOptions(timeout_ms: 10000))
end

def write_bytes(path: String, bytes: Bytes) -> Result[Void]
  File.open(path, "write") do |file| File.write_bytes(file, bytes) end
end
