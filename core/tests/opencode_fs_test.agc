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
