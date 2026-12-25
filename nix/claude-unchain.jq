# In Claude Code's settings.json, `vestal claude-statusline --then <command>`
# as the command alone. vestal ran one word through `sh -c`: a plainly quoted
# word is unquoted, any other word with quotes keeps the `sh -c`. Several
# words are already the command.
def quoted: "\\\\.|'[^']*'|\"([^\"\\\\]|\\\\.)*\"";
def bare: "[^\\s'\"\\\\|&;<>()`]";
.statusLine.command |= (
  sub("^\\S+ claude-statusline\\s+--then\\s+"; "") | sub("\\s+$"; "")
  | if test("^'([^']|'\\\\'')*'$") then .[1:-1] | gsub("'\\\\''"; "'")
    elif test("^\"([^\"\\\\$`]|\\\\.)*\"$") then .[1:-1] | gsub("\\\\(?<c>[\"\\\\$`])"; .c)
    elif test("^" + bare + "*(" + quoted + ")(" + bare + "|" + quoted + ")*\\s*($|[|&;<>]|\\d+[<>])")
    then "/bin/sh -c " + .
    else . end
)
