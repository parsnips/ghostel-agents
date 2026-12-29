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

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'format-spec)
(require 'project)
(require 'tabulated-list)
(require 'ghostel)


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


;;; Variables

(defconst ghostel-agents-buffer-name "*ghostel-agents*"
  "Name of the dashboard buffer.")

(defvar-local ghostel-agents-agent nil
  "Name of the agent `ghostel-agents-start' launched in this terminal.")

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
terminal has a program; and `:agent', the name it was launched under."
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
            :agent ghostel-agents-agent))))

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

(defun ghostel-agents--launch (agent prompt directory &optional spec display)
  "Start AGENT in a new ghostel terminal in DIRECTORY and return its buffer.
PROMPT is the first thing to tell the agent, or nil.  SPEC describes
the agent as the plists of `ghostel-agents-alist' do; by default it is
looked up there.  DISPLAY is a `display-buffer' action that shows the
terminal, or nil to leave it in the background."
  (let* ((spec (or spec (ghostel-agents--agent-spec agent)))
         (prompt (and (stringp prompt) (not (string-blank-p prompt)) prompt))
         (default-directory
          (file-name-as-directory
           (expand-file-name (or directory default-directory))))
         (env (append (plist-get spec :env) ghostel-agents-environment))
         (hook ghostel-pre-spawn-hook)
         ;; `process-environment' is bound to the child's environment
         ;; while the hook runs, and its first entry for a variable wins.
         (ghostel-pre-spawn-hook
          (cons (lambda ()
                  (setq process-environment (append env process-environment)))
                (if (or (functionp hook) (not (listp hook)))
                    (list hook)
                  hook)))
         (buffer (ghostel-create
                  (ghostel-agents--buffer-name agent default-directory)
                  display)))
    (with-current-buffer buffer
      (setq ghostel-agents-agent agent))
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
(defun ghostel-agents--remote-start (agent &optional prompt directory spec)
  "Start AGENT in a new background terminal of this Emacs.
PROMPT, DIRECTORY and SPEC are as for `ghostel-agents--launch';
DIRECTORY defaults to the home directory.  Return the buffer name.
Another Emacs calls this through emacsclient."
  (buffer-name
   (ghostel-agents--launch agent prompt (or directory "~/") spec)))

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
    :host :method :live :agent)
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

(defun ghostel-agents--record-entry (record)
  "Return the `tabulated-list-entries' element for RECORD."
  (list (ghostel-agents--record-id record)
        (vector (ghostel-agents--record-status record)
                (ghostel-agents--record-host record)
                (or (ghostel-agents--clean (plist-get record :title))
                    (ghostel-agents--clean (plist-get record :buffer))
                    "")
                (or (ghostel-agents--clean (plist-get record :directory)) "")
                (or (ghostel-agents--clean (plist-get record :msg)) ""))))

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

(defun ghostel-agents--entries ()
  "Return the rows of the dashboard, as `tabulated-list-entries' wants them.
Ordered by status, then host with this machine first, then title.
Sorting by a column keeps that order among the rows equal in it."
  (sort (mapcar #'ghostel-agents--record-entry
                (cl-remove-if-not #'ghostel-agents--record-shown-p
                                  (ghostel-agents--records)))
        (lambda (a b)
          (let ((rank-a (ghostel-agents--entry-rank a))
                (rank-b (ghostel-agents--entry-rank b))
                (host-a (aref (cadr a) 1))
                (host-b (aref (cadr b) 1)))
            (cond ((/= rank-a rank-b) (< rank-a rank-b))
                  ((string= host-a host-b)
                   (string-lessp (aref (cadr a) 2) (aref (cadr b) 2)))
                  ((string= host-a "local"))
                  ((string= host-b "local") nil)
                  (t (string-lessp host-a host-b)))))))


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
         ("Title" 30 t)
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
\\[ghostel-agents-start-remote] on another machine and \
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
    (message "Starting %s on %s…" agent host)
    (ghostel-agents--remote-request
     host
     (list 'start agent prompt directory (ghostel-agents--agent-spec agent))
     (lambda (reply)
       (pcase reply
         (`(:ok ,(and (pred stringp) name))
          (message "Started %s on %s in %s" agent host name)
          (when (get-buffer ghostel-agents-buffer-name)
            (ghostel-agents--query-host host))
          (when ghostel-agents-attach-after-start
            (ghostel-agents-attach host name)))
         (`(,_ ,problem)
          (message "Could not start %s on %s: %s" agent host problem)))))))

(provide 'ghostel-agents)

;;; ghostel-agents.el ends here
