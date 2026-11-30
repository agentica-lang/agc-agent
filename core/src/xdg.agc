## The user's config folder, as the XDG rule names it. Pure: `read` is the environment.

## `$XDG_CONFIG_HOME`, else `$HOME/.config`; none when neither is set (an empty value is unset).
def config_home(read: Fn[String, Result[String]]) -> Optional[String]
  base = read.call("XDG_CONFIG_HOME").unwrap_or("")
  return some(base) if not base.empty?

  home = read.call("HOME").unwrap_or("")
  return none if home.empty?

  some("#{home}/.config")
end
