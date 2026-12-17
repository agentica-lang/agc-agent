import Cli from "src/config/cli"
import Core from "src/core"
import Users from "src/config/users"

def main() -> Void
  case Cli.parse(System.args())
    ok(Cli.Command.Serve) -> Core.serve(Core.registry())
    ok(Cli.Command.Version) -> puts(Cli.output(Cli.Command.Version))
    ok(Cli.Command.Help) -> puts(Cli.output(Cli.Command.Help))
    ok(Cli.Command.UserHelp) -> puts(Cli.output(Cli.Command.UserHelp))
    ok(command) ->
      case Users.run(command, ->(name) { System.env(name) }, Users.stdin_reader(command), &Users.ask_hidden)
        ok(text) ->
          if not text.empty?
            puts(text)
          end

        error(e) ->
          IO.warn(e.message)
          System.exit(1)
      end

    error(e) ->
      IO.warn(e.message)
      IO.warn(Cli.usage(System.args()))
      System.exit(2)
  end
end
