# ghostel-agents

An agent manager for [ghostel](https://github.com/dakra/ghostel) terminals in
Emacs.

It gives you one ibuffer-style list of every ghostel terminal,
in this Emacs and in the Emacs daemons on your other machines, with the status
each program reports, and commands that start an agent (Claude Code, Codex,
opencode, anything with a command line) in a new terminal with an optional
prompt.  An agent it starts can start [child agents](#child-agents) of its
own, then read what they print and steer them.

```
 Status v            Host           Title                          Directory                    Message
 blocked:permission  local          Add remote dashboard           ~/projects/ghostel-agents    Allow Bash(make test)?
 error               gpu1           Tune learning rate             ~/ml/train                   CUDA out of memory
 working 42%         local          *codex: api*                   ~/src/api                    Running integration tests
 working             gpu1           *opencode: eval*               ~/ml/eval                    Scoring checkpoint 7
 done                ssh:devbox     Fix flaky checkout test        /srv/web                     All 214 tests pass
 idle                local          Terraform review               ~/src/infra
 -                   local          *ghostel*                      ~
 unreachable         buildbox                                                                   ssh: connect to host buildbox port 22: Operation timed out
```

Agents run in ordinary ghostel buffers, so everything that works against one
keeps working: `claude-code-ide.el`, ghostel's own mode-line status and
notifications, bookmarks, project commands.

## Requirements

- Emacs 29.1 or newer
- ghostel 0.65.0 or newer

Nothing else. Status comes from ghostel's program status records
([OSC 7501](https://www.superlogical.com/rex/docs/build/program-status), and
OSC 9;4 progress mapped onto them); terminals whose program reports nothing
are listed too.

## Installation

With [straight.el](https://github.com/radian-software/straight.el) and
`use-package`:

```elisp
(use-package ghostel-agents
  :straight (:type git :host github :repo "parsnips/ghostel-agents")
  :bind ("C-c a" . ghostel-agents-list))
```

Or clone the repository and put it on your `load-path`:

```elisp
(add-to-list 'load-path "~/src/ghostel-agents")
(require 'ghostel-agents)
```

For other package managers: the repository holds one package,
`ghostel-agents`, in one file at the top level, and it depends on `ghostel`.

## Usage

| Command | |
|---|---|
| `M-x ghostel-agents-list` | Show the dashboard |
| `M-x ghostel-agents-start` | Start an agent in a new terminal: asks for the agent, a prompt (empty for none) and the directory |
| `M-x ghostel-agents-start-remote` | Start an agent on another machine: asks for the host as well |
| `M-x ghostel-agents-start-child` | In the dashboard: start an agent as a child of the one on the line |

In the dashboard:

| Key | |
|---|---|
| `RET` | Visit the terminal on the line |
| `o` | Visit it in another window |
| `g` | Redraw, and ask the other machines for news (`C-u g` ignores the cache) |
| `s` | Sort by the next of status, host, title, directory (`S` sorts by the column at point) |
| `f` | Show only one status or one host |
| `a` | Start an agent here |
| `A` | Start an agent on another machine |
| `c` | Start an agent as a [child](#child-agents) of the one on the line |
| `k` | Kill the terminal on the line, after asking |
| `q` | Quit |

The list is sorted by status, the terminals that need you first: `blocked` and
`error`, then `working`, `done`, `idle`, then terminals that report nothing
(`-`) and exited ones.  Change the order with `ghostel-agents-status-priority`.

A terminal can hold several status records, one for the program and more for
what it runs (sub-agents, tasks).  The dashboard shows the program's own record
unless another one is more urgent, so a `working` agent with a sub-agent waiting
for permission shows as `blocked`.

The dashboard redraws itself when a program in this Emacs reports a new status
and when a terminal is created, exits or is killed
(`ghostel-agents-auto-refresh`).

## Agents

`ghostel-agents-alist` lists what you can start.  The default:

```elisp
(setq ghostel-agents-alist
      '(("claude" :command "claude")
        ("codex" :command "codex")
        ("opencode" :command "opencode" :prompt-flag "--prompt")))
```

Each entry is a name and a plist:

| Key | |
|---|---|
| `:command` | Shell command line that starts the agent; may carry arguments. Default: the name |
| `:prompt-style` | `argument` (default): the prompt is appended as one quoted argument. `follow-up`: the agent starts without it and the prompt is typed as a line once it is up |
| `:prompt-flag` | Option to put before the prompt, such as `"--prompt"` |
| `:prompt-delay` | Seconds to wait before a `follow-up` prompt is typed (default `ghostel-agents-follow-up-delay`, 3) |
| `:env` | `"KEY=VALUE"` strings for the terminal's environment; a bare `"KEY"` unsets it |

For example:

```elisp
(setq ghostel-agents-alist
      '(("claude" :command "claude" :env ("CLAUDE_CODE_DISABLE_AGENT_VIEW=1"))
        ("claude-opus" :command "claude --model opus")
        ("codex" :command "codex")
        ("aider" :command "aider" :prompt-style follow-up :prompt-delay 5)))
```

A name that is not in the list is run as a command.

Starting an agent opens a ghostel terminal with your shell in the directory you
chose, waits for the shell's first prompt, and types the command.  When the
agent exits you are back at the shell.  The buffer is named after the agent and
the directory (`ghostel-agents-buffer-name-format`, default `*%a: %d*`).

`ghostel-agents-environment` holds variables for every agent's terminal.

### Claude Code and OSC 7501

Some versions of Claude Code report their status reliably only with
`CLAUDE_CODE_DISABLE_AGENT_VIEW=1` in the environment.  If Claude's rows stay
at `-` or lag behind, add it as above, or for all agents:

```elisp
(setq ghostel-agents-environment '("CLAUDE_CODE_DISABLE_AGENT_VIEW=1"))
```

## Child agents

Every terminal that ghostel-agents starts has the shell command
`ghostel-agents` on its `PATH`.  The agent in it runs that command to start
agents of its own, its children, and to follow what they do:

```
$ ghostel-agents spawn claude "Find out why the checkout test is flaky"
3f9c02a7
$ ghostel-agents spawn --dir ../api codex "Bump the client to v3"
b81e44d0
$ ghostel-agents wait
[
  {
    "id": "3f9c02a7",
    "parent": "5d0a17c2",
    "agent": "claude",
    "state": "blocked",
    "kind": "question",
    "live": true,
    "title": "Flaky checkout test",
    "message": "Retry the request or mock the clock?",
    "directory": "~/src/web"
  },
  ...
]
$ ghostel-agents read --lines 40 3f9c02a7
$ ghostel-agents send 3f9c02a7 "Mock the clock."
```

| Command | |
|---|---|
| `spawn [--dir DIR] AGENT [PROMPT]` | Start a child in the background and print its id.  `AGENT` is a name in `ghostel-agents-alist`; `DIR` defaults to the directory the command runs in |
| `list [ID...]` | The children and what they report, as JSON |
| `wait [--timeout SECONDS] [ID...]` | Return once no child is working, with what `list` prints.  Status 124 when the time is up |
| `read [--lines N] ID` | Print the end of a child's terminal, scrollback included (`ghostel-agents-read-lines`, 200) |
| `send [--no-enter] ID TEXT` | Type `TEXT` to a child and press Enter |
| `key ID KEY...` | Press keys in a child: `enter` `escape` `tab` `backspace` `up` `down` `left` `right` `ctrl-c` |
| `kill ID...` | End children and what they started |
| `help` | All of this, and the names of the agents |

Without an id, `list` and `wait` take every child.  A child's `state` is what
its program reports (`working`, `done`, `idle`, `blocked`, `error`), `null`
when it reports nothing, or `exited`.

The agent has to be told that the command is there.  A line in the file it
reads on its own, `CLAUDE.md` or `AGENTS.md`, or in the prompt, does it:

```
You can hand work to other agents with the shell command `ghostel-agents`
(see `ghostel-agents help`).  Start one per independent task, `wait` for
them, `read` what they did, and `kill` them when you are done.
```

The dashboard lists children under the agent that started them, and the
family is sorted by its most urgent member, so a child that waits for you
brings its parent up with it:

```
 Status v            Host           Title                          Directory
 working             local          Release 2.4                    ~/src/web
 blocked:permission  local          └ Flaky checkout test          ~/src/web
 working             local          └ *codex: api*                 ~/src/api
 idle                local          Terraform review               ~/src/infra
```

`c` on a row starts a child of that agent yourself: in the background, in the
parent's directory, and in the parent's Emacs when the row is of another
machine.  The parent finds it with `ghostel-agents list` like the ones it
started.

### Limits

| Option | |
|---|---|
| `ghostel-agents-max-depth` | Generations of children agents may start.  1 (default): your agents start children, and those start none.  0: no agent starts another |
| `ghostel-agents-max-children` | Live children one agent may have at a time (5) |
| `ghostel-agents-steer-blocked` | What a blocked child may be waiting for and still hear from its parent.  Default `(question)` |
| `ghostel-agents-wait-grace` | Seconds a child may take to report work after it was told something (30).  `wait` takes it for busy that long, and a program that never reports its status counts as finished afterwards |

An agent reaches only its own descendants: not its parent, not its siblings,
not your other terminals.  And `send` and `key` are refused while the child is
blocked on anything but a question: a permission or a login it asks for is
yours to give, in its terminal.  Add `permission` to
`ghostel-agents-steer-blocked` if you want agents to answer those for their
children.

These are guard rails against an agent that means well, not a sandbox.  The
command talks to Emacs through `emacsclient`, and a program that can run
`emacsclient` as you can evaluate anything in your Emacs, with or without this
package.

### What it needs

- The Emacs that hosts the terminal runs a server on a local socket: it is a
  daemon, or `(server-start)` is in your init file.
- `emacsclient`, `base64`, `mktemp` and `sed` on that machine.  The
  `emacsclient` next to the running Emacs is used when there is one.
- A terminal whose shell is on that machine.  Agents started through TRAMP
  get no `ghostel-agents` command, since their shell cannot reach the socket.

The command is a shell script that Emacs writes to
`ghostel-agents-cli-directory` (`~/.emacs.d/ghostel-agents/`), in `bin/`.  For
each call it runs

```
emacsclient -s SOCKET -e '(progn (require (quote ghostel-agents)) (ghostel-agents--cli "BASE64" ...))'
```

with its arguments as base64, and prints the answer that Emacs writes to a
temporary file.  The terminal's environment tells it which terminal it is in
(`GHOSTEL_AGENTS_ID`) and where the Emacs is (`GHOSTEL_AGENTS_SOCKET`,
`GHOSTEL_AGENTS_EMACSCLIENT`).

- **`ghostel-agents: command not found`**: the startup files of your shell
  replace `PATH` instead of adding to it.  Put the `bin` directory above on it
  there.
- **`the Emacs of this terminal does not answer`**: no server is running in
  it; see above.
- **`wait` returns while a child still works**: its program does not report
  its status, see [Claude Code and OSC 7501](#claude-code-and-osc-7501).
  `read` shows what it is doing.

## Other machines

There are two ways to run an agent on another machine.  Choose with
`ghostel-agents-remote-mode`.

### In the remote Emacs daemon (`daemon`, the default)

The terminal lives in the Emacs daemon on the other machine and goes on when
this Emacs exits or the connection drops.

1. Install ghostel and ghostel-agents in the Emacs on that machine as well, and
   run it as a daemon (`emacs --daemon`).
2. Make sure `ssh HOST emacsclient -e t` prints `t` from this machine.
3. List the machine here:

```elisp
(setq ghostel-agents-remote-hosts
      '("devbox"                                  ; what you would type after ssh
        ("gpu1" :directory "~/ml")                ; default directory for new agents
        ("mac-mini" :emacsclient "/opt/homebrew/bin/emacsclient")))
```

The dashboard then lists the terminals of those daemons next to your own, and
`A` (`ghostel-agents-start-remote`) starts an agent there.  The agent's entry
in *this* Emacs's `ghostel-agents-alist` is sent along, so the other machines
need no configuration of their own.

[Children](#child-agents) of an agent there live in that daemon too.  What
they may start comes from its own `ghostel-agents-alist` and its own limits,
and it has to have a ghostel-agents that knows about children.

`RET` on a remote row attaches: it opens a ghostel terminal here that runs
`ssh -t HOST emacsclient -t` with the agent's buffer selected.  Kill that
terminal's buffer to detach; the agent goes on in the daemon.  What you type
goes to the agent as usual.  Keys that ghostel keeps for this Emacs (`C-x`,
`M-x`, ...) reach the other one after `C-q`, or all of them in
`M-x ghostel-char-mode`.  To get the command instead of a terminal:

```elisp
(setq ghostel-agents-remote-visit-function #'ghostel-agents-show-attach-command)
```

Remote status is fetched when you open the dashboard and when you press `g`;
answers are reused for `ghostel-agents-remote-cache-seconds` (5).  To keep it
current while the dashboard is on screen:

```elisp
(setq ghostel-agents-remote-poll-interval 15)
```

A machine that does not answer shows as `unreachable` with the reason, and
never blocks Emacs: every request runs in the background and gives up after
`ghostel-agents-remote-timeout` seconds (15).

If one configuration is shared by all your machines, the list may name the
machine Emacs is running on; it is skipped (`ghostel-agents-skip-local-host`).

### Through TRAMP (`tramp`)

The terminal lives in this Emacs and its shell runs on the other machine.
Nothing has to be installed there.

```elisp
(setq ghostel-agents-remote-mode 'tramp)
```

`ghostel-agents-start-remote` then asks for a directory with TRAMP completion.
Giving `ghostel-agents-start` a TRAMP directory such as `/ssh:devbox:~/src/api`
does the same without changing the option.  These terminals are local buffers:
the host column shows them as `ssh:devbox`, and `RET` switches to them.

### Troubleshooting

- **`unreachable`, `emacsclient: command not found`**: a login without a
  terminal often has a shorter `PATH`.  Give the full file name, for all hosts
  with `ghostel-agents-remote-emacsclient` or for one with `:emacsclient`.
- **`unreachable`, `can't find socket`**: no daemon is running there, or it
  uses a named socket: `:emacsclient "emacsclient -s work"`.
- **`ghostel-agents is not on the load-path of the Emacs there`**: install the
  package on that machine too.
- **ssh asks for a password**: the dashboard runs ssh with `BatchMode=yes`
  (`ghostel-agents-ssh-args`), so use keys, an agent or Tailscale SSH.  A
  `ControlMaster` in your ssh configuration makes every request quick.
- **The attached frame has no colors or does not start**: the terminal sets
  `TERM=xterm-256color` (`ghostel-agents-attach-term`) because the other machine
  may lack ghostel's terminfo entry.  Set it to nil to use `ghostel-term`.
- **The attached terminal closes at once**: the daemon opens the terminal of
  the ssh session by name, and some ssh servers, Tailscale SSH for one, hand
  out a terminal that root owns.  Attaching then runs emacsclient under
  `script(1)` from util-linux, which makes a terminal the daemon may open, so
  that program must be installed there.

### What goes over the wire

For each request this Emacs runs

```
ssh -o BatchMode=yes -o ConnectTimeout=5 HOST \
  emacsclient -e '(progn (require (quote ghostel-agents)) (ghostel-agents--serve "BASE64"))'
```

The request and the answer are base64 of a printed Lisp list, so they pass
through any login shell and any locale unchanged.  The daemon reads the
request as data and answers two operations: `dump`
(`ghostel-agents--dump-statuses`) and `start`
(`ghostel-agents--remote-start`, which also takes the parent of a child that
you start with `c`).  To see what a daemon would report, run on
that machine:

```
emacsclient -e '(ghostel-agents--dump-statuses)'
```

Attaching runs `ssh -t HOST` with `emacsclient -t -e`, which selects the
buffer whose name it gets as base64.  That command is the argument of a
one-line `sh` script (`ghostel-agents--attach-script`) that only decides
whether it needs a terminal of its own.

## Out of scope

- Keeping agents alive across a restart of the Emacs daemon they run in.
- Deciding what agents do with one another.  ghostel-agents starts children,
  lists them and passes text along; the plan is the agent's.
- An IDE bridge; use one that works with ghostel buffers.

## Development

```
make compile      # byte-compile, warnings are errors
make lint         # checkdoc
make test         # all tests
make test-quick   # only the tests that start no terminal
```

The Makefile expects ghostel and compat where straight.el builds them; see its
first lines for other setups.  `make test` starts real ghostel terminals, a
throwaway Emacs daemon reached through a stand-in for ssh, a server in the
test Emacs for a stand-in agent to start a child through, and a TRAMP
connection to this machine, so nothing leaves it.

## License

MIT, see [LICENSE](LICENSE).
