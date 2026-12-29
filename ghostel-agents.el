;;; ghostel-agents.el --- Dashboard and launcher for agents in ghostel terminals -*- lexical-binding: t; -*-

;; Copyright (C) 2026 parsnips

;; Author: parsnips
;; URL: https://github.com/parsnips/ghostel-agents
;; Version: 0.1.0
;; Keywords: terminals, tools, processes
;; Package-Requires: ((emacs "29.1") (ghostel "0.65.0"))
;; SPDX-License-Identifier: MIT

;; This file is NOT part of GNU Emacs.

;;; License:

;; Permission is hereby granted, free of charge, to any person obtaining a copy
;; of this software and associated documentation files (the "Software"), to deal
;; in the Software without restriction, including without limitation the rights
;; to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
;; copies of the Software, and to permit persons to whom the Software is
;; furnished to do so, subject to the following conditions:

;; The above copyright notice and this permission notice shall be included in
;; all copies or substantial portions of the Software.

;; THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
;; IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
;; FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE
;; AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
;; LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
;; OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
;; SOFTWARE.

;;; Commentary:

;; An ibuffer-style dashboard of every ghostel terminal, in this Emacs
;; and in the Emacs daemons of other machines, with the status each
;; program reports (OSC 7501, see `ghostel-program-status'), and
;; commands that start an agent such as Claude Code or Codex in a new
;; terminal with an optional prompt.
;;
;;   M-x ghostel-agents-list          The dashboard
;;   M-x ghostel-agents-start         Start an agent in a new terminal
;;   M-x ghostel-agents-start-remote  Start one on another machine
;;
;; Agents are listed in `ghostel-agents-alist', machines in
;; `ghostel-agents-remote-hosts'.
;;
;; A machine in `ghostel-agents-remote-hosts' runs an Emacs daemon that
;; has this same file on its `load-path'.  This Emacs talks to it with
;;
;;   ssh HOST emacsclient -e '(ghostel-agents--serve "REQUEST")'
;;
;; where REQUEST and the answer are base64 text, so that neither the
;; remote shell nor the locale of the ssh session can mangle them.
;; `ghostel-agents--dump-statuses' and `ghostel-agents--remote-start'
;; do the work on the far side.
;;
;; An agent started here can start agents of its own, its children,
;; and read and steer them, with the shell command `ghostel-agents'
;; that its terminal finds on PATH:
;;
;;   ghostel-agents spawn claude "Review the open pull requests"
;;
;; The command asks the Emacs that hosts the terminal through
;; emacsclient; `ghostel-agents--cli' answers it.  The dashboard lists
;; children under the agent that started them.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'format-spec)
(require 'json)
(require 'project)
(require 'server)
(require 'tabulated-list)
(require 'ghostel)

(defvar ghostel--term)
(declare-function ghostel--copy-all-text "ghostel-module")


;;; Customization

(defgroup ghostel-agents nil
  "Dashboard and launcher for agents running in ghostel terminals."
  :group 'ghostel
  :prefix "ghostel-agents-")

(defcustom ghostel-agents-alist
  '(("claude" :command "claude")
    ("codex" :command "codex")
    ("opencode" :command "opencode" :prompt-flag "--prompt"))
  "Agents `ghostel-agents-start' can launch.
Each element is (NAME . PLIST).  NAME is what you pick at the prompt.
PLIST has these keys, all optional:

`:command'       Shell command line that starts the agent, default NAME.
                 It is typed into the shell as is, so it may carry
                 arguments: \"claude --model opus\".
`:prompt-style'  How the prompt reaches the agent.  `argument', the
                 default, appends it to the command line as one quoted
                 word.  `follow-up' starts the agent without it and
                 types it as a line once the agent is up.
`:prompt-flag'   Option to put before the prompt with the `argument'
                 style, such as \"--prompt\".
`:prompt-delay'  Seconds to wait before a `follow-up' prompt is typed,
                 default `ghostel-agents-follow-up-delay'.
`:env'           List of \"KEY=VALUE\" strings for the terminal's
                 environment, added to `ghostel-agents-environment'.
                 A bare \"KEY\" unsets the variable."
  :type '(alist :key-type (string :tag "Name")
                :value-type
                (plist :key-type symbol
                       :options ((:command string)
                                 (:prompt-style (choice (const argument)
                                                        (const follow-up)))
                                 (:prompt-flag string)
                                 (:prompt-delay number)
                                 (:env (repeat string))))))

(defcustom ghostel-agents-environment nil
  "Environment variables for every terminal `ghostel-agents-start' creates.
A list of \"KEY=VALUE\" strings; a bare \"KEY\" unsets the variable.
They are set with `ghostel-pre-spawn-hook', so the shell and
everything started from it sees them.

Some versions of Claude Code report their status (OSC 7501) reliably
only with CLAUDE_CODE_DISABLE_AGENT_VIEW=1; that is one use of this
list, or of the `:env' key in `ghostel-agents-alist'."
  :type '(repeat string))

(defcustom ghostel-agents-buffer-name-format "*%a: %d*"
  "Name of the buffer of a new agent terminal.
A `format-spec' string: %a is the agent's name and %d the last
component of the directory it starts in."
  :type 'string)

(defcustom ghostel-agents-shell-settle-time 1.0
  "Seconds a new shell must stay quiet before the agent command is typed.
Only for a shell that does not mark its prompt (OSC 133); with ghostel's
shell integration the command is typed as soon as the first prompt is
drawn."
  :type 'number)

(defcustom ghostel-agents-shell-ready-timeout 10
  "Seconds to wait for a new shell before typing the agent command anyway."
  :type 'number)

(defcustom ghostel-agents-follow-up-delay 3
  "Seconds between starting an agent and typing a `follow-up' prompt.
See `:prompt-style' in `ghostel-agents-alist'."
  :type 'number)

(defcustom ghostel-agents-status-priority '(blocked error working done idle)
  "Program states, most urgent first.
The dashboard sorts by it, and a terminal that holds several status
records shows the one whose state comes first here, unless the
program's own record is as urgent."
  :type '(repeat (choice (const blocked) (const error) (const working)
                         (const done) (const idle))))

(defcustom ghostel-agents-status-faces
  '((blocked . error) (error . error) (working . warning)
    (done . success) (idle . shadow))
  "Face for each program state in the dashboard."
  :type '(alist :key-type symbol :value-type face))

(defcustom ghostel-agents-auto-refresh t
  "Whether the dashboard follows the terminals of this Emacs by itself.
When non-nil it is redrawn shortly after a program reports a new
status and after a terminal is created, exits or is killed.  Other
machines are asked only by \\<ghostel-agents-list-mode-map>\\[ghostel-agents-refresh] \
and `ghostel-agents-remote-poll-interval'."
  :type 'boolean)

(defcustom ghostel-agents-refresh-delay 0.25
  "Seconds the dashboard waits to redraw after something changed.
Changes during the wait are drawn together."
  :type 'number)

(defcustom ghostel-agents-remote-hosts nil
  "Machines whose Emacs daemon the dashboard lists and can start agents in.
Each element is HOST or (HOST . PLIST).  HOST is what you would give
ssh: a name from your ssh configuration, a Tailscale name, user@host.
PLIST has these keys, all optional:

`:emacsclient'  Command that reaches the daemon on that machine, in
                place of `ghostel-agents-remote-emacsclient'.
`:directory'    Directory offered when you start an agent there,
                default \"~/\".

The Emacs daemon of each machine needs ghostel-agents on its
`load-path'."
  :type '(repeat (choice (string :tag "Host")
                         (cons :tag "Host with options"
                               (string :tag "Host")
                               (plist :key-type symbol
                                      :options ((:emacsclient string)
                                                (:directory string)))))))

(defcustom ghostel-agents-remote-mode 'daemon
  "Where `ghostel-agents-start-remote' puts the terminal.
`daemon' starts it in the Emacs daemon of the other machine, where
it lives on when this Emacs exits.  `tramp' starts it in this Emacs
with the shell running on the other machine through TRAMP."
  :type '(choice (const :tag "In the remote Emacs daemon" daemon)
                 (const :tag "In this Emacs, through TRAMP" tramp)))

(defcustom ghostel-agents-tramp-method "ssh"
  "TRAMP method for the `tramp' value of `ghostel-agents-remote-mode'."
  :type 'string)

(defcustom ghostel-agents-skip-local-host t
  "Whether to leave this machine out of `ghostel-agents-remote-hosts'.
With one configuration shared by several machines the list names the
machine Emacs runs on as well; its terminals are listed already."
  :type 'boolean)

(defcustom ghostel-agents-ssh-program "ssh"
  "Program that runs a command on another machine."
  :type 'string)

(defcustom ghostel-agents-ssh-args
  '("-o" "BatchMode=yes" "-o" "ConnectTimeout=5")
  "Arguments for `ghostel-agents-ssh-program' when it asks a daemon something.
They come before the host.  BatchMode keeps ssh from waiting for a
password nobody can type."
  :type '(repeat string))

(defcustom ghostel-agents-ssh-attach-args '("-t")
  "Arguments for `ghostel-agents-ssh-program' when it attaches to a daemon.
They come before the host and must make ssh allocate a terminal."
  :type '(repeat string))

(defcustom ghostel-agents-remote-emacsclient "emacsclient"
  "Command that reaches the Emacs daemon on another machine.
It is put into the command line ssh runs there as is, so it may be a
full file name, which a login without a terminal often needs, and may
carry arguments: \"/usr/local/bin/emacsclient -s work\"."
  :type 'string)

(defcustom ghostel-agents-remote-timeout 15
  "Seconds to wait for another machine to answer."
  :type 'number)

(defcustom ghostel-agents-remote-cache-seconds 5
  "Seconds an answer from another machine stays fresh.
\\<ghostel-agents-list-mode-map>\\[ghostel-agents-refresh] within that \
time shows it again without asking; with a prefix
argument it asks regardless."
  :type 'number)

(defcustom ghostel-agents-remote-poll-interval nil
  "Seconds between questions to the other machines, or nil to ask on demand.
They are asked only while a window shows the dashboard."
  :type '(choice (const :tag "Only on demand" nil) number))

(defcustom ghostel-agents-ssh-config-file "~/.ssh/config"
  "File whose Host entries `ghostel-agents-start-remote' offers, or nil."
  :type '(choice (const :tag "None" nil) file))

(defcustom ghostel-agents-remote-visit-function #'ghostel-agents-attach
  "Function that shows a terminal of another machine's Emacs daemon.
Called with the host and the buffer name there."
  :type '(choice (function-item :tag "Open a frame of that Emacs in a terminal"
                                ghostel-agents-attach)
                 (function-item :tag "Show and copy the command to attach"
                                ghostel-agents-show-attach-command)
                 function))

(defcustom ghostel-agents-attach-term "xterm-256color"
  "TERM for the terminal `ghostel-agents-attach' opens, or nil.
Nil uses `ghostel-term', whose default the other machine knows only
once ghostel's terminfo entry is installed there."
  :type '(choice (const :tag "As ghostel-term" nil) string))

(defcustom ghostel-agents-attach-after-start nil
  "Whether to attach to an agent right after starting it in another daemon."
  :type 'boolean)

(defcustom ghostel-agents-max-depth 1
  "How many generations of children agents may start.
An agent you start is generation 0.  With 1, the default, it may start
children and they may start none; with 0 no agent starts another.
What you start yourself is not counted."
  :type 'natnum)

(defcustom ghostel-agents-max-children 5
  "How many live children an agent may have at a time."
  :type 'natnum)

(defcustom ghostel-agents-wait-grace 30
  "Seconds an agent may take to report work after it was told something.
That long after a child was started with a prompt or was sent text,
`ghostel-agents wait' takes it for busy though it reports nothing yet.
A program that never reports its status (OSC 7501) counts as finished
once the time is up."
  :type 'number)

(defcustom ghostel-agents-steer-blocked '(question)
  "What a blocked child may be waiting for and still hear from its parent.
A list of the kinds a program reports along with the `blocked' state:
`question', `permission' and `auth'.  A child blocked for a kind that
is not listed, or for none, takes input from you alone.  Without
`permission' here an agent cannot grant its child what the child has
to ask you for."
  :type '(set (const question) (const permission) (const auth)))

(defcustom ghostel-agents-read-lines 200
  "How many lines of a child's terminal `ghostel-agents read' prints."
  :type 'natnum)

(defcustom ghostel-agents-cli-directory
  (locate-user-emacs-file "ghostel-agents/")
  "Directory that holds the shell command `ghostel-agents', in bin/.
The command is written there when an agent is started, and its
directory is put first on PATH in the agent's terminal."
  :type 'directory)


;;; Variables

(defconst ghostel-agents-buffer-name "*ghostel-agents*"
  "Name of the dashboard buffer.")

(defvar-local ghostel-agents-agent nil
  "Name of the agent `ghostel-agents-start' launched in this terminal.")

(defvar-local ghostel-agents-id nil
  "Id of this terminal among the ones ghostel-agents started, a string.
The shell command `ghostel-agents' names terminals by it.")

(defvar-local ghostel-agents-parent nil
  "The `ghostel-agents-id' of the terminal whose agent started this one.
Nil for an agent you started.")

(defvar-local ghostel-agents--depth 0
  "Generation of this terminal's agent: 0 for one you started.")

(defvar-local ghostel-agents--told nil
  "When the agent in this terminal was last told something, or nil.
A `float-time', set when it starts with a prompt and when text is sent.")

(defvar-local ghostel-agents--worked nil
  "Non-nil once the agent reported work after `ghostel-agents--told'.")

(defvar ghostel-agents-agent-history nil
  "Minibuffer history of agent names.")

(defvar ghostel-agents-prompt-history nil
  "Minibuffer history of prompts given to agents.")

(defvar ghostel-agents-host-history nil
  "Minibuffer history of hosts.")

(defvar ghostel-agents-directory-history nil
  "Minibuffer history of directories on other machines.")

(defvar ghostel-agents--remote (make-hash-table :test #'equal)
  "What each remote host last answered.
Maps the host to a plist: `:time' the answer came, as `float-time';
`:records' it held, or `:error', a string, when it failed; and
`:process' while a question is on its way.")

(defvar ghostel-agents--redisplay-timer nil
  "Timer of the pending dashboard redraw, or nil.")

(defvar ghostel-agents--poll-timer nil
  "Timer behind `ghostel-agents-remote-poll-interval', or nil.")

(defvar-local ghostel-agents--filter nil
  "What the dashboard is narrowed to.
Nil for everything, (status . STATE) or (host . NAME).")


;;; Small helpers

(defun ghostel-agents--sh-quote (string)
  "Return STRING quoted as one word for a POSIX shell."
  (concat "'" (string-replace "'" "'\\''" string) "'"))

(defun ghostel-agents--clean (value)
  "Return VALUE as one line of plain text, or nil when it is not a string."
  (and (stringp value)
       (string-trim
        (replace-regexp-in-string "[\n\r\t\f\v]+" " "
                                  (substring-no-properties value)))))

(defun ghostel-agents--local-directory ()
  "Return a directory of this machine to run local programs in."
  (if (file-remote-p default-directory)
      (expand-file-name "~/")
    default-directory))

(defun ghostel-agents--live-p (buffer)
  "Return non-nil when the terminal in BUFFER still has a program to talk to."
  (and (buffer-live-p buffer)
       (or (process-live-p (get-buffer-process buffer))
           ;; A terminal bridged with `ghostel-make-terminal' has no process.
           (buffer-local-value 'ghostel--pty-out-function buffer))
       t))


;;; Status records

(defun ghostel-agents--state-rank (state)
  "Return the rank of STATE in `ghostel-agents-status-priority'.
Lower is more urgent; a state the list lacks ranks after all it has."
  (or (cl-position state ghostel-agents-status-priority)
      (length ghostel-agents-status-priority)))

(defun ghostel-agents--summary-entry (records)
  "Return the (ID . RECORD) of RECORDS that stands for the whole terminal.
RECORDS is a `ghostel-program-status' value.  That is the program's own
record, the one with the empty id, unless another is more urgent by
`ghostel-agents-status-priority'; then the newest of the most urgent."
  (let ((best (assoc "" records)))
    (dolist (entry records)
      (when (or (null best)
                (< (ghostel-agents--state-rank (plist-get (cdr entry) :state))
                   (ghostel-agents--state-rank (plist-get (cdr best) :state))))
        (setq best entry)))
    best))

(defun ghostel-agents--directory (directory)
  "Return DIRECTORY as the dashboard shows it.
A remote one loses its TRAMP prefix, which the host column shows."
  (directory-file-name
   (if (file-remote-p directory)
       (file-remote-p directory 'localname)
     (abbreviate-file-name directory))))

(defun ghostel-agents--buffer-record (buffer)
  "Return the status record of the ghostel terminal in BUFFER.
A plist of plain data, so that it can travel between Emacsen:
`:buffer' the buffer name; `:state', `:kind', `:progress', `:app',
`:title' and `:msg' from the record `ghostel-agents--summary-entry'
picks, `:title' falling back to the terminal title; `:directory';
`:host' and `:method' when the directory is remote; `:live' while the
terminal has a program; `:agent', the name it was launched under; and
`:id' and `:parent', its `ghostel-agents-id' and that of the terminal
whose agent started it."
  (with-current-buffer buffer
    (let* ((entry (ghostel-agents--summary-entry ghostel-program-status))
           (record (cdr entry))
           (remote (file-remote-p default-directory)))
      (list :buffer (substring-no-properties (buffer-name))
            :state (plist-get record :state)
            :kind (plist-get record :kind)
            :progress (plist-get record :progress)
            :app (ghostel-agents--clean
                  (and entry (ghostel-status-app (car entry))))
            :title (ghostel-agents--clean
                    (or (plist-get record :title) ghostel-title))
            :msg (ghostel-agents--clean (plist-get record :msg))
            :directory (ghostel-agents--directory default-directory)
            ;; TRAMP hands these out with text properties.
            :host (ghostel-agents--clean
                   (and remote (file-remote-p default-directory 'host)))
            :method (ghostel-agents--clean
                     (and remote (file-remote-p default-directory 'method)))
            :live (ghostel-agents--live-p buffer)
            :agent ghostel-agents-agent
            :id ghostel-agents-id
            :parent ghostel-agents-parent))))

(defun ghostel-agents--local-records ()
  "Return a record for every ghostel terminal of this Emacs.
Each is `ghostel-agents--buffer-record' with the buffer itself under `:buf'."
  (mapcar (lambda (buffer)
            (append (list :buf buffer) (ghostel-agents--buffer-record buffer)))
          (ghostel-buffer-list)))


;;; Launching

(defun ghostel-agents--agent-spec (agent)
  "Return the plist of AGENT in `ghostel-agents-alist', or nil."
  (cdr (assoc agent ghostel-agents-alist)))

(defun ghostel-agents--command-line (agent spec prompt)
  "Return the shell command line that starts AGENT, described by SPEC.
PROMPT, a string or nil, becomes an argument unless SPEC asks for a
follow-up line."
  (let ((command (or (plist-get spec :command) agent))
        (flag (plist-get spec :prompt-flag)))
    (if (and prompt (not (eq (plist-get spec :prompt-style) 'follow-up)))
        (concat command " " (and flag (concat flag " "))
                (ghostel-agents--sh-quote prompt))
      command)))

(defun ghostel-agents--buffer-name (agent directory)
  "Return the buffer name for AGENT started in DIRECTORY."
  (let ((base (file-name-nondirectory (directory-file-name directory))))
    (format-spec ghostel-agents-buffer-name-format
                 `((?a . ,agent)
                   (?d . ,(if (string-empty-p base) directory base))))))

(defun ghostel-agents--type-line (buffer text)
  "Type TEXT and Return into the terminal in BUFFER.
TEXT goes in as one paste, so a shell or an agent that knows bracketed
paste takes its newlines as text."
  (when (ghostel-agents--live-p buffer)
    (with-current-buffer buffer
      (ghostel-paste-string text)
      (ghostel-send-string "\r"))))

(defun ghostel-agents--when-ready (buffer function)
  "Call FUNCTION in BUFFER once the shell there waits for input.
That is when it marked a prompt (OSC 133), when it printed something
and then kept quiet for `ghostel-agents-shell-settle-time', or after
`ghostel-agents-shell-ready-timeout' at the latest.  FUNCTION is not
called when the terminal dies first.

Output is noticed at the process, not in the buffer: ghostel draws a
terminal no window shows only once one does, and a terminal started in
a daemon may never be looked at."
  (let* ((process (get-buffer-process buffer))
         (start (float-time))
         (output nil)
         (note (lambda (&rest _) (setq output (float-time))))
         (timer nil)
         (stop (lambda ()
                 (cancel-timer timer)
                 (when process
                   (remove-function (process-filter process) note)))))
    (when process
      (add-function :before (process-filter process) note))
    (setq timer
          (run-at-time
           0.1 0.1
           (lambda ()
             (if (not (ghostel-agents--live-p buffer))
                 (funcall stop)
               (with-current-buffer buffer
                 (let* ((now (float-time))
                        (quiet (and output (- now output))))
                   (when (or (and (ghostel-last-prompt)
                                  (or (null quiet) (>= quiet 0.1)))
                             (and quiet
                                  (>= quiet ghostel-agents-shell-settle-time))
                             (>= (- now start)
                                 ghostel-agents-shell-ready-timeout))
                     (funcall stop)
                     (with-demoted-errors "ghostel-agents: %S"
                       (funcall function)))))))))))

(defun ghostel-agents--buffer-by-id (id)
  "Return the terminal buffer whose `ghostel-agents-id' is ID, or nil."
  (and (stringp id)
       (seq-find (lambda (buffer)
                   (equal id (buffer-local-value 'ghostel-agents-id buffer)))
                 (ghostel-buffer-list))))

(defun ghostel-agents--new-id ()
  "Return an id that no terminal of this Emacs has."
  (let ((id nil))
    (while (or (null id) (ghostel-agents--buffer-by-id id))
      (setq id (format "%08x" (random #x100000000))))
    id))

(defun ghostel-agents--note-status (_id _old new)
  "Remember that the agent in this terminal reports work, when NEW says so.
For `ghostel-program-status-functions'."
  (when (and ghostel-agents-id (eq (plist-get new :state) 'working))
    (setq ghostel-agents--worked t)))

(defun ghostel-agents--launch (agent prompt directory
                                     &optional spec display parent)
  "Start AGENT in a new ghostel terminal in DIRECTORY and return its buffer.
PROMPT is the first thing to tell the agent, or nil.  SPEC describes
the agent as the plists of `ghostel-agents-alist' do; by default it is
looked up there.  DISPLAY is a `display-buffer' action that shows the
terminal, or nil to leave it in the background.  PARENT is the
`ghostel-agents-id' of the terminal whose agent this one is a child
of, or nil."
  (let* ((spec (or spec (ghostel-agents--agent-spec agent)))
         (prompt (and (stringp prompt) (not (string-blank-p prompt)) prompt))
         (default-directory
          (file-name-as-directory
           (expand-file-name (or directory default-directory))))
         (id (ghostel-agents--new-id))
         ;; The command reaches this Emacs through a socket and a file,
         ;; which a shell on another machine has not.
         (cli (and (not (file-remote-p default-directory))
                   (ghostel-agents--cli-directory)))
         (env (append (plist-get spec :env) ghostel-agents-environment
                      (and cli (ghostel-agents--cli-environment id))))
         (hook ghostel-pre-spawn-hook)
         ;; `process-environment' is bound to the child's environment
         ;; while the hook runs, and its first entry for a variable wins.
         (ghostel-pre-spawn-hook
          (cons (lambda ()
                  (setq process-environment (append env process-environment))
                  (when cli
                    (setenv "PATH" (concat cli path-separator
                                           (getenv "PATH")))))
                (if (or (functionp hook) (not (listp hook)))
                    (list hook)
                  hook)))
         (buffer (ghostel-create
                  (ghostel-agents--buffer-name agent default-directory)
                  display))
         (parent-buffer (ghostel-agents--buffer-by-id parent)))
    (add-hook 'ghostel-program-status-functions #'ghostel-agents--note-status)
    (with-current-buffer buffer
      (setq ghostel-agents-agent agent
            ghostel-agents-id id
            ghostel-agents-parent (and (stringp parent) parent)
            ghostel-agents--depth
            (cond (parent-buffer
                   (1+ (buffer-local-value 'ghostel-agents--depth
                                           parent-buffer)))
                  (parent 1)
                  (t 0))
            ghostel-agents--told (and prompt (float-time))))
    (ghostel-agents--when-ready
     buffer
     (lambda ()
       (ghostel-agents--type-line
        buffer (ghostel-agents--command-line agent spec prompt))
       (when (and prompt (eq (plist-get spec :prompt-style) 'follow-up))
         (run-at-time (or (plist-get spec :prompt-delay)
                          ghostel-agents-follow-up-delay)
                      nil #'ghostel-agents--type-line buffer prompt))))
    buffer))

(defun ghostel-agents--read-agent ()
  "Read the name of an agent in the minibuffer."
  (let ((names (mapcar #'car ghostel-agents-alist)))
    (completing-read (format-prompt "Agent" (car names)) names nil nil nil
                     'ghostel-agents-agent-history (car names))))

(defun ghostel-agents--read-prompt ()
  "Read a prompt for an agent in the minibuffer; nil when left empty."
  (let ((prompt (read-string "Prompt (empty for none): " nil
                             'ghostel-agents-prompt-history)))
    (and (not (string-blank-p prompt)) prompt)))

(defun ghostel-agents--default-directory ()
  "Return the directory to offer for a new agent.
The one of the terminal at point in the dashboard, else the current
project's root, else `default-directory'."
  (or (when-let* (((derived-mode-p 'ghostel-agents-list-mode))
                  (id (tabulated-list-get-id))
                  ((bufferp id))
                  ((buffer-live-p id)))
        (buffer-local-value 'default-directory id))
      (when-let* ((project (project-current)))
        (project-root project))
      default-directory))

;;;###autoload
(defun ghostel-agents-start (agent &optional prompt directory)
  "Start AGENT in a new ghostel terminal and switch to it.
AGENT names an entry of `ghostel-agents-alist'; any other name is run
as a command.  PROMPT, when non-nil and not blank, is the first thing
the agent is told.  The terminal starts in DIRECTORY, by default
`default-directory'; a TRAMP directory runs the agent on that host
with the terminal in this Emacs.  Return the terminal's buffer.

Interactively, read all three."
  (interactive
   (list (ghostel-agents--read-agent)
         (ghostel-agents--read-prompt)
         (read-directory-name "Directory: "
                              (ghostel-agents--default-directory) nil t)))
  (ghostel-agents--launch agent prompt directory nil
                          (append display-buffer--same-window-action
                                  '((category . comint)))))


;;; The far side: what a daemon answers

(defconst ghostel-agents--protocol 1
  "Version of the requests two Emacsen exchange.")

(defconst ghostel-agents--reply-marker "ghostel-agents-reply:"
  "Text that precedes an answer in what ssh prints.")

(defun ghostel-agents--encode (object)
  "Return OBJECT printed and encoded as base64."
  (let ((print-length nil)
        (print-level nil)
        (print-circle nil)
        (print-escape-newlines t))
    (base64-encode-string
     (encode-coding-string (prin1-to-string object) 'utf-8 t) t)))

(defun ghostel-agents--decode (string)
  "Return the object `ghostel-agents--encode' made STRING from."
  (car (read-from-string
        (decode-coding-string (base64-decode-string string) 'utf-8 t))))

;;;###autoload
(defun ghostel-agents--dump-statuses ()
  "Return the status record of every ghostel terminal of this Emacs.
A list of plists, see `ghostel-agents--buffer-record'.  Another Emacs
calls this through emacsclient for its dashboard."
  (mapcar #'ghostel-agents--buffer-record (ghostel-buffer-list)))

;;;###autoload
(defun ghostel-agents--remote-start (agent &optional prompt directory spec
                                           parent)
  "Start AGENT in a new background terminal of this Emacs.
PROMPT, DIRECTORY, SPEC and PARENT are as for `ghostel-agents--launch';
DIRECTORY defaults to the home directory.  Return the buffer name.
Another Emacs calls this through emacsclient."
  (buffer-name
   (ghostel-agents--launch agent prompt (or directory "~/") spec nil parent)))

;;;###autoload
(defun ghostel-agents--serve (payload)
  "Answer the request PAYLOAD of another Emacs and return the answer.
PAYLOAD is `ghostel-agents--encode' of (VERSION OPERATION . ARGUMENTS),
OPERATION being `dump' for `ghostel-agents--dump-statuses' or `start'
for `ghostel-agents--remote-start'.  The answer is
`ghostel-agents--reply-marker' and the encoding of (:ok VALUE) or
\(:error MESSAGE)."
  (concat
   ghostel-agents--reply-marker
   (ghostel-agents--encode
    (condition-case err
        (pcase-let ((`(,version ,operation . ,arguments)
                     (ghostel-agents--decode payload)))
          (unless (eql version ghostel-agents--protocol)
            (error "This Emacs speaks version %s of ghostel-agents, not %s"
                   ghostel-agents--protocol version))
          (list :ok
                (pcase operation
                  ('dump (ghostel-agents--dump-statuses))
                  ('start (apply #'ghostel-agents--remote-start arguments))
                  (_ (error "Unknown request %S" operation)))))
      (error (list :error (error-message-string err)))))))

;;;###autoload
(defun ghostel-agents--remote-select (payload)
  "Show the buffer whose encoded name is PAYLOAD in the selected window.
`ghostel-agents-attach' calls this in the frame it opens."
  (let ((name (ghostel-agents--decode payload)))
    (if (get-buffer name)
        (switch-to-buffer name)
      (message "ghostel-agents: no buffer named %s" name))
    nil))


;;; Children: what the command of an agent's terminal is answered

(defconst ghostel-agents--cli-script "#!/bin/sh
# ghostel-agents: start, watch, read and steer child agents from the
# terminal of an agent.  It asks the Emacs that hosts the terminal.
# ghostel-agents.el writes this file and overwrites what you change.

if [ -z \"$GHOSTEL_AGENTS_ID\" ]; then
  echo 'ghostel-agents: this is no terminal that ghostel-agents started' >&2
  exit 69
fi
if [ -z \"$GHOSTEL_AGENTS_SOCKET\" ]; then
  echo 'ghostel-agents: the Emacs of this terminal has no server socket' >&2
  exit 69
fi

# ask WORD...: hand the words to Emacs, print its answer and return the
# status it gives; 75 says not yet.
ask() {
  out=$(mktemp \"${TMPDIR:-/tmp}/ghostel-agents.XXXXXX\") || return 70
  expr='(progn (require (quote ghostel-agents)) (ghostel-agents--cli'
  for word in \"$out\" \"$GHOSTEL_AGENTS_ID\" \"$PWD\" \"$@\"; do
    expr=\"$expr \\\"$(printf %s \"$word\" | base64 | tr -d '\\n')\\\"\"
  done
  if ! problem=$(\"${GHOSTEL_AGENTS_EMACSCLIENT:-emacsclient}\" \\
                   -s \"$GHOSTEL_AGENTS_SOCKET\" -e \"$expr))\" 2>&1); then
    rm -f \"$out\"
    echo \"ghostel-agents: the Emacs of this terminal does not answer: $problem\" >&2
    return 69
  fi
  status=$(sed -n 1p \"$out\")
  case $status in
    0) sed 1d \"$out\" ;;
    75) ;;
    '' | *[!0-9]*)
      status=70
      echo 'ghostel-agents: the Emacs of this terminal gave no answer' >&2 ;;
    *) sed 1d \"$out\" >&2 ;;
  esac
  rm -f \"$out\"
  return \"$status\"
}

case $1 in
  wait)
    shift
    limit=
    if [ \"$1\" = --timeout ]; then
      case $2 in
        '' | *[!0-9]*)
          echo 'ghostel-agents: --timeout needs a number of seconds' >&2
          exit 64 ;;
      esac
      limit=$2
      shift 2
    fi
    start=$(date +%s)
    while :; do
      ask wait \"$@\"
      status=$?
      [ \"$status\" -eq 75 ] || exit \"$status\"
      if [ -n \"$limit\" ] && [ $(($(date +%s) - start)) -ge \"$limit\" ]; then
        ask list \"$@\"
        exit 124
      fi
      sleep 2
    done ;;
  *)
    ask \"$@\"
    exit $? ;;
esac
"
  "The shell command `ghostel-agents', which an agent runs in its terminal.
It hands its arguments to `ghostel-agents--cli' through emacsclient,
each as base64 text so that no shell and no reader can mangle them,
and prints what that writes to the file it names.")

(defconst ghostel-agents--cli-usage "\
usage: ghostel-agents COMMAND

  spawn [--dir DIR] AGENT [PROMPT]  start a child agent and print its id
  list [ID...]                      children and what they report, as JSON
  wait [--timeout SECONDS] [ID...]  return once no child is working
  read [--lines N] ID               print the end of a child's terminal
  send [--no-enter] ID TEXT         type TEXT to a child and press Enter
  key ID KEY...                     press keys in a child: enter escape tab
                                    backspace up down left right ctrl-c
  kill ID...                        end children, and theirs

Children are the agents this one started and the ones those started.
Without an ID, list and wait take all of them.  A child's state is
working, done, idle, blocked (it waits for an answer; kind says for
what), error, exited, or null when its program reports none.  With
--timeout, wait exits with status 124 when the time is up.  A child
blocked on a permission takes input from the user alone."
  "What `ghostel-agents help' prints, before the names of the agents.")

(defconst ghostel-agents--cli-keys
  '(("enter" "return") ("return" "return") ("escape" "escape")
    ("esc" "escape") ("tab" "tab") ("backspace" "backspace")
    ("up" "up") ("down" "down") ("left" "left") ("right" "right")
    ("ctrl-c" "c" "ctrl"))
  "Keys `ghostel-agents key' presses: (NAME . ARGUMENTS of `ghostel-send-key').")

(defun ghostel-agents--cli-directory ()
  "Write the shell command `ghostel-agents' and return its directory.
Return nil when it cannot be written."
  (let* ((directory (expand-file-name "bin" ghostel-agents-cli-directory))
         (file (expand-file-name "ghostel-agents" directory)))
    (condition-case nil
        (progn
          (unless (and (file-executable-p file)
                       (equal ghostel-agents--cli-script
                              (with-temp-buffer
                                (insert-file-contents file)
                                (buffer-string))))
            (make-directory directory t)
            (let ((coding-system-for-write 'utf-8-unix))
              (write-region ghostel-agents--cli-script nil file nil 'silent))
            (set-file-modes file #o755))
          directory)
      (file-error nil))))

(defun ghostel-agents--cli-environment (id)
  "Return the environment the command `ghostel-agents' needs in terminal ID.
A list of \"KEY=VALUE\" strings: the id, the socket of this Emacs's
server and the emacsclient that came with this Emacs, if it is found."
  (let ((client (seq-find #'file-executable-p
                          (list (expand-file-name "emacsclient"
                                                  invocation-directory)
                                (expand-file-name "bin/emacsclient"
                                                  invocation-directory)))))
    (delq nil
          (list (concat "GHOSTEL_AGENTS_ID=" id)
                (and server-socket-dir
                     (not server-use-tcp)
                     (concat "GHOSTEL_AGENTS_SOCKET="
                             (expand-file-name server-name server-socket-dir)))
                (and client
                     (concat "GHOSTEL_AGENTS_EMACSCLIENT=" client))))))

(defun ghostel-agents--children (id)
  "Return the terminals whose agents the agent of terminal ID started."
  (and (stringp id)
       (seq-filter (lambda (buffer)
                     (equal id (buffer-local-value 'ghostel-agents-parent
                                                   buffer)))
                   (ghostel-buffer-list))))

(defun ghostel-agents--descendants (id)
  "Return the children of terminal ID, each followed by its own."
  (mapcan (lambda (buffer)
            (cons buffer
                  (ghostel-agents--descendants
                   (buffer-local-value 'ghostel-agents-id buffer))))
          (ghostel-agents--children id)))

(defun ghostel-agents--busy-p (buffer)
  "Return non-nil while the agent in BUFFER works or is about to.
It is about to for `ghostel-agents-wait-grace' after it was told
something, unless it reported work since or asks for attention."
  (and (ghostel-agents--live-p buffer)
       (with-current-buffer buffer
         (let ((state (plist-get (cdr (ghostel-agents--summary-entry
                                       ghostel-program-status))
                                 :state)))
           (when (eq state 'working)
             (setq ghostel-agents--worked t))
           (or (eq state 'working)
               (and (not (memq state '(blocked error)))
                    ghostel-agents--told
                    (not ghostel-agents--worked)
                    (< (- (float-time) ghostel-agents--told)
                       ghostel-agents-wait-grace)))))))

(defun ghostel-agents--terminal-lines (buffer count)
  "Return the last COUNT lines the terminal in BUFFER shows, as one string.
Its scrollback counts; the blank lines at its end do not."
  (let ((text (with-current-buffer buffer
                (or (and (bound-and-true-p ghostel--term)
                         (fboundp 'ghostel--copy-all-text)
                         (ghostel--copy-all-text ghostel--term))
                    ""))))
    (string-join (last (mapcar #'string-trim-right
                               (split-string (string-trim-right text) "\n"))
                       count)
                 "\n")))

(defun ghostel-agents--cli-options (words valued flags)
  "Split WORDS into the options they start with and the rest.
VALUED lists the options that take a value, FLAGS the ones that do
not.  Return (OPTIONS . REST) with OPTIONS an alist; the word \"--\"
ends the options."
  (let ((options nil))
    (while (and words
                (string-prefix-p "--" (car words))
                (not (equal "--" (car words))))
      (let ((word (pop words)))
        (cond ((member word flags) (push (cons word t) options))
              ((not (member word valued)) (error "Unknown option %s" word))
              ((null words) (error "Option %s needs a value" word))
              (t (push (cons word (pop words)) options)))))
    (when (equal "--" (car words))
      (pop words))
    (cons options words)))

(defun ghostel-agents--cli-targets (caller ids)
  "Return the terminals IDS name among the descendants of terminal CALLER.
All of its descendants when IDS is nil."
  (let ((descendants (ghostel-agents--descendants caller)))
    (if (null ids)
        descendants
      (mapcar (lambda (id)
                (or (seq-find (lambda (buffer)
                                (equal id (buffer-local-value
                                           'ghostel-agents-id buffer)))
                              descendants)
                    (error "This agent has no child with the id %s" id)))
              ids))))

(defun ghostel-agents--cli-record (buffer)
  "Return what the command tells about the terminal in BUFFER.
An alist that `json-encode' makes an object of."
  (let* ((record (ghostel-agents--buffer-record buffer))
         (state (plist-get record :state))
         (kind (plist-get record :kind))
         (live (plist-get record :live)))
    `((id . ,(plist-get record :id))
      (parent . ,(plist-get record :parent))
      (agent . ,(plist-get record :agent))
      (state . ,(cond (state (symbol-name state))
                      ((not live) "exited")))
      (kind . ,(and kind (symbol-name kind)))
      (live . ,(if live t :json-false))
      (title . ,(plist-get record :title))
      (message . ,(plist-get record :msg))
      (directory . ,(plist-get record :directory)))))

(defun ghostel-agents--cli-report (buffers)
  "Return the JSON text that describes the terminals in BUFFERS."
  (let ((json-encoding-pretty-print t))
    (json-encode (vconcat (mapcar #'ghostel-agents--cli-record buffers)))))

(defun ghostel-agents--check-steerable (buffer)
  "Signal an error unless another agent may type to the one in BUFFER.
See `ghostel-agents-steer-blocked'."
  (unless (ghostel-agents--live-p buffer)
    (error "That child has exited"))
  (pcase-dolist (`(,_ . ,record)
                 (buffer-local-value 'ghostel-program-status buffer))
    (let ((kind (plist-get record :kind)))
      (when (and (eq (plist-get record :state) 'blocked)
                 (not (memq kind ghostel-agents-steer-blocked)))
        (error "That child waits for %s, which only the user may give"
               (pcase kind
                 ('permission "a permission")
                 ('auth "a login")
                 ('question "an answer")
                 (_ "attention")))))))

(defun ghostel-agents--cli-spawn (caller directory words)
  "Start the child agent WORDS describe for the agent of terminal CALLER.
DIRECTORY is where the command ran.  Return the child's id."
  (pcase-let* ((`(,options . ,rest)
                (ghostel-agents--cli-options words '("--dir") nil))
               (agent (car rest))
               (prompt (string-join (cdr rest) " "))
               (parent (ghostel-agents--buffer-by-id caller))
               (depth (buffer-local-value 'ghostel-agents--depth parent))
               (target (file-name-as-directory
                        (expand-file-name
                         (or (cdr (assoc "--dir" options)) ".") directory))))
    (unless agent
      (error "Usage: ghostel-agents spawn [--dir DIR] AGENT [PROMPT]"))
    (unless (assoc agent ghostel-agents-alist)
      (error "No agent is called %s; there are: %s" agent
             (string-join (mapcar #'car ghostel-agents-alist) ", ")))
    (unless (< depth ghostel-agents-max-depth)
      (error "An agent of generation %d may start no children" depth))
    (unless (< (seq-count #'ghostel-agents--live-p
                          (ghostel-agents--children caller))
               ghostel-agents-max-children)
      (error "This agent has its %d children already"
             ghostel-agents-max-children))
    (unless (file-directory-p target)
      (error "No directory %s" target))
    (buffer-local-value
     'ghostel-agents-id
     (ghostel-agents--launch agent prompt target nil nil caller))))

(defun ghostel-agents--cli-send (caller words)
  "Type what WORDS say to a child of the agent of terminal CALLER."
  (pcase-let* ((`(,options . ,rest)
                (ghostel-agents--cli-options words nil '("--no-enter")))
               (`(,id . ,text) rest))
    (unless (and id text)
      (error "Usage: ghostel-agents send [--no-enter] ID TEXT"))
    (let ((buffer (car (ghostel-agents--cli-targets caller (list id))))
          (text (string-join text " ")))
      (ghostel-agents--check-steerable buffer)
      (if (assoc "--no-enter" options)
          (with-current-buffer buffer
            (ghostel-paste-string text))
        (ghostel-agents--type-line buffer text)
        (with-current-buffer buffer
          (setq ghostel-agents--told (float-time)
                ghostel-agents--worked nil))))))

(defun ghostel-agents--cli-key (caller words)
  "Press the keys WORDS name in a child of the agent of terminal CALLER."
  (pcase-let* ((`(,id . ,keys) words))
    (unless (and id keys)
      (error "Usage: ghostel-agents key ID KEY"))
    (let ((buffer (car (ghostel-agents--cli-targets caller (list id))))
          (presses (mapcar (lambda (key)
                             (or (cdr (assoc key ghostel-agents--cli-keys))
                                 (error "No key is called %s; there are: %s"
                                        key
                                        (string-join
                                         (mapcar #'car ghostel-agents--cli-keys)
                                         " "))))
                           keys)))
      (ghostel-agents--check-steerable buffer)
      (with-current-buffer buffer
        (dolist (press presses)
          (apply #'ghostel-send-key press))
        (when (member '("return") presses)
          (setq ghostel-agents--told (float-time)
                ghostel-agents--worked nil))))))

(defun ghostel-agents--cli-run (caller directory words)
  "Do what the command WORDS asks for the agent of terminal CALLER.
DIRECTORY is where the command ran.  Return (STATUS . TEXT): the exit
status of the command and what it prints, a string or nil."
  (unless (ghostel-agents--buffer-by-id caller)
    (error "This Emacs has no terminal with the id %s" caller))
  (pcase words
    (`("spawn" . ,rest)
     (cons 0 (ghostel-agents--cli-spawn caller directory rest)))
    (`("list" . ,ids)
     (cons 0 (ghostel-agents--cli-report
              (ghostel-agents--cli-targets caller ids))))
    (`("wait" . ,ids)
     (let ((buffers (ghostel-agents--cli-targets caller ids)))
       (if (seq-some #'ghostel-agents--busy-p buffers)
           (cons 75 nil)
         (cons 0 (ghostel-agents--cli-report buffers)))))
    (`("read" . ,rest)
     (pcase-let* ((`(,options . ,ids)
                   (ghostel-agents--cli-options rest '("--lines") nil))
                  (lines (cdr (assoc "--lines" options))))
       (unless (and (= 1 (length ids))
                    (or (null lines) (string-match-p "\\`[0-9]+\\'" lines)))
         (error "Usage: ghostel-agents read [--lines N] ID"))
       (cons 0 (ghostel-agents--terminal-lines
                (car (ghostel-agents--cli-targets caller ids))
                (if lines
                    (string-to-number lines)
                  ghostel-agents-read-lines)))))
    (`("send" . ,rest)
     (ghostel-agents--cli-send caller rest)
     (cons 0 nil))
    (`("key" . ,rest)
     (ghostel-agents--cli-key caller rest)
     (cons 0 nil))
    (`("kill" . ,ids)
     (unless ids
       (error "Usage: ghostel-agents kill ID"))
     (dolist (buffer (ghostel-agents--cli-targets caller ids))
       (dolist (doomed (cons buffer
                             (ghostel-agents--descendants
                              (buffer-local-value 'ghostel-agents-id buffer))))
         (when (buffer-live-p doomed)
           ;; Nobody is there to answer ghostel's question.
           (let ((ghostel-query-before-killing nil))
             (kill-buffer doomed)))))
     (cons 0 nil))
    ((or '() `("help" . ,_) `("--help" . ,_) `("-h" . ,_))
     (cons 0 (format "%s\n\nAgents: %s" ghostel-agents--cli-usage
                     (string-join (mapcar #'car ghostel-agents-alist) ", "))))
    (_ (cons 64 (format "ghostel-agents: no command %s\n\n%s"
                        (car words) ghostel-agents--cli-usage)))))

;;;###autoload
(defun ghostel-agents--cli (out caller directory &rest words)
  "Answer the shell command `ghostel-agents' run in a terminal of this Emacs.
OUT, CALLER, DIRECTORY and WORDS are base64 text: the file the answer
goes to, the `ghostel-agents-id' of the terminal, the directory the
command ran in and its arguments.  The answer is the command's exit
status on a line, then what it prints."
  (let* ((decode (lambda (text)
                   (decode-coding-string (base64-decode-string text)
                                         'utf-8 t)))
         (answer (condition-case err
                     (ghostel-agents--cli-run (funcall decode caller)
                                              (funcall decode directory)
                                              (mapcar decode words))
                   (error (cons 1 (concat "ghostel-agents: "
                                          (error-message-string err))))))
         (text (cdr answer))
         (coding-system-for-write 'utf-8-unix))
    (write-region (format "%d\n%s" (car answer)
                          (if (or (null text) (string-empty-p text))
                              ""
                            (concat (string-trim-right text "\n+") "\n")))
                  nil (funcall decode out) nil 'silent)
    nil))


;;; The near side: asking a daemon

(defun ghostel-agents--host-name (entry)
  "Return the host of ENTRY, an element of `ghostel-agents-remote-hosts'."
  (if (consp entry) (car entry) entry))

(defun ghostel-agents--host-option (host key)
  "Return the value of KEY in the options of HOST, or nil."
  (plist-get (cdr-safe (assoc host (cl-remove-if-not
                                    #'consp ghostel-agents-remote-hosts)))
             key))

(defun ghostel-agents--hosts ()
  "Return the hosts of `ghostel-agents-remote-hosts' to ask.
Without this machine when `ghostel-agents-skip-local-host' says so."
  (let ((self (and ghostel-agents-skip-local-host
                   (list (system-name)
                         (car (split-string (system-name) "\\."))))))
    (cl-remove-if (lambda (host) (member host self))
                  (delete-dups (mapcar #'ghostel-agents--host-name
                                       ghostel-agents-remote-hosts)))))

(defun ghostel-agents--ssh-config-hosts ()
  "Return the plain Host names in `ghostel-agents-ssh-config-file'."
  (let ((file (and ghostel-agents-ssh-config-file
                   (expand-file-name ghostel-agents-ssh-config-file)))
        (case-fold-search t)
        hosts)
    (when (and file (file-readable-p file))
      (with-temp-buffer
        (insert-file-contents file)
        (while (re-search-forward "^[ \t]*Host[ \t=]+\\(.+\\)$" nil t)
          (dolist (host (split-string (match-string 1) "[ \t]+" t))
            (unless (string-match-p "[*?!]" host)
              (push host hosts))))))
    (nreverse hosts)))

(defun ghostel-agents--check-host (host)
  "Signal an error unless HOST can be handed to ssh as a destination."
  (when (or (not (stringp host))
            (string-empty-p host)
            (string-prefix-p "-" host)
            (string-match-p "[ \t\n]" host))
    (user-error "Not a host name: %S" host)))

(defun ghostel-agents--emacsclient-command (host function payload &optional args)
  "Return the command line that calls FUNCTION with PAYLOAD in HOST's daemon.
FUNCTION is a symbol and PAYLOAD base64 text.  ARGS is a string of
emacsclient options.  The whole expression sits in single quotes and
has neither a single quote nor a backslash in it, so that every shell
passes it on unchanged."
  (format "%s %s-e %s"
          (or (ghostel-agents--host-option host :emacsclient)
              ghostel-agents-remote-emacsclient)
          (if args (concat args " ") "")
          (ghostel-agents--sh-quote
           (format "(progn (require (quote ghostel-agents)) (%s \"%s\"))"
                   function payload))))

(defun ghostel-agents--parse-reply (status output)
  "Return the answer in OUTPUT, what ssh printed before exiting with STATUS.
\(:ok VALUE) or (:error MESSAGE), the latter also when there is none."
  (or (and (string-match (concat (regexp-quote ghostel-agents--reply-marker)
                                 "\\([A-Za-z0-9+/=]+\\)")
                         output)
           (pcase (ignore-errors
                    (ghostel-agents--decode (match-string 1 output)))
             ((and `(:ok ,_) reply) reply)
             ((and `(:error ,(pred stringp)) reply) reply)
             (_ (list :error "the answer could not be read"))))
      (list :error
            (cond
             ((string-match-p "Cannot open load file.*ghostel-agents" output)
              "ghostel-agents is not on the load-path of the Emacs there")
             ((car (last (split-string (string-trim output) "[\n\r]+" t
                                       "[ \t]+"))))
             (t (format "%s exited with status %s"
                        ghostel-agents-ssh-program status))))))

(defun ghostel-agents--remote-request (host request callback)
  "Send REQUEST to the Emacs daemon on HOST without waiting for it.
REQUEST is (OPERATION . ARGUMENTS), see `ghostel-agents--serve'.
CALLBACK is called later, once, with (:ok VALUE) or (:error MESSAGE);
the latter also when HOST does not answer within
`ghostel-agents-remote-timeout'.  Return the ssh process, or nil
when it could not be started."
  (ghostel-agents--check-host host)
  (let* ((default-directory (ghostel-agents--local-directory))
         (command
          `(,ghostel-agents-ssh-program
            ,@ghostel-agents-ssh-args
            ,host
            ,(ghostel-agents--emacsclient-command
              host 'ghostel-agents--serve
              (ghostel-agents--encode
               (cons ghostel-agents--protocol request)))))
         (output (generate-new-buffer " *ghostel-agents-ssh*" t))
         (finished nil)
         (timer nil)
         (process nil)
         (finish
          (lambda (reply)
            (unless finished
              (setq finished t)
              (when timer (cancel-timer timer))
              (when (process-live-p process) (delete-process process))
              (when (buffer-live-p output) (kill-buffer output))
              (funcall callback reply)))))
    (condition-case err
        (setq process
              (make-process
               :name (format "ghostel-agents-%s" host)
               :buffer output
               :command command
               :connection-type 'pipe
               :noquery t
               :sentinel
               (lambda (proc _event)
                 (unless (or finished (process-live-p proc))
                   (funcall finish
                            ;; Killing the buffer ends the request.
                            (if (buffer-live-p output)
                                (ghostel-agents--parse-reply
                                 (process-exit-status proc)
                                 (with-current-buffer output (buffer-string)))
                              (list :error "interrupted")))))))
      (error
       (run-at-time 0 nil finish (list :error (error-message-string err)))))
    (when process
      (setq timer
            (run-at-time
             ghostel-agents-remote-timeout nil finish
             (list :error (format "no answer within %s seconds"
                                  ghostel-agents-remote-timeout)))))
    process))

(defconst ghostel-agents--record-keys
  '(:buffer :state :kind :progress :app :title :msg :directory
    :host :method :live :agent :id :parent)
  "Keys of the records `ghostel-agents--buffer-record' returns.")

(defun ghostel-agents--received-records (value)
  "Return the status records in VALUE, the answer to a `dump' request.
Whatever else another Emacs sent is dropped: the elements that are no
records, and in a record the keys that are not a record's."
  (and (proper-list-p value)
       (delq nil
             (mapcar
              (lambda (record)
                (and (plistp record)
                     (stringp (plist-get record :buffer))
                     (cl-loop for key in ghostel-agents--record-keys
                              nconc (list key (plist-get record key)))))
              value))))

(defun ghostel-agents--query-host (host)
  "Ask HOST for its status records and redraw the dashboard on the answer."
  (let ((state (gethash host ghostel-agents--remote)))
    (puthash
     host
     (plist-put
      (copy-sequence state) :process
      (ghostel-agents--remote-request
       host '(dump)
       (lambda (reply)
         (puthash host
                  (pcase reply
                    (`(:ok ,records)
                     (list :time (float-time)
                           :records
                           (ghostel-agents--received-records records)))
                    (`(:error ,message)
                     (list :time (float-time) :error message)))
                  ghostel-agents--remote)
         (ghostel-agents--schedule-redisplay))))
     ghostel-agents--remote)))

(defun ghostel-agents--remote-refresh (&optional force)
  "Ask the hosts whose answer is older than the cache allows.
With non-nil FORCE ask every host not being asked already."
  (dolist (host (ghostel-agents--hosts))
    (let* ((state (gethash host ghostel-agents--remote))
           (time (plist-get state :time)))
      (unless (or (process-live-p (plist-get state :process))
                  (and (not force)
                       time
                       (< (- (float-time) time)
                          ghostel-agents-remote-cache-seconds)))
        (ghostel-agents--query-host host)))))

(defun ghostel-agents--remote-records ()
  "Return the records the remote hosts last answered with.
Each has its host under `:daemon'.  A host without terminals to show
gets one record with `:placeholder': `pending' before its first
answer, `unreachable' with the reason under `:msg', or `empty'."
  (mapcan
   (lambda (host)
     (let ((state (gethash host ghostel-agents--remote)))
       (cond
        ((plist-get state :error)
         (list (list :daemon host :placeholder 'unreachable
                     :msg (plist-get state :error))))
        ((null (plist-get state :time))
         (list (list :daemon host :placeholder 'pending)))
        ((null (plist-get state :records))
         (list (list :daemon host :placeholder 'empty :msg "no terminals")))
        (t (mapcar (lambda (record) (append (list :daemon host) record))
                   (plist-get state :records))))))
   (ghostel-agents--hosts)))


;;; Dashboard rows

(defun ghostel-agents--record-id (record)
  "Return what identifies RECORD's row and what a visit needs.
The buffer for a terminal of this Emacs, (HOST . BUFFER-NAME) for one
in a remote daemon and (HOST) for a host without terminals to show."
  (or (plist-get record :buf)
      (cons (plist-get record :daemon)
            (and (not (plist-get record :placeholder))
                 (plist-get record :buffer)))))

(defun ghostel-agents--record-rank (record)
  "Return where RECORD sorts by status; lower is more urgent.
After the states of `ghostel-agents-status-priority' come terminals
that report nothing, exited ones and hosts without terminals."
  (let ((states (length ghostel-agents-status-priority))
        (state (plist-get record :state)))
    (cond ((plist-get record :placeholder) (+ states 3))
          (state (ghostel-agents--state-rank state))
          ((plist-get record :live) (+ states 1))
          (t (+ states 2)))))

(defun ghostel-agents--record-status (record)
  "Return the text of RECORD's status column, with its face."
  (let* ((state (plist-get record :state))
         (kind (plist-get record :kind))
         (progress (plist-get record :progress))
         (text
          (pcase (plist-get record :placeholder)
            ('pending (propertize "asking…" 'face 'shadow))
            ('unreachable (propertize "unreachable" 'face 'error))
            ('empty (propertize "connected" 'face 'shadow))
            (_
             (cond
              ((and (symbolp state) state)
               (propertize
                (concat (symbol-name state)
                        (and (symbolp kind) kind (format ":%s" kind))
                        (and (numberp progress) (format " %d%%" progress)))
                'face (alist-get state ghostel-agents-status-faces)))
              ((plist-get record :live) (propertize "-" 'face 'shadow))
              (t (propertize "exited" 'face 'shadow)))))))
    (propertize text 'ghostel-agents-rank (ghostel-agents--record-rank record))))

(defun ghostel-agents--record-host (record)
  "Return the text of RECORD's host column.
\"local\" for this machine, METHOD:HOST for a terminal that runs on
another one through TRAMP, and the daemon's host for one that lives in
the Emacs there."
  (let* ((daemon (plist-get record :daemon))
         (host (ghostel-agents--clean (plist-get record :host)))
         (method (ghostel-agents--clean (plist-get record :method)))
         (tramp (and host (if method (concat method ":" host) host))))
    (cond ((and daemon tramp) (concat daemon ">" tramp))
          (daemon)
          (tramp)
          (t "local"))))

(defun ghostel-agents--record-hosts (record)
  "Return the names a host filter matches RECORD by."
  (or (delq nil (list (plist-get record :daemon)
                      (ghostel-agents--clean (plist-get record :host))))
      '("local")))

(defun ghostel-agents--record-title (record)
  "Return the title the dashboard shows for RECORD."
  (or (ghostel-agents--clean (plist-get record :title))
      (ghostel-agents--clean (plist-get record :buffer))
      ""))

(defun ghostel-agents--record-entry (record &optional depth rank)
  "Return the `tabulated-list-entries' element for RECORD.
DEPTH counts the agents that started one another down to RECORD's;
its title is indented that far.  RANK, when non-nil, is the status
rank the row sorts by in place of its own."
  (let ((status (ghostel-agents--record-status record))
        (title (ghostel-agents--record-title record)))
    (when rank
      (put-text-property 0 (length status) 'ghostel-agents-rank rank status))
    (list (ghostel-agents--record-id record)
          (vector status
                  (ghostel-agents--record-host record)
                  (propertize (if (and depth (> depth 0))
                                  (concat (make-string (* 2 (1- depth)) ?\s)
                                          "└ " title)
                                title)
                              'ghostel-agents-title title)
                  (or (ghostel-agents--clean (plist-get record :directory)) "")
                  (or (ghostel-agents--clean (plist-get record :msg)) "")))))

(defun ghostel-agents--record-shown-p (record)
  "Return non-nil when `ghostel-agents--filter' lets RECORD through."
  (pcase ghostel-agents--filter
    (`(status . ,state)
     (and (not (plist-get record :placeholder))
          (eq state (plist-get record :state))))
    (`(host . ,host) (member host (ghostel-agents--record-hosts record)))
    (_ t)))

(defun ghostel-agents--records ()
  "Return the records of every terminal known, this Emacs first."
  (append (ghostel-agents--local-records) (ghostel-agents--remote-records)))

(defun ghostel-agents--entry-rank (entry)
  "Return the status rank of ENTRY, a row of the dashboard."
  (get-text-property 0 'ghostel-agents-rank (aref (cadr entry) 0)))

(defun ghostel-agents--status-lessp (a b)
  "Return non-nil when row A sorts before row B by status."
  (< (ghostel-agents--entry-rank a) (ghostel-agents--entry-rank b)))

(defun ghostel-agents--title-lessp (a b)
  "Return non-nil when row A sorts before row B by title.
The indentation of a child's title does not count."
  (cl-flet ((title (entry)
              (let ((cell (aref (cadr entry) 2)))
                (or (get-text-property 0 'ghostel-agents-title cell) cell))))
    (string-lessp (title a) (title b))))

(defun ghostel-agents--record-key (record)
  "Return what the `:parent' of another record names RECORD by, or nil.
That is its id with the host of its Emacs: ids are per Emacs."
  (let ((id (plist-get record :id)))
    (and (stringp id) (cons (plist-get record :daemon) id))))

(defun ghostel-agents--order-lessp (a b)
  "Return non-nil when A comes before B, both lists (RANK HOST TITLE).
By rank, then host with this machine first, then title."
  (pcase-let ((`(,rank-a ,host-a ,title-a) a)
              (`(,rank-b ,host-b ,title-b) b))
    (cond ((/= rank-a rank-b) (< rank-a rank-b))
          ((string= host-a host-b) (string-lessp title-a title-b))
          ((string= host-a "local"))
          ((string= host-b "local") nil)
          (t (string-lessp host-a host-b)))))

(defun ghostel-agents--entries ()
  "Return the rows of the dashboard, as `tabulated-list-entries' wants them.
Ordered by status, then host with this machine first, then title.  The
children of an agent follow it, and the family sorts by the status of
its most urgent member.  Sorting by a column keeps that order among
the rows equal in it."
  (let ((records (cl-remove-if-not #'ghostel-agents--record-shown-p
                                   (ghostel-agents--records)))
        (known (make-hash-table :test #'equal))
        (children (make-hash-table :test #'equal))
        (seen (make-hash-table :test #'eq))
        (roots nil)
        (entries nil))
    (dolist (record records)
      (when-let* ((key (ghostel-agents--record-key record)))
        (puthash key record known)))
    (dolist (record records)
      (let* ((parent (plist-get record :parent))
             (key (and (stringp parent)
                       (cons (plist-get record :daemon) parent))))
        (if (and key
                 (gethash key known)
                 (not (equal key (ghostel-agents--record-key record))))
            (push record (gethash key children))
          (push record roots))))
    (cl-labels
        ((rank (record trail)
           ;; The most urgent of RECORD and what descends from it.
           ;; TRAIL keeps records that name each other from looping.
           (let ((key (ghostel-agents--record-key record)))
             (apply #'min (ghostel-agents--record-rank record)
                    (and key
                         (not (member key trail))
                         (mapcar (lambda (child) (rank child (cons key trail)))
                                 (gethash key children))))))
         (ordered (records)
           (mapcar #'cdr
                   (sort (mapcar
                          (lambda (record)
                            (cons (list (rank record nil)
                                        (ghostel-agents--record-host record)
                                        (ghostel-agents--record-title record))
                                  record))
                          (reverse records))
                         (lambda (a b)
                           (ghostel-agents--order-lessp (car a) (car b))))))
         (emit (record depth family)
           (unless (gethash record seen)
             (puthash record t seen)
             (push (ghostel-agents--record-entry record depth family) entries)
             (dolist (child (ordered
                             (gethash (ghostel-agents--record-key record)
                                      children)))
               (emit child (1+ depth) family)))))
      (dolist (root (ordered roots))
        (emit root 0 (rank root nil)))
      ;; Records that name each other as parent hang from no root.
      (dolist (record records)
        (emit record 0 (ghostel-agents--record-rank record))))
    (nreverse entries)))


;;; Dashboard redraw

(defun ghostel-agents--place (position)
  "Return where POSITION is in the dashboard: (ID LINE COLUMN)."
  (save-excursion
    (goto-char position)
    (list (tabulated-list-get-id) (line-number-at-pos) (current-column))))

(defun ghostel-agents--goto-place (place)
  "Move point to PLACE, a value of `ghostel-agents--place'.
To the row with its id, or to its line when that row is gone."
  (pcase-let ((`(,id ,line ,column) place)
              (found nil))
    (goto-char (point-min))
    (when id
      (while (and (not found) (not (eobp)))
        (if (equal id (tabulated-list-get-id))
            (setq found t)
          (forward-line 1))))
    (unless found
      (goto-char (point-min))
      (forward-line (1- line))
      (when (and (eobp) (not (bobp)))
        (forward-line -1)))
    (move-to-column column)))

(defun ghostel-agents--print ()
  "Print the dashboard's rows again in the current buffer.
Point stays on its row, here and in every window that shows the
buffer.  `tabulated-list-print' cannot update in place: it takes a row
whose id is unchanged for unchanged."
  (let ((place (ghostel-agents--place (point)))
        (windows (mapcar (lambda (window)
                           (cons window (ghostel-agents--place
                                         (window-point window))))
                         (get-buffer-window-list nil nil t))))
    (tabulated-list-print)
    (ghostel-agents--goto-place place)
    (pcase-dolist (`(,window . ,place) windows)
      (set-window-point window (save-excursion
                                 (ghostel-agents--goto-place place)
                                 (point))))))

(defun ghostel-agents--redisplay ()
  "Redraw the dashboard, if there is one, keeping point on its row."
  (when ghostel-agents--redisplay-timer
    (cancel-timer ghostel-agents--redisplay-timer)
    (setq ghostel-agents--redisplay-timer nil))
  (when-let* ((buffer (get-buffer ghostel-agents-buffer-name))
              ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (when (derived-mode-p 'ghostel-agents-list-mode)
        (ghostel-agents--print)))))

(defun ghostel-agents--schedule-redisplay (&rest _)
  "Redraw the dashboard soon, once for every change until then.
Cheap enough for `ghostel-program-status-functions', which runs while
terminal output is parsed."
  (when (and (null ghostel-agents--redisplay-timer)
             (get-buffer ghostel-agents-buffer-name))
    (setq ghostel-agents--redisplay-timer
          (run-at-time ghostel-agents-refresh-delay nil
                       #'ghostel-agents--redisplay))))

(defun ghostel-agents--watch-terminal ()
  "Redraw the dashboard for the new terminal in the current buffer.
And again when its buffer is killed."
  (add-hook 'kill-buffer-hook #'ghostel-agents--schedule-redisplay nil t)
  (ghostel-agents--schedule-redisplay))

(defun ghostel-agents--poll ()
  "Ask the remote hosts again while a window shows the dashboard."
  (when (get-buffer-window ghostel-agents-buffer-name 'visible)
    (ghostel-agents--remote-refresh)))

(defun ghostel-agents--watch ()
  "Make the dashboard follow the terminals, as the options ask."
  (when ghostel-agents-auto-refresh
    (add-hook 'ghostel-program-status-functions
              #'ghostel-agents--schedule-redisplay)
    (add-hook 'ghostel-exit-functions #'ghostel-agents--schedule-redisplay)
    (add-hook 'ghostel-mode-hook #'ghostel-agents--watch-terminal)
    (dolist (buffer (ghostel-buffer-list))
      (with-current-buffer buffer
        (add-hook 'kill-buffer-hook
                  #'ghostel-agents--schedule-redisplay nil t))))
  (when ghostel-agents--poll-timer
    (cancel-timer ghostel-agents--poll-timer)
    (setq ghostel-agents--poll-timer nil))
  (when ghostel-agents-remote-poll-interval
    (setq ghostel-agents--poll-timer
          (run-at-time ghostel-agents-remote-poll-interval
                       ghostel-agents-remote-poll-interval
                       #'ghostel-agents--poll))))

(defun ghostel-agents--unwatch ()
  "Undo `ghostel-agents--watch' when the dashboard is killed."
  (remove-hook 'ghostel-program-status-functions
               #'ghostel-agents--schedule-redisplay)
  (remove-hook 'ghostel-exit-functions #'ghostel-agents--schedule-redisplay)
  (remove-hook 'ghostel-mode-hook #'ghostel-agents--watch-terminal)
  (dolist (timer (list ghostel-agents--poll-timer
                       ghostel-agents--redisplay-timer))
    (when timer (cancel-timer timer)))
  (setq ghostel-agents--poll-timer nil
        ghostel-agents--redisplay-timer nil))


;;; Dashboard commands

(defun ghostel-agents--tramp-directory (host directory)
  "Return the TRAMP name of DIRECTORY on HOST."
  (format "/%s:%s:%s" ghostel-agents-tramp-method host (or directory "~/")))

(defconst ghostel-agents--attach-script
  "t=$(tty) && ! { [ -r \"$t\" ] && [ -w \"$t\" ]; } \
&& exec script -qfc \"$1\" /dev/null; eval \"$1\""
  "Shell script that runs its first argument, a command, in a terminal.
The daemon opens the terminal of an attaching emacsclient by name, so
it must be one its user may open.  Some ssh servers, Tailscale SSH for
one, hand out a terminal that root owns; then the command runs under
script(1) of util-linux, which makes another.")

(defun ghostel-agents--attach-command (host name)
  "Return the ssh command, a list, that shows buffer NAME of HOST's daemon.
On HOST the emacsclient command runs through
`ghostel-agents--attach-script'."
  (ghostel-agents--check-host host)
  `(,ghostel-agents-ssh-program
    ,@ghostel-agents-ssh-attach-args
    ,host
    ,(format "sh -c %s ghostel-agents %s"
             (ghostel-agents--sh-quote ghostel-agents--attach-script)
             (ghostel-agents--sh-quote
              (ghostel-agents--emacsclient-command
               host 'ghostel-agents--remote-select
               (ghostel-agents--encode name) "-t")))))

(defun ghostel-agents-attach (host name)
  "Show buffer NAME of the Emacs daemon on HOST in a terminal here.
The terminal runs ssh with an emacsclient frame of that Emacs.  Kill
its buffer to detach; what runs in the daemon goes on.  Keys this
Emacs keeps for itself reach the other one after \\`C-q'
\(`ghostel-send-next-key'), or all of them in `ghostel-char-mode'."
  (let* ((buffer-name (format "*attach: %s %s*" host name))
         (existing (get-buffer buffer-name)))
    (if (and existing (ghostel-agents--live-p existing))
        (pop-to-buffer-same-window existing)
      (when existing (kill-buffer existing))
      (let ((command (ghostel-agents--attach-command host name))
            (buffer (generate-new-buffer buffer-name))
            (ghostel-term (or ghostel-agents-attach-term ghostel-term)))
        (with-current-buffer buffer
          (setq default-directory (expand-file-name "~/")))
        ;; Shown first, so that the terminal gets the window's size.
        (pop-to-buffer-same-window buffer)
        (ghostel-exec buffer (car command) (cdr command))
        buffer))))

(defun ghostel-agents-show-attach-command (host name)
  "Show the command that attaches to buffer NAME on HOST and copy it."
  (let ((command (mapconcat #'shell-quote-argument
                            (ghostel-agents--attach-command host name) " ")))
    (kill-new command)
    (message "Copied: %s" command)))

(defun ghostel-agents-visit (&optional other-window)
  "Visit the terminal on this line.
One of this Emacs is switched to, in another window with non-nil
OTHER-WINDOW.  One in the Emacs daemon of another machine is handed to
`ghostel-agents-remote-visit-function'."
  (interactive "P" ghostel-agents-list-mode)
  (pcase (tabulated-list-get-id)
    ((and (pred bufferp) buffer)
     (unless (buffer-live-p buffer)
       (ghostel-agents--redisplay)
       (user-error "That terminal is gone"))
     (if other-window
         (switch-to-buffer-other-window buffer)
       (pop-to-buffer-same-window buffer)))
    (`(,host . ,(and (pred stringp) name))
     (funcall ghostel-agents-remote-visit-function host name))
    (`(,host . nil)
     (ghostel-agents--query-host host)
     (message "Asking %s again" host))
    (_ (user-error "No terminal on this line"))))

(defun ghostel-agents-visit-other-window ()
  "Visit the terminal on this line in another window."
  (interactive nil ghostel-agents-list-mode)
  (ghostel-agents-visit t))

(defun ghostel-agents-refresh (&optional force)
  "Redraw the dashboard and ask the remote hosts for news.
A host that answered within `ghostel-agents-remote-cache-seconds' is
asked again only with non-nil FORCE, the prefix argument."
  (interactive "P" ghostel-agents-list-mode)
  (ghostel-agents--remote-refresh force)
  (ghostel-agents--redisplay))

(defun ghostel-agents-cycle-sort ()
  "Sort the dashboard by the next of status, host, title and directory.
\\[tabulated-list-sort] sorts by the column at point instead."
  (interactive nil ghostel-agents-list-mode)
  (let* ((names '("Status" "Host" "Title" "Directory"))
         (next (or (cadr (member (car tabulated-list-sort-key) names))
                   (car names))))
    (setq tabulated-list-sort-key (cons next nil))
    (tabulated-list-init-header)
    (ghostel-agents--print)
    (message "Sorted by %s" (downcase next))))

(defun ghostel-agents--read-filter ()
  "Read what to narrow the dashboard to in the minibuffer."
  (let* ((hosts (delete-dups
                 (mapcan (lambda (record)
                           (copy-sequence (ghostel-agents--record-hosts record)))
                         (ghostel-agents--records))))
         (choice (completing-read
                  (format-prompt "Show" "all")
                  (append '("all")
                          (mapcar (lambda (state) (format "status:%s" state))
                                  ghostel-agents-status-priority)
                          (mapcar (lambda (host) (concat "host:" host)) hosts))
                  nil t nil nil "all")))
    (cond ((string-prefix-p "status:" choice)
           (cons 'status (intern (substring choice 7))))
          ((string-prefix-p "host:" choice)
           (cons 'host (substring choice 5))))))

(defun ghostel-agents-filter (filter)
  "Narrow the dashboard to FILTER.
Nil shows everything, (status . STATE) the terminals in that state and
\(host . NAME) those of one machine.  Interactively, read it."
  (interactive (list (ghostel-agents--read-filter)) ghostel-agents-list-mode)
  (setq ghostel-agents--filter filter)
  (ghostel-agents--print)
  (force-mode-line-update))

(defun ghostel-agents-kill ()
  "Kill the terminal on this line, after asking."
  (interactive nil ghostel-agents-list-mode)
  (pcase (tabulated-list-get-id)
    ((and (pred bufferp) buffer)
     (when (and (buffer-live-p buffer)
                (y-or-n-p (format "Kill terminal %s? " (buffer-name buffer))))
       ;; The question above stands in for ghostel's own.
       (let ((ghostel-query-before-killing nil))
         (kill-buffer buffer)))
     (ghostel-agents--redisplay))
    (`(,host . ,(pred stringp))
     (user-error "Visit the terminal on %s to end it there" host))
    (_ (user-error "No terminal on this line"))))

(defun ghostel-agents--mode-line ()
  "Return the mode line text that names the filter in force."
  (pcase ghostel-agents--filter
    (`(,key . ,value) (format " [%s:%s]" key value))))

(defvar-keymap ghostel-agents-list-mode-map
  :doc "Keymap of the ghostel-agents dashboard."
  :parent tabulated-list-mode-map
  "RET" #'ghostel-agents-visit
  "o" #'ghostel-agents-visit-other-window
  "g" #'ghostel-agents-refresh
  "s" #'ghostel-agents-cycle-sort
  "f" #'ghostel-agents-filter
  "a" #'ghostel-agents-start
  "A" #'ghostel-agents-start-remote
  "c" #'ghostel-agents-start-child
  "k" #'ghostel-agents-kill)

(define-derived-mode ghostel-agents-list-mode tabulated-list-mode
  "Ghostel-Agents"
  "Major mode of the dashboard `ghostel-agents-list' shows.
Each line is a ghostel terminal with the status its program reports.

\\{ghostel-agents-list-mode-map}"
  :interactive nil
  (setq default-directory (ghostel-agents--local-directory)
        tabulated-list-format
        [("Status" 19 ghostel-agents--status-lessp)
         ("Host" 14 t)
         ("Title" 30 ghostel-agents--title-lessp)
         ("Directory" 28 t)
         ("Message" 0 nil)]
        tabulated-list-padding 1
        tabulated-list-sort-key (cons "Status" nil)
        tabulated-list-entries #'ghostel-agents--entries
        mode-line-process '(:eval (ghostel-agents--mode-line)))
  (ghostel-agents--watch)
  (add-hook 'kill-buffer-hook #'ghostel-agents--unwatch nil t)
  (tabulated-list-init-header))

;;;###autoload
(defun ghostel-agents-list ()
  "Show the dashboard of ghostel terminals and what their programs report.
It lists every terminal of this Emacs and of the Emacs daemons on
`ghostel-agents-remote-hosts', the ones that need you first.
\\<ghostel-agents-list-mode-map>
\\[ghostel-agents-visit] visits the terminal on the line, \
\\[ghostel-agents-visit-other-window] in another window.
\\[ghostel-agents-refresh] asks the other machines for news, \
\\[ghostel-agents-cycle-sort] sorts and \\[ghostel-agents-filter] narrows.
\\[ghostel-agents-start] starts an agent here, \
\\[ghostel-agents-start-remote] on another machine.
\\[ghostel-agents-start-child] starts one \
as a child of the agent on the line.
\\[ghostel-agents-kill] kills a terminal.

Return the dashboard buffer."
  (interactive)
  (let ((buffer (get-buffer-create ghostel-agents-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'ghostel-agents-list-mode)
        (ghostel-agents-list-mode))
      (ghostel-agents--remote-refresh)
      (ghostel-agents--print))
    (pop-to-buffer-same-window buffer)
    buffer))


;;; Launching on another machine

(defun ghostel-agents--read-host ()
  "Read a host in the minibuffer.
Offers `ghostel-agents-remote-hosts' and the ssh configuration's hosts."
  (let* ((hosts (delete-dups
                 (append (mapcar #'ghostel-agents--host-name
                                 ghostel-agents-remote-hosts)
                         (ghostel-agents--ssh-config-hosts))))
         (default (or (pcase (and (derived-mode-p 'ghostel-agents-list-mode)
                                  (tabulated-list-get-id))
                        (`(,(and (pred stringp) host) . ,_) host))
                      (car hosts)))
         (host (completing-read (format-prompt "Host" default) hosts nil nil
                                nil 'ghostel-agents-host-history default)))
    (ghostel-agents--check-host host)
    host))

;;;###autoload
(defun ghostel-agents-start-remote (host agent &optional prompt directory)
  "Start AGENT on HOST, telling it PROMPT, in DIRECTORY there.
With `ghostel-agents-remote-mode' at `daemon' the terminal is created
in the Emacs daemon on HOST, which has to have ghostel-agents on its
`load-path'; the echo area names the new buffer once HOST answered,
and the dashboard lists it.  With `tramp' it is created in this Emacs
as `ghostel-agents-start' does, its shell running on HOST.

AGENT is looked up in the `ghostel-agents-alist' of this Emacs.
DIRECTORY defaults to the home directory on HOST.  Interactively,
read all four."
  (interactive
   (let* ((host (ghostel-agents--read-host))
          (agent (ghostel-agents--read-agent))
          (prompt (ghostel-agents--read-prompt))
          (default (or (ghostel-agents--host-option host :directory) "~/")))
     (list host agent prompt
           (if (eq ghostel-agents-remote-mode 'tramp)
               (file-remote-p
                (read-directory-name
                 "Directory: " (ghostel-agents--tramp-directory host default)
                 nil t)
                'localname)
             (read-string (format-prompt "Directory on %s" default host)
                          nil 'ghostel-agents-directory-history default)))))
  (ghostel-agents--check-host host)
  (if (eq ghostel-agents-remote-mode 'tramp)
      (ghostel-agents-start
       agent prompt (ghostel-agents--tramp-directory host directory))
    (ghostel-agents--start-on host agent prompt directory)))

(defun ghostel-agents--start-on (host agent prompt directory &optional parent)
  "Ask the daemon on HOST to start AGENT with PROMPT in DIRECTORY.
PARENT is the `ghostel-agents-id' of the terminal there whose agent
the new one is a child of, or nil.  The echo area tells how it went."
  (message "Starting %s on %s…" agent host)
  (ghostel-agents--remote-request
   host
   ;; A daemon with an older ghostel-agents takes no parent.
   (append (list 'start agent prompt directory
                 (ghostel-agents--agent-spec agent))
           (and parent (list parent)))
   (lambda (reply)
     (pcase reply
       (`(:ok ,(and (pred stringp) name))
        (message "Started %s on %s in %s" agent host name)
        (when (get-buffer ghostel-agents-buffer-name)
          (ghostel-agents--query-host host))
        (when ghostel-agents-attach-after-start
          (ghostel-agents-attach host name)))
       (`(,_ ,problem)
        (message "Could not start %s on %s: %s" agent host problem))))))


;;; Starting a child yourself

(defun ghostel-agents--parent-at-point ()
  "Return the agent on this line of the dashboard, as a parent to be.
A list (ID DIRECTORY HOST): its `ghostel-agents-id', its directory and
the host of its daemon, nil for this Emacs.  Signal an error when the
line has no agent that ghostel-agents started."
  (pcase-let
      ((`(,id ,directory ,host)
        (pcase (tabulated-list-get-id)
          ((and (pred bufferp) (pred buffer-live-p) buffer)
           (list (buffer-local-value 'ghostel-agents-id buffer)
                 (buffer-local-value 'default-directory buffer)
                 nil))
          (`(,host . ,(and (pred stringp) name))
           (let ((record (seq-find
                          (lambda (record)
                            (equal name (plist-get record :buffer)))
                          (plist-get (gethash host ghostel-agents--remote)
                                     :records))))
             (list (plist-get record :id)
                   ;; A TRAMP directory there is given without its host.
                   (and (not (plist-get record :host))
                        (plist-get record :directory))
                   host))))))
    (unless (stringp id)
      (user-error "No agent that ghostel-agents started is on this line"))
    (list id directory host)))

(defun ghostel-agents-start-child (agent &optional prompt)
  "Start AGENT as a child of the agent on this line and tell it PROMPT.
The child starts in the background, in the Emacs of its parent and in
its directory, and the dashboard lists it under the parent.  The parent
can read and steer it with the shell command `ghostel-agents'.
`ghostel-agents-max-depth' and `ghostel-agents-max-children' limit
what agents start, not what you start here.

Interactively, read AGENT and PROMPT."
  (interactive
   (progn (ghostel-agents--parent-at-point)
          (list (ghostel-agents--read-agent) (ghostel-agents--read-prompt)))
   ghostel-agents-list-mode)
  (pcase-let ((`(,id ,directory ,host) (ghostel-agents--parent-at-point)))
    (if host
        (ghostel-agents--start-on host agent prompt directory id)
      (ghostel-agents--launch agent prompt directory nil nil id)
      (ghostel-agents--redisplay))))

(provide 'ghostel-agents)

;;; ghostel-agents.el ends here
