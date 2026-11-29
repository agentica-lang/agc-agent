import Args from "../src/args"

def test_extra_arguments_suggest_server_alias_or_dashes() -> Result[Void]
  case Args.parse(["restart"])
    ok(_) -> return error("expected usage error for restart")
    error(e) -> try Test.assert(e.message.include?("finn server restart"), e.message)
  end

  case Args.parse(["bogus"])
    ok(_) -> error("expected usage error for bogus")
    error(e) -> Test.assert(e.message.include?("the server command goes after --"), e.message)
  end
end
