# agent-shell-overview

An overview of the [agent-shell](https://github.com/xenodium/agent-shell)
sessions, in a side window of Emacs. Each session shows its state (working,
waiting for an answer, done, idle), title, last activity, idle time and
directory, grouped by project, with worktrees under their main project, or
listed as one (`agent-shell-overview-group-by-project`, toggled with `G`).
From the list, you preview a session, jump to it, interrupt, reload, restart,
kill, mark it unread or mute it; a muted session never asks for attention and
moves to a Parked group, or to the bottom of its project
(`agent-shell-overview-parked-group`, toggled with `P`). The rows of the sessions shown in a window of the
frame are tinted. At the bottom or top of the frame the overview is a table; on the left
or right, a narrow list, detailed, standard or compact
(`agent-shell-overview-compact`, cycled with `C`).

Horizontal layout (a panel at the top or bottom of the frame):

![The overview as a table at the bottom of the frame](screenshot.png)

Vertical layout (a panel on the left or right side):

![The overview as a narrow list on the right side](screenshot-side.png)

The sessions in these screenshots are made up.

## Install

Not on MELPA yet. Once it is: `M-x package-install RET agent-shell-overview`.

With `use-package` (Emacs 30 or later):

```elisp
(use-package agent-shell-overview
  :vc (:url "https://github.com/fjolliton/agent-shell-overview")
  :bind ("C-c o" . agent-shell-overview)
  :custom (agent-shell-overview-side 'right)  ; bottom (default), top, left
  :config
  (agent-shell-overview-tracking-mode 1))
```

`agent-shell-overview-tracking-mode` follows the shells' turns to tell which
ones finished unseen. The overview enables it when first shown; enabling it at
startup also catches the turns that end before then.

Any key will do; the author binds `agent-shell-overview` to `F10` and
`agent-shell-overview-cycle-side` to `S-F10`.

## Keys

| Key           | Action                                            |
|---------------|---------------------------------------------------|
| `RET`         | Show the session and select it                    |
| `S-RET`       | Show the session, select it, close the overview   |
| `1`–`9`, `0`  | Show the first ten shells, as `RET`               |
| `SPC`         | Show the session, keeping the focus               |
| `n` / `p`     | Next / previous session, shown                    |
| `TAB` / `S-TAB` | Next / previous session asking for attention    |
| `TAB` on a group | Fold or unfold the group (`S-TAB`: all)        |
| `S` / `f`     | Cycle the sort / the filter                       |
| `G`           | Group by project, or list all sessions as one     |
| `P`           | Parked sessions apart, or with the others         |
| `C`           | Detailed, standard or compact list on the side    |
| `u`           | Mark unread / read                                |
| `z`           | Mute / unmute                                     |
| `T`           | Set the session's topic, or rename the topic on its header |
| `k`           | Kill                                              |
| `c` / `N`     | New shell / new shell in the project and topic at point |
| `r` / `R`     | Reload (resume the session) / restart (new one)   |
| `m` / `M`     | Set the session mode / model                      |
| `C-c C-c`     | Interrupt                                         |
| `t` / `l`     | View traffic / toggle logging                     |
| `w`           | Move the overview to the next side                |
| `g` / `q`     | Refresh / close                                   |
| `mouse-1` / `mouse-3` | Show the session / context menu           |

## Topics

A session can have a topic, set with `T` (or `M-x agent-shell-overview-set-topic`
in the shell itself), which completes on the topics of the project's other
sessions; an empty answer clears it. Within a project group, the sessions of each topic are listed under a
foldable header of their own, which takes the place of the topic's first session
among the sessions without a topic, in the current sort; parked sessions come
last, in the group as in each topic. A session in the Parked group, or any
session when the overview does not group by project, shows its topic after its location instead (`~/ns · PAC files`). The topic is the buffer-local
variable `agent-shell-overview-topic`, which the package does not save: to keep
it across restarts, save it from `agent-shell-overview-topic-functions`, which
runs after it changes, and restore it as you would the mute state. Rows from
`agent-shell-overview-entry-functions` have a topic through their `:topic` key,
and `T` changes it through their `:set-topic` function, called with the entry
and the new topic (nil to clear it); without one, their topic cannot be changed
from the overview.

`T` on the header of a topic renames it: every session of the project with that
topic takes the new name, including the folded or filtered ones and those in the
Parked group. An existing name merges the two topics, and an empty one clears
the topic of all of them. The message counts the sessions renamed, and the
entries left as they were for lack of `:set-topic`.

`N` on a session starts a new one in its project with its topic; on the header
of a topic, a new session in that topic; on the header of a project, a new
session in that project without a topic.

## Customization

`M-x customize-group RET agent-shell-overview` lists every option; their
docstrings give the details. The keys in parentheses change the setting for
the session.

| Option                                  | Default       | What it sets                                         |
|-----------------------------------------|---------------|------------------------------------------------------|
| `agent-shell-overview-side`             | `bottom`      | Side the overview opens on (`w` cycles it)           |
| `agent-shell-overview-vertical-width`   | `40`          | Width of the overview on the left or right side      |
| `agent-shell-overview-compact`          | `nil`         | Detailed, standard or compact list on the side (`C`) |
| `agent-shell-overview-group-by-project` | `t`           | Rows grouped by project, or one list (`G`)           |
| `agent-shell-overview-parked-group`     | `t`           | Parked rows apart, or with their project (`P`)       |
| `agent-shell-overview-default-sort`     | `age`         | Sort the overview starts with (`S` cycles it)        |
| `agent-shell-overview-sorts`            | all four      | Sorts `S` cycles through: age, name, state, activity |
| `agent-shell-overview-default-filter`   | `all`         | Filter the overview starts with (`f` cycles it)      |
| `agent-shell-overview-filters`          | four          | Filters `f` cycles through, each a set of states     |
| `agent-shell-overview-attention-states` | blocked, done | States that ask for attention (`TAB` stops there)    |
| `agent-shell-overview-poll-interval`    | `1`           | Seconds between two polls of the shells' states      |

The columns (`agent-shell-overview-columns`) and the states
(`agent-shell-overview-states`) are options too; see Extending below.

## Extending

States, columns and extra rows are open to extensions; see the Commentary of
`agent-shell-overview.el` and the docstrings of the variables below. For
example, a state of your own and a column (complete versions of both are in
[`extras/`](#extras)):

```elisp
(add-hook 'agent-shell-overview-state-functions
          (lambda (buffer) (and (my-agent-crashed-p buffer) 'crashed)))
(push '(crashed "⚠" "Crashed" agent-shell-overview-blocked nil)
      agent-shell-overview-states)
(push 'crashed agent-shell-overview-attention-states)
(agent-shell-overview-add-column
 '("Mem" 5 my-memory-cell :right-align t :pad-right 2)
 'agent-shell-overview-column-title)
```

Rows that are not shell buffers come from `agent-shell-overview-entry-functions`;
`agent-shell-overview-refresh-hook` runs on each polling tick;
`agent-shell-overview-mute-functions` runs after a shell is muted or unmuted,
and `agent-shell-overview-topic-functions` after its topic changes.
Projects come from project.el, so `.project` files and `project-find-functions`
apply; `agent-shell-overview-worktree-functions` lifts a worktree to its main
project (git worktrees, also of bare repositories, by default).
`agent-shell-overview-start-time-function` tells when a shell started, which
then orders the `age` sort, for instance to keep the age of a resumed session.
`agent-shell-overview-display-buffer` shows a buffer next to the overview,
keeping the focus there, as the `:preview` of an entry may.
A shell resuming a session that replays its history shows no time until its
next turn, unless its buffer sets `agent-shell-overview-restored-time` to the
time of the last activity of the saved session.

`agent-shell-overview-directory-functions` tells where a shell works when that
is not its cwd, for instance a worktree its session entered, which then gives
its project group and location. `agent-shell-overview-detail-functions` adds
text after the location, such as the diff size or pull request of a checkout,
with faces of its own; on a side it is right-aligned on the location line. A
segment of any cell with an `agent-shell-overview-action` text property is
clickable: a click calls that function with the row instead of going to the
shell. In the compact mode, only the segments of the detail with an
`agent-shell-overview-essential` text property are shown. Both hooks run at
every redraw, so they must only read cached data.

```elisp
(add-hook 'agent-shell-overview-detail-functions
          (lambda (id)
            (when-let* ((pr (my-cached-pull-request id)))
              (propertize (format "#%d" (car pr))
                          'face 'link 'mouse-face 'link
                          'help-echo (cdr pr)
                          'agent-shell-overview-action
                          (lambda (_id) (browse-url (cdr pr)))))))
```

A built-in command can be varied by binding the variables it reads. This `N`
starts a fresh Claude Code session in the project of the row at point, without
any prompt:

```elisp
(defun my-new-in-project ()
  "Start a fresh Claude Code session in the project of the row at point."
  (interactive)
  (let ((agent-shell-preferred-agent-config 'claude-code)
        (agent-shell-session-strategy 'new)
        (agent-shell-context-sources nil))
    (agent-shell-overview-new-in-project)))

(keymap-set agent-shell-overview-mode-map "N" #'my-new-in-project)
```

`agent-shell-preferred-agent-config` picks the agent without asking,
`agent-shell-session-strategy` set to `new` never offers to resume a session,
and `agent-shell-context-sources` set to nil takes no context (file, region,
error) from the window the shell starts from.

## Extras

The `extras/` directory holds optional add-ons, crash detection, a memory
column, and saved and shelved sessions, each a global minor mode, off until
enabled. They are not on the `load-path` of the package; add the directory to
use them:

```elisp
(add-to-list 'load-path
             (expand-file-name "extras" (file-name-directory
                                         (locate-library "agent-shell-overview"))))
(require 'agent-shell-overview-crash)
(agent-shell-overview-crash-mode 1)
(require 'agent-shell-overview-memory)
(agent-shell-overview-memory-mode 1)
(require 'agent-shell-overview-sessions)
(agent-shell-overview-sessions-mode 1)
```

See [extras/README.md](extras/README.md) for what they do and how to configure
them.

## Known limitations

- A turn the agent starts on its own, without a prompt from you, shows as
  Idle while it runs and is never marked Done: agent-shell reports a shell as
  busy only while a prompt is in progress.
- Questions from the agent (permissions, elicitations) emit no event; the
  overview sees them on its next poll, within a second.
- A session restored without replaying its history (agent-shell's default
  `minimal` restore, with agents supporting `session/resume`) shows the time
  of its restore as its last activity.
- Worktrees are grouped under their main project for git only; other version
  control systems need a function on `agent-shell-overview-worktree-functions`.
- The overview redraws only in its side window: shown in an ordinary window,
  it doesn't follow `G`, `P`, `S` or `f` until it is back in its panel.
- The session title is read from agent-shell's internal state; if that
  changes upstream, the overview falls back to the buffer name.

## Authorship

This package was written by Claude, Anthropic's AI model, on behalf of
Frédéric Jolliton, who reviews and maintains it.
