;;; ghostel-agents-test.el --- Tests for ghostel-agents -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Run with `make test'.  The tests tagged `native' start real
;; terminals and need ghostel's native module; the ones that talk to
;; another Emacs start a throwaway daemon and reach it through a
;; stand-in for ssh, a script that runs its command on this machine.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'ghostel-agents)

(declare-function ghostel--copy-all-text "ghostel-module")
(declare-function ghostel--load-module "ghostel-module-install")
(declare-function tramp-cleanup-all-connections "tramp-cmds")


;;; Helpers

(defconst ghostel-agents-test--directory
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory of this file.")

(defun ghostel-agents-test--native-p ()
  "Return non-nil when ghostel's native module is there to start terminals."
  (ignore-errors (ghostel--load-module))
  (fboundp 'ghostel--new))

(defun ghostel-agents-test--wait (predicate &optional seconds)
  "Wait until PREDICATE returns non-nil and return that, or fail.
Give up after SECONDS, default 15; timers and process output run meanwhile."
  (let ((deadline (+ (float-time) (or seconds 15)))
        value)
    (while (and (not (setq value (funcall predicate)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (or value (ert-fail (list "Timed out waiting for" predicate)))))

(defun ghostel-agents-test--terminal (name status &optional directory live)
  "Return a new buffer NAME that looks like a ghostel terminal.
STATUS is its `ghostel-program-status', DIRECTORY its `default-directory'.
Non-nil LIVE makes it count as having a program."
  (let ((buffer (generate-new-buffer name)))
    (with-current-buffer buffer
      (ghostel-mode)
      (setq ghostel-program-status status)
      (when directory (setq default-directory directory))
      (when live (setq-local ghostel--pty-out-function #'ignore)))
    buffer))

(defmacro ghostel-agents-test--with-clean-state (&rest body)
  "Run BODY without dashboard, remote answers or user configuration.
Buffers BODY leaves behind are killed."
  (declare (indent 0) (debug t))
  `(let ((ghostel-agents-remote-hosts nil)
         (ghostel-agents--remote (make-hash-table :test #'equal))
         (ghostel-agents-status-priority '(blocked error working done idle))
         (ghostel-agents-environment nil)
         (ghostel-agents-refresh-delay 0.01)
         (ghostel-agents-remote-poll-interval nil)
         (ghostel-program-status-functions nil)
         (kill-buffer-query-functions nil)
         (ghostel-query-before-killing nil)
         (before (buffer-list))
         (inhibit-message t))
     (unwind-protect
         (progn ,@body)
       (dolist (buffer (buffer-list))
         (unless (memq buffer before)
           (kill-buffer buffer))))))

(defun ghostel-agents-test--rows ()
  "Return the dashboard's rows top to bottom, each (ID . COLUMNS)."
  (with-current-buffer ghostel-agents-buffer-name
    (let (rows)
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (when-let* ((id (tabulated-list-get-id)))
            (push (cons id (mapcar #'substring-no-properties
                                   (tabulated-list-get-entry)))
                  rows))
          (forward-line 1)))
      (nreverse rows))))

(defun ghostel-agents-test--text (buffer)
  "Return what the terminal in BUFFER shows, scrollback included."
  (with-current-buffer buffer
    (or (ghostel--copy-all-text ghostel--term) "")))

(defun ghostel-agents-test--write-script (directory name text)
  "Write the executable shell script NAME with TEXT into DIRECTORY."
  (let ((file (expand-file-name name directory)))
    (with-temp-file file (insert text))
    (set-file-modes file #o755)
    file))

(defconst ghostel-agents-test--fake-ssh "#!/bin/sh
# Stand-in for ssh: skip the options and the host, then run the rest
# through a shell as sshd would.
while [ $# -gt 0 ]; do
  case \"$1\" in
    -o) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
host=$1
shift
case \"$host\" in
  down) echo 'ssh: connect to host down port 22: Connection refused' >&2
        exit 255 ;;
  slow) exec sleep 60 ;;
esac
exec /bin/sh -c \"$*\"
"
  "Script that stands in for ssh.")

(defconst ghostel-agents-test--fake-agent "#!/bin/sh
# Stand-in for an agent: write the first argument to the file the
# environment names, report it as the message of an OSC 7501 status,
# on one line as the protocol wants, then wait.
printf %s \"$1\" > \"$GHOSTEL_AGENTS_TEST\"
printf '\\033]7501;state=working:app=fake:msg=%s\\033\\\\' \\
  \"$(printf %s \"$1\" | tr '\\n' ' ' | base64 | tr -d '\\n')\"
exec cat
"
  "Script that stands in for an agent.")

(defun ghostel-agents-test--argument (scripts)
  "Return the argument the fake agent in SCRIPTS was started with, or nil."
  (let ((file (expand-file-name "argument" scripts)))
    (and (file-exists-p file)
         (with-temp-buffer
           (insert-file-contents file)
           (buffer-string)))))

(defmacro ghostel-agents-test--with-scripts (&rest body)
  "Run BODY with the stand-ins for ssh and an agent in a new directory.
`ghostel-agents-ssh-program' is the fake ssh and `ghostel-agents-alist'
has the agent \"fake\", whose environment names the file
`ghostel-agents-test--argument' reads; the directory is bound to `scripts'."
  (declare (indent 0) (debug t))
  `(let* ((scripts (file-name-as-directory
                    (make-temp-file "ghostel-agents-test-" t)))
          (ghostel-agents-ssh-program
           (ghostel-agents-test--write-script
            scripts "fake-ssh" ghostel-agents-test--fake-ssh))
          (ghostel-agents-alist
           `(("fake" :command
              ,(ghostel-agents-test--write-script
                scripts "fake-agent" ghostel-agents-test--fake-agent)
              :env (,(concat "GHOSTEL_AGENTS_TEST=" scripts "argument"))))))
     (unwind-protect
         (progn ,@body)
       (delete-directory scripts t))))


;;; Quoting and encoding

(ert-deftest ghostel-agents-test-sh-quote ()
  "A quoted string is one shell word, whatever it holds."
  (should (equal "'plain'" (ghostel-agents--sh-quote "plain")))
  (should (equal "'it'\\''s'" (ghostel-agents--sh-quote "it's")))
  (dolist (text '("it's a \"test\" $HOME `id` \\ ; | &" "two\nlines" "naïve ✓"))
    (should (equal text
                   (with-temp-buffer
                     (call-process "/bin/sh" nil t nil "-c"
                                   (concat "printf %s "
                                           (ghostel-agents--sh-quote text)))
                     (buffer-string))))))

(ert-deftest ghostel-agents-test-encode-round-trip ()
  "An object survives encoding, as text no shell touches."
  (let ((object '(1 start "claude" "fix \"it\"\nnow: naïve ✓ \\ 'q'" nil
                    (:env ("A=1") :prompt-style follow-up))))
    (should (equal object
                   (ghostel-agents--decode (ghostel-agents--encode object))))
    (should (string-match-p "\\`[A-Za-z0-9+/=]+\\'"
                            (ghostel-agents--encode object)))))

(ert-deftest ghostel-agents-test-emacsclient-command ()
  "The remote command line is safe in any shell and honors host options."
  (let* ((ghostel-agents-remote-emacsclient "emacsclient")
         (ghostel-agents-remote-hosts
          '("plain" ("fancy" :emacsclient "/opt/bin/emacsclient -s work")))
         (payload (ghostel-agents--encode '(1 dump)))
         (plain (ghostel-agents--emacsclient-command
                 "plain" 'ghostel-agents--serve payload))
         (fancy (ghostel-agents--emacsclient-command
                 "fancy" 'ghostel-agents--serve payload "-t")))
    (should (string-prefix-p "emacsclient -e '(progn " plain))
    (should (string-prefix-p "/opt/bin/emacsclient -s work -t -e '" fancy))
    ;; Nothing a shell could interpret differently inside the quotes.
    (should-not (string-match-p "[\\\\`$]" plain))
    (should (= 2 (cl-count ?' plain)))))

(ert-deftest ghostel-agents-test-attach-command ()
  "The attach command is ssh with a terminal and one line for the far shell."
  (let* ((ghostel-agents-ssh-program "ssh")
         (ghostel-agents-ssh-attach-args '("-t"))
         (ghostel-agents-remote-emacsclient "emacsclient")
         (ghostel-agents-remote-hosts nil)
         (name "*fake: it's*")
         (command (ghostel-agents--attach-command "box" name)))
    (should (equal '("ssh" "-t" "box") (butlast command)))
    ;; A shell splits the line into sh, -c, the script, a name for it
    ;; and the emacsclient command, each as it was.
    (should (equal (list "sh" "-c" ghostel-agents--attach-script
                         "ghostel-agents"
                         (ghostel-agents--emacsclient-command
                          "box" 'ghostel-agents--remote-select
                          (ghostel-agents--encode name) "-t"))
                   (with-temp-buffer
                     (call-process "/bin/sh" nil t nil "-c"
                                   (concat "for word in " (car (last command))
                                           "; do printf '%s\\0' \"$word\"; done"))
                     (split-string (buffer-string) "\0" t))))))

(ert-deftest ghostel-agents-test-attach-script ()
  "The attach script takes a terminal of its own only when it must."
  (let* ((directory (file-name-as-directory
                     (make-temp-file "ghostel-agents-test-" t)))
         (mine (expand-file-name "terminal" directory))
         (run (lambda (tty)
                ;; `tty' and `script' are stand-ins, found first on PATH.
                (ghostel-agents-test--write-script
                 directory "tty" (concat "#!/bin/sh\n" tty "\n"))
                (with-temp-buffer
                  (let ((process-environment
                         (cons (concat "PATH=" directory path-separator
                                       (getenv "PATH"))
                               process-environment)))
                    (call-process "/bin/sh" nil t nil "-c"
                                  ghostel-agents--attach-script
                                  "ghostel-agents" "printf %s ran"))
                  (buffer-string)))))
    (unwind-protect
        (progn
          (with-temp-file mine)
          (ghostel-agents-test--write-script
           directory "script" "#!/bin/sh\nprintf '<%s>' \"$@\"\n")
          ;; No terminal: the command runs as it is.
          (should (equal "ran" (funcall run "echo 'not a tty'; exit 1")))
          ;; A terminal the user may open: likewise.
          (should (equal "ran"
                         (funcall run (concat "printf '%s\\n' "
                                              (ghostel-agents--sh-quote mine)))))
          ;; One the user may not open: under script(1), which makes another.
          (should (equal "<-qfc><printf %s ran></dev/null>"
                         (funcall run "echo /nonexistent/terminal"))))
      (delete-directory directory t))))

(ert-deftest ghostel-agents-test-check-host ()
  "A host that ssh would take for an option is refused."
  (should-error (ghostel-agents--check-host "-oProxyCommand=evil")
                :type 'user-error)
  (should-error (ghostel-agents--check-host "") :type 'user-error)
  (should-error (ghostel-agents--check-host "a b") :type 'user-error)
  (should-not (ghostel-agents--check-host "user@box.example")))


;;; Launch command lines

(ert-deftest ghostel-agents-test-command-line ()
  "The prompt lands where the agent's description says."
  (should (equal "claude"
                 (ghostel-agents--command-line "claude" nil nil)))
  (should (equal "claude 'fix it'"
                 (ghostel-agents--command-line "claude" nil "fix it")))
  (should (equal "claude --model opus 'don'\\''t'"
                 (ghostel-agents--command-line
                  "claude" '(:command "claude --model opus") "don't")))
  (should (equal "opencode --prompt 'go'"
                 (ghostel-agents--command-line
                  "opencode" '(:prompt-flag "--prompt") "go")))
  (should (equal "aider"
                 (ghostel-agents--command-line
                  "aider" '(:prompt-style follow-up) "later"))))

(ert-deftest ghostel-agents-test-buffer-name ()
  "A new terminal is named after the agent and the directory."
  (let ((ghostel-agents-buffer-name-format "*%a: %d*"))
    (should (equal "*claude: api*"
                   (ghostel-agents--buffer-name "claude" "/src/api/")))
    (should (equal "*claude: /*"
                   (ghostel-agents--buffer-name "claude" "/")))))


;;; Status records

(ert-deftest ghostel-agents-test-summary-entry ()
  "The program's own record stands for a terminal unless one is more urgent."
  (should-not (ghostel-agents--summary-entry nil))
  (should (equal '("" :state working)
                 (ghostel-agents--summary-entry
                  '(("sub" :state idle) ("" :state working)))))
  (should (equal '("sub" :state blocked :kind permission)
                 (ghostel-agents--summary-entry
                  '(("" :state working)
                    ("sub" :state blocked :kind permission)
                    ("old" :state blocked)))))
  ;; As urgent as the root is not more urgent.
  (should (equal '("" :state working :msg "root")
                 (ghostel-agents--summary-entry
                  '(("sub" :state working) ("" :state working :msg "root")))))
  (should (equal '("sub" :state done)
                 (ghostel-agents--summary-entry '(("sub" :state done))))))

(ert-deftest ghostel-agents-test-buffer-record ()
  "A record carries the status, the place and whether the terminal lives."
  (ghostel-agents-test--with-clean-state
    (let* ((local (ghostel-agents-test--terminal
                   "*t-local*"
                   '(("" :state blocked :kind permission :progress 40
                      :app "claude" :title "Fix\nit" :msg "Allow Bash?"))
                   (expand-file-name "~/") t))
           (remote (ghostel-agents-test--terminal
                    "*t-remote*" nil "/ssh:devbox:/srv/app/"))
           (record (ghostel-agents--buffer-record local)))
      (should (equal "*t-local*" (plist-get record :buffer)))
      (should (eq 'blocked (plist-get record :state)))
      (should (eq 'permission (plist-get record :kind)))
      (should (eql 40 (plist-get record :progress)))
      (should (equal "claude" (plist-get record :app)))
      (should (equal "Fix it" (plist-get record :title)))
      (should (equal "Allow Bash?" (plist-get record :msg)))
      (should (equal "~" (plist-get record :directory)))
      (should (eq t (plist-get record :live)))
      (should-not (plist-get record :host))
      ;; Plain data: it has to print and read back unchanged.
      (should (equal record (ghostel-agents--decode
                             (ghostel-agents--encode record))))
      (let ((record (ghostel-agents--buffer-record remote)))
        (should (equal "devbox" (plist-get record :host)))
        (should (equal "ssh" (plist-get record :method)))
        (should (equal "/srv/app" (plist-get record :directory)))
        (should-not (plist-get record :state))
        (should-not (plist-get record :live))))))


;;; Dashboard

(ert-deftest ghostel-agents-test-list-order ()
  "The dashboard lists every terminal, the ones that need you first."
  (ghostel-agents-test--with-clean-state
    (let ((idle (ghostel-agents-test--terminal
                 "*t-idle*" '(("" :state idle)) nil t))
          (done (ghostel-agents-test--terminal
                 "*t-done*" '(("" :state done :msg "All green")) nil t))
          (plain (ghostel-agents-test--terminal "*t-plain*" nil nil t))
          (exited (ghostel-agents-test--terminal "*t-exited*" nil))
          (working (ghostel-agents-test--terminal
                    "*t-working*" '(("" :state working :progress 42)) nil t))
          (failed (ghostel-agents-test--terminal
                   "*t-error*" '(("" :state error)) nil t))
          (blocked (ghostel-agents-test--terminal
                    "*t-blocked*"
                    '(("" :state blocked :kind question :title "Which one?"))
                    "/ssh:devbox:/srv/" t)))
      (ghostel-agents-list)
      (let ((rows (ghostel-agents-test--rows)))
        (should (equal (list blocked failed working done idle plain exited)
                       (mapcar #'car rows)))
        (should (equal '("blocked:question" "ssh:devbox" "Which one?" "/srv" "")
                       (cdr (assq blocked rows))))
        (should (equal "working 42%" (cadr (assq working rows))))
        (should (equal "All green" (nth 5 (assq done rows))))
        (should (equal '("-" "local" "*t-plain*")
                       (seq-take (cdr (assq plain rows)) 3)))
        (should (equal "exited" (cadr (assq exited rows)))))
      ;; The status faces the specification asks for.
      (with-current-buffer ghostel-agents-buffer-name
        (goto-char (point-min))
        (should (eq 'error (get-text-property (1+ (point)) 'face)))))))

(ert-deftest ghostel-agents-test-list-sort-and-filter ()
  "Sorting cycles through the columns and a filter narrows the rows."
  (ghostel-agents-test--with-clean-state
    (let ((a (ghostel-agents-test--terminal
              "*t-a*" '(("" :state idle :title "zebra")) nil t))
          (b (ghostel-agents-test--terminal
              "*t-b*" '(("" :state blocked :title "apple"))
              "/ssh:devbox:/srv/" t)))
      (with-current-buffer (ghostel-agents-list)
        (should (equal (list b a) (mapcar #'car (ghostel-agents-test--rows))))
        (ghostel-agents-cycle-sort)     ; host
        (should (equal "Host" (car tabulated-list-sort-key)))
        (should (equal (list a b) (mapcar #'car (ghostel-agents-test--rows))))
        (ghostel-agents-cycle-sort)     ; title
        (should (equal (list b a) (mapcar #'car (ghostel-agents-test--rows))))
        (ghostel-agents-cycle-sort)     ; directory
        (ghostel-agents-cycle-sort)     ; status again
        (should (equal "Status" (car tabulated-list-sort-key)))
        (ghostel-agents-filter '(status . idle))
        (should (equal (list a) (mapcar #'car (ghostel-agents-test--rows))))
        (should (equal " [status:idle]" (ghostel-agents--mode-line)))
        (ghostel-agents-filter '(host . "devbox"))
        (should (equal (list b) (mapcar #'car (ghostel-agents-test--rows))))
        (ghostel-agents-filter '(host . "local"))
        (should (equal (list a) (mapcar #'car (ghostel-agents-test--rows))))
        (ghostel-agents-filter nil)
        (should (= 2 (length (ghostel-agents-test--rows))))))))

(ert-deftest ghostel-agents-test-list-remote-rows ()
  "Answers of other machines are rows of the same dashboard."
  (ghostel-agents-test--with-clean-state
    (let ((ghostel-agents-remote-hosts '("box" "down" "new" "bare"))
          (ghostel-agents-skip-local-host nil)
          (ghostel-agents-remote-cache-seconds 3600)
          (local (ghostel-agents-test--terminal
                  "*t-local*" '(("" :state working)) nil t))
          visited)
      (puthash "box" (list :time (float-time)
                           :records '((:buffer "*claude: api*" :state blocked
                                       :kind permission :directory "~/src/api"
                                       :msg "Allow?" :live t)
                                      (:buffer "*shell*" :directory "~"
                                       :live t)))
               ghostel-agents--remote)
      (puthash "down" (list :time (float-time) :error "Connection refused")
               ghostel-agents--remote)
      (puthash "bare" (list :time (float-time) :records nil)
               ghostel-agents--remote)
      ;; Nothing is asked: every answer is fresh, and "new" is pending.
      (cl-letf (((symbol-function 'ghostel-agents--query-host)
                 (lambda (_host) nil)))
        (ghostel-agents-list))
      (let ((rows (ghostel-agents-test--rows)))
        (should (equal `(("box" . "*claude: api*") ,local ("box" . "*shell*")
                         ("bare") ("down") ("new"))
                       (mapcar #'car rows)))
        (should (equal '("blocked:permission" "box" "*claude: api*"
                         "~/src/api" "Allow?")
                       (cdr (assoc '("box" . "*claude: api*") rows))))
        (should (equal '("unreachable" "down" "" "" "Connection refused")
                       (cdr (assoc '("down") rows))))
        (should (equal "asking…" (cadr (assoc '("new") rows))))
        (should (equal "no terminals" (nth 5 (assoc '("bare") rows)))))
      (with-current-buffer ghostel-agents-buffer-name
        (ghostel-agents-filter '(host . "box"))
        (should (equal '(("box" . "*claude: api*") ("box" . "*shell*"))
                       (mapcar #'car (ghostel-agents-test--rows))))
        ;; RET on a remote row hands host and buffer name to the visitor.
        (let ((ghostel-agents-remote-visit-function
               (lambda (host name) (setq visited (list host name)))))
          (goto-char (point-min))
          (ghostel-agents-visit)
          (should (equal '("box" "*claude: api*") visited)))))))

(ert-deftest ghostel-agents-test-visit-local ()
  "RET on a terminal of this Emacs switches to its buffer."
  (ghostel-agents-test--with-clean-state
    (let ((terminal (ghostel-agents-test--terminal
                     "*t-visit*" '(("" :state done)) nil t)))
      (save-window-excursion
        (ghostel-agents-list)
        (goto-char (point-min))
        (should (eq terminal (tabulated-list-get-id)))
        (ghostel-agents-visit)
        (should (eq terminal (window-buffer)))))))

(ert-deftest ghostel-agents-test-auto-refresh ()
  "The dashboard follows status changes, new terminals and killed ones."
  (ghostel-agents-test--with-clean-state
    (let ((ghostel-agents-auto-refresh t)
          (ghostel-program-status-functions nil)
          (ghostel-mode-hook nil)
          (terminal (ghostel-agents-test--terminal
                     "*t-auto*" '(("" :state working)) nil t)))
      (ghostel-agents-list)
      (should (equal "working" (cadr (assq terminal (ghostel-agents-test--rows)))))
      (with-current-buffer terminal
        (ghostel-set-program-status
         '(("" :state blocked :kind permission :msg "May I?"))))
      (ghostel-agents-test--wait
       (lambda ()
         (equal '("blocked:permission" "local" "*t-auto*")
                (seq-take (cdr (assq terminal (ghostel-agents-test--rows))) 3))))
      (let ((second (ghostel-agents-test--terminal "*t-auto-2*" nil nil t)))
        (ghostel-agents-test--wait
         (lambda () (assq second (ghostel-agents-test--rows))))
        (kill-buffer second)
        (ghostel-agents-test--wait
         (lambda () (not (assq second (ghostel-agents-test--rows))))))
      ;; Killing the dashboard takes its hooks along.
      (kill-buffer ghostel-agents-buffer-name)
      (should-not (memq #'ghostel-agents--schedule-redisplay
                        ghostel-program-status-functions)))))


;;; Hosts

(ert-deftest ghostel-agents-test-hosts ()
  "Hosts come from the option, without this machine, and from ssh's file."
  (let* ((ghostel-agents-remote-hosts
          `("box" ("gpu" :directory "/data") ,(system-name) "box"))
         (ghostel-agents-skip-local-host t)
         (config (make-temp-file "ghostel-agents-ssh-config"))
         (ghostel-agents-ssh-config-file config))
    (unwind-protect
        (progn
          (should (equal '("box" "gpu") (ghostel-agents--hosts)))
          (should (equal "/data" (ghostel-agents--host-option "gpu" :directory)))
          (should-not (ghostel-agents--host-option "box" :directory))
          (let ((ghostel-agents-skip-local-host nil))
            (should (member (system-name) (ghostel-agents--hosts))))
          (with-temp-file config
            (insert "Host one two\n  HostName 10.0.0.1\n"
                    "host *.internal !bastion\n"
                    "Host=three\n# Host four\n"))
          (should (equal '("one" "two" "three")
                         (ghostel-agents--ssh-config-hosts))))
      (delete-file config))))


;;; Requests

(ert-deftest ghostel-agents-test-serve ()
  "A request is answered with a value or with the error it ran into."
  (ghostel-agents-test--with-clean-state
    (let ((terminal (ghostel-agents-test--terminal
                     "*t-serve*" '(("" :state done :msg "naïve ✓")) nil t))
          (ask (lambda (request)
                 (let ((answer (ghostel-agents--serve
                                (ghostel-agents--encode request))))
                   (should (string-prefix-p ghostel-agents--reply-marker answer))
                   (ghostel-agents--parse-reply 0 answer)))))
      (pcase-let ((`(:ok ,records) (funcall ask '(1 dump))))
        (should (equal (list (ghostel-agents--buffer-record terminal))
                       (cl-remove-if-not
                        (lambda (record)
                          (equal "*t-serve*" (plist-get record :buffer)))
                        records))))
      (should (equal :error (car (funcall ask '(1 frobnicate)))))
      (should (string-match-p "version" (cadr (funcall ask '(99 dump)))))
      (should (equal :error
                     (car (ghostel-agents--parse-reply
                           0 (ghostel-agents--serve "not base64 at all!"))))))))

(ert-deftest ghostel-agents-test-parse-reply ()
  "An answer is found among other output; without one the reason is."
  (let ((answer (concat ghostel-agents--reply-marker
                        (ghostel-agents--encode '(:ok ("a" "b"))))))
    (should (equal '(:ok ("a" "b"))
                   (ghostel-agents--parse-reply
                    0 (format "motd noise\n\"%s\"\n" answer))))
    (should (equal '(:error "ssh: connect to host x port 22: Connection refused")
                   (ghostel-agents--parse-reply
                    255 "Warning: something\nssh: connect to host x port 22: Connection refused\n")))
    (should (string-match-p
             "not on the load-path"
             (cadr (ghostel-agents--parse-reply
                    1 "*ERROR*: Cannot open load file: No such file or directory, ghostel-agents\n"))))
    (should (string-match-p "exited with status 7"
                            (cadr (ghostel-agents--parse-reply 7 ""))))
    ;; A reply that is neither kind of answer is not trusted.
    (should (equal '(:error "the answer could not be read")
                   (ghostel-agents--parse-reply
                    0 (concat ghostel-agents--reply-marker
                              (ghostel-agents--encode '(surprise))))))))

(ert-deftest ghostel-agents-test-received-records ()
  "Only records, and only their own keys, are kept of what a host sent."
  (should-not (ghostel-agents--received-records "nonsense"))
  (should-not (ghostel-agents--received-records '(1 . 2)))
  (let ((records (ghostel-agents--received-records
                  '((:buffer "*a*" :state done :buf "smuggled"
                     :placeholder pending :daemon "elsewhere")
                    "junk" (:state idle) (:buffer 7) (odd)))))
    (should (= 1 (length records)))
    (should (equal "*a*" (plist-get (car records) :buffer)))
    (should (eq 'done (plist-get (car records) :state)))
    (dolist (key '(:buf :placeholder :daemon))
      (should-not (plist-member (car records) key)))))

(ert-deftest ghostel-agents-test-request-failures ()
  "A host that refuses, hangs or cannot be run answers with an error."
  (ghostel-agents-test--with-clean-state
    (ghostel-agents-test--with-scripts
      (let ((ghostel-agents-remote-timeout 1)
            replies)
        (ghostel-agents--remote-request
         "down" '(dump) (lambda (reply) (push (cons 'down reply) replies)))
        (ghostel-agents--remote-request
         "slow" '(dump) (lambda (reply) (push (cons 'slow reply) replies)))
        (let ((ghostel-agents-ssh-program "/nonexistent/ssh"))
          (ghostel-agents--remote-request
           "box" '(dump) (lambda (reply) (push (cons 'missing reply) replies))))
        (ghostel-agents-test--wait (lambda () (= 3 (length replies))))
        (should (equal '(:error "ssh: connect to host down port 22: Connection refused")
                       (alist-get 'down replies)))
        (should (string-match-p "no answer within"
                                (cadr (alist-get 'slow replies))))
        (should (eq :error (car (alist-get 'missing replies))))
        ;; Nothing is left running or lying around.
        (should-not (cl-find-if
                     (lambda (process)
                       (string-prefix-p "ghostel-agents-" (process-name process)))
                     (process-list)))
        (should-not (cl-find-if
                     (lambda (buffer)
                       (string-prefix-p " *ghostel-agents-ssh" (buffer-name buffer)))
                     (buffer-list)))))))

(ert-deftest ghostel-agents-test-unreachable-row ()
  "A host that cannot be reached shows as such, next to the terminals here."
  (ghostel-agents-test--with-clean-state
    (ghostel-agents-test--with-scripts
      (let ((ghostel-agents-remote-hosts '("down"))
            (ghostel-agents-skip-local-host nil)
            (local (ghostel-agents-test--terminal
                    "*t-here*" '(("" :state idle)) nil t)))
        (ghostel-agents-list)
        (should (equal "asking…"
                       (cadr (assoc '("down") (ghostel-agents-test--rows)))))
        (ghostel-agents-test--wait
         (lambda ()
           (equal "unreachable"
                  (cadr (assoc '("down") (ghostel-agents-test--rows))))))
        (should (string-match-p
                 "Connection refused"
                 (nth 5 (assoc '("down") (ghostel-agents-test--rows)))))
        (should (assq local (ghostel-agents-test--rows)))))))


;;; Commands

(defmacro ghostel-agents-test--with-answers (answers &rest body)
  "Run BODY with the minibuffer answering from ANSWERS, in order.
ANSWERS is a list of strings, one for each question BODY asks."
  (declare (indent 1) (debug t))
  `(let ((answers ,answers))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (&rest _) (pop answers)))
               ((symbol-function 'read-string)
                (lambda (&rest _) (pop answers)))
               ((symbol-function 'read-directory-name)
                (lambda (&rest _) (pop answers))))
       ,@body)))

(ert-deftest ghostel-agents-test-start-interactive ()
  "\\[ghostel-agents-start] reads the agent, the prompt and the directory."
  (ghostel-agents-test--with-clean-state
    (let (launched)
      (cl-letf (((symbol-function 'ghostel-agents--launch)
                 (lambda (&rest arguments) (setq launched arguments))))
        (ghostel-agents-test--with-answers '("codex" "do it" "/tmp/")
          (call-interactively #'ghostel-agents-start))
        (should (equal '("codex" "do it" "/tmp/" nil) (seq-take launched 4)))
        ;; The terminal is shown, and an empty prompt is no prompt.
        (should (nth 4 launched))
        (ghostel-agents-test--with-answers '("claude" "  " "/tmp/")
          (call-interactively #'ghostel-agents-start))
        (should (equal '("claude" nil "/tmp/") (seq-take launched 3)))))))

(ert-deftest ghostel-agents-test-start-remote-interactive ()
  "\\[ghostel-agents-start-remote] asks the daemon, or goes through TRAMP."
  (ghostel-agents-test--with-clean-state
    (let ((ghostel-agents-remote-hosts '(("box" :directory "~/work")))
          (ghostel-agents-alist '(("claude" :command "claude --verbose")))
          (ghostel-agents-ssh-config-file nil)
          asked started)
      (cl-letf (((symbol-function 'ghostel-agents--remote-request)
                 (lambda (host request _callback)
                   (setq asked (list host request))))
                ((symbol-function 'ghostel-agents-start)
                 (lambda (&rest arguments) (setq started arguments))))
        (let ((ghostel-agents-remote-mode 'daemon))
          (ghostel-agents-test--with-answers '("box" "claude" "fix it" "~/work")
            (call-interactively #'ghostel-agents-start-remote))
          ;; The description of the agent travels along.
          (should (equal '("box" (start "claude" "fix it" "~/work"
                                        (:command "claude --verbose")))
                         asked))
          (should-not started))
        (let ((ghostel-agents-remote-mode 'tramp)
              (ghostel-agents-tramp-method "ssh"))
          (ghostel-agents-test--with-answers
              '("box" "claude" "fix it" "/ssh:box:/srv/app/")
            (call-interactively #'ghostel-agents-start-remote))
          (should (equal '("claude" "fix it" "/ssh:box:/srv/app/") started)))
        (should-error (ghostel-agents-start-remote "-oEvil" "claude")
                      :type 'user-error)))))

(ert-deftest ghostel-agents-test-kill ()
  "Killing a terminal from the dashboard asks first."
  (ghostel-agents-test--with-clean-state
    (let ((terminal (ghostel-agents-test--terminal
                     "*t-kill*" '(("" :state idle)) nil t))
          (other (ghostel-agents-test--terminal "*t-keep*" nil nil t)))
      (with-current-buffer (ghostel-agents-list)
        (ghostel-agents--goto-place (list terminal 1 0))
        (cl-letf (((symbol-function 'y-or-n-p) #'ignore))
          (ghostel-agents-kill))
        (should (buffer-live-p terminal))
        (cl-letf (((symbol-function 'y-or-n-p) #'always))
          (ghostel-agents-kill))
        (should-not (buffer-live-p terminal))
        ;; The row is gone and point is on the one that took its place.
        (should (equal (list other) (mapcar #'car (ghostel-agents-test--rows))))
        (should (eq other (tabulated-list-get-id)))))))


;;; Real terminals

(ert-deftest ghostel-agents-test-start-local ()
  "Starting an agent types its command, prompt and all, into a new shell."
  :tags '(native)
  (skip-unless (ghostel-agents-test--native-p))
  (ghostel-agents-test--with-clean-state
    (ghostel-agents-test--with-scripts
      (let* ((ghostel-shell "/bin/sh")
             (ghostel-agents-shell-settle-time 0.3)
             (ghostel-agents-environment '("GHOSTEL_AGENTS_UNUSED=1"))
             (prompt "it's a \"test\" of $HOME;\nsecond line: naïve ✓")
             (buffer (save-window-excursion
                       (ghostel-agents-start "fake" prompt scripts))))
        (should (equal "fake" (buffer-local-value 'ghostel-agents-agent buffer)))
        (should (string-match-p "\\`\\*fake: ghostel-agents-test-"
                                (buffer-name buffer)))
        (ghostel-agents-test--wait
         (lambda () (buffer-local-value 'ghostel-program-status buffer)))
        ;; The prompt arrived as one argument, byte for byte, and the
        ;; agent found the file to say so in its environment.
        (should (equal prompt (ghostel-agents-test--argument scripts)))
        ;; The dashboard shows it like any other terminal.
        (save-window-excursion
          (ghostel-agents-list)
          (let ((row (assq buffer (ghostel-agents-test--rows))))
            (should (equal "working" (cadr row)))
            (should (equal (string-replace "\n" " " prompt) (nth 5 row)))))))))

;; The TRAMP method Emacs tests itself with: a shell on this machine.
(defvar tramp-methods)
(defvar tramp-default-host-alist)
(defvar tramp-default-remote-shell)
(defvar tramp-verbose)
(defvar tramp-persistency-file-name)

(ert-deftest ghostel-agents-test-start-tramp ()
  "An agent started in a TRAMP directory runs there, environment and all."
  :tags '(native)
  (skip-unless (ghostel-agents-test--native-p))
  (require 'tramp)
  (ghostel-agents-test--with-clean-state
    (ghostel-agents-test--with-scripts
      (let* ((tramp-methods
              (cons `("mock"
                      (tramp-login-program ,tramp-default-remote-shell)
                      (tramp-login-args (("-i")))
                      (tramp-direct-async ("-c"))
                      (tramp-remote-shell ,tramp-default-remote-shell)
                      (tramp-remote-shell-args ("-c"))
                      (tramp-connection-timeout 10))
                    tramp-methods))
             (tramp-default-host-alist
              (cons `("\\`mock\\'" nil ,(system-name))
                    tramp-default-host-alist))
             (tramp-verbose 0)
             (tramp-persistency-file-name nil)
             (ghostel-agents-shell-settle-time 0.3)
             (prompt "over tramp: it's \"fine\"")
             (buffer (ghostel-agents--launch
                      "fake" prompt (concat "/mock::" scripts))))
        (unwind-protect
            (progn
              (ghostel-agents-test--wait
               (lambda () (buffer-local-value 'ghostel-program-status buffer)))
              (should (equal prompt (ghostel-agents-test--argument scripts)))
              (let ((record (ghostel-agents--buffer-record buffer)))
                (should (equal "mock" (plist-get record :method)))
                (should (equal (system-name) (plist-get record :host)))
                (should (eq t (plist-get record :live)))
                (should (equal record (ghostel-agents--decode
                                       (ghostel-agents--encode record))))
                (should (equal (concat "mock:" (system-name))
                               (ghostel-agents--record-host record)))))
          (kill-buffer buffer)
          (ignore-errors (tramp-cleanup-all-connections)))))))

(ert-deftest ghostel-agents-test-start-follow-up ()
  "A follow-up prompt is typed as a line after the agent started."
  :tags '(native)
  (skip-unless (ghostel-agents-test--native-p))
  (ghostel-agents-test--with-clean-state
    (let* ((ghostel-shell "/bin/sh")
           (ghostel-agents-shell-settle-time 0.3)
           (ghostel-agents-alist
            '(("reader" :command "read line; echo \"GOT:$line\"; cat"
               :prompt-style follow-up :prompt-delay 0.5)))
           (buffer (ghostel-agents--launch
                    "reader" "hello there" temporary-file-directory)))
      (ghostel-agents-test--wait
       (lambda ()
         (string-match-p "^GOT:hello there"
                         (ghostel-agents-test--text buffer)))))))

(ert-deftest ghostel-agents-test-remote-daemon ()
  "An agent starts in another Emacs and its status comes back to the list."
  :tags '(native)
  (skip-unless (ghostel-agents-test--native-p))
  (skip-unless (executable-find "emacsclient"))
  (ghostel-agents-test--with-clean-state
    (ghostel-agents-test--with-scripts
      (let* ((server (format "ghostel-agents-test-%d" (emacs-pid)))
             (emacsclient (format "%s -s %s" (executable-find "emacsclient")
                                  server))
             (ghostel-agents-remote-emacsclient emacsclient)
             (ghostel-agents-remote-hosts '("box"))
             (ghostel-agents-skip-local-host nil)
             (ghostel-agents-remote-cache-seconds 0)
             (prompt "remote: it's \"quoted\";\nsecond line: naïve ✓")
             (daemon
              (make-process
               :name "ghostel-agents-test-daemon"
               :buffer (generate-new-buffer " *ghostel-agents-test-daemon*")
               :command
               `(,(expand-file-name invocation-name invocation-directory)
                 "-Q" ,(concat "--fg-daemon=" server)
                 ,@(mapcan (lambda (directory) (list "-L" directory))
                           load-path)
                 "--eval"
                 ,(prin1-to-string
                   '(setq ghostel-shell "/bin/sh"
                          ghostel-agents-shell-settle-time 0.3)))
               :noquery t))
             started)
        (unwind-protect
            (progn
              (ghostel-agents-test--wait
               (lambda ()
                 (eql 0 (call-process-shell-command
                         (concat emacsclient " -e t") nil nil)))
               30)
              ;; Before anything runs there, the host answers with nothing.
              (ghostel-agents-list)
              (ghostel-agents-test--wait
               (lambda ()
                 (equal "connected"
                        (cadr (assoc '("box") (ghostel-agents-test--rows))))))
              ;; Start the agent there.
              (cl-letf (((symbol-function 'message)
                         (lambda (format-string &rest arguments)
                           (push (apply #'format format-string arguments)
                                 started))))
                (ghostel-agents-start-remote "box" "fake" prompt scripts)
                (ghostel-agents-test--wait
                 (lambda ()
                   (cl-find-if (lambda (text)
                                 (string-prefix-p "Started fake on box in" text))
                               started))))
              ;; Its status, prompt included, shows up in the dashboard.
              (ghostel-agents-test--wait
               (lambda ()
                 (ghostel-agents-refresh t)
                 (cl-find-if
                  (lambda (row)
                    (and (equal "box" (car-safe (car row)))
                         (equal "working" (cadr row))
                         (equal (string-replace "\n" " " prompt) (nth 5 row))))
                  (ghostel-agents-test--rows))))
              (should (equal prompt (ghostel-agents-test--argument scripts)))
              ;; RET on its row opens a frame of that Emacs in a terminal
              ;; here, showing the agent's buffer.
              (let* ((row (cl-find-if (lambda (row) (stringp (cdr-safe (car row))))
                                      (ghostel-agents-test--rows)))
                     (name (cdar row))
                     attached)
                (with-current-buffer ghostel-agents-buffer-name
                  (ghostel-agents--goto-place (list (car row) 1 0))
                  (save-window-excursion
                    (ghostel-agents-visit)
                    (setq attached (window-buffer))))
                (should (equal (format "*attach: box %s*" name)
                               (buffer-name attached)))
                ;; That Emacs has a frame whose window shows the buffer ...
                (ghostel-agents-test--wait
                 (lambda ()
                   (string-match-p
                    (regexp-quote (prin1-to-string name))
                    (shell-command-to-string
                     (concat emacsclient " -e "
                             (ghostel-agents--sh-quote
                              (prin1-to-string
                               '(mapcar (lambda (frame)
                                          (and (frame-parameter frame 'tty)
                                               (buffer-name
                                                (window-buffer
                                                 (frame-selected-window frame)))))
                                        (frame-list)))))))))
                ;; ... and the terminal here shows that frame: the mode
                ;; line of the other Emacs names the buffer.
                (ghostel-agents-test--wait
                 (lambda ()
                   (string-match-p (regexp-quote name)
                                   (ghostel-agents-test--text attached))))
                (should (ghostel-agents--live-p attached))))
          (ignore-errors
            (call-process-shell-command
             (concat emacsclient " -e '(kill-emacs)'") nil nil))
          (when (process-live-p daemon) (delete-process daemon)))))))

(provide 'ghostel-agents-test)

;;; ghostel-agents-test.el ends here
