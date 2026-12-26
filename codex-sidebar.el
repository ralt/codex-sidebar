;;; codex-sidebar.el --- Project and thread navigation for Codex CLI -*- lexical-binding: t; -*-

;; Author: Florian Margaine
;; Version: 0.6.0
;; URL: https://github.com/larrasket/codex-sidebar
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, terminals

;;; Commentary:
;; A project/thread sidebar backed by Codex app-server metadata.  Conversations
;; run in Ghostel or vterm buffers.  Selected responses are read on demand.
;; Start with M-x codex-sidebar-open.  Press ? for keys, / to find a
;; conversation, or n for a new one.  C-c C-s switches between panes.
;; The browser uses built-in project.el.  Projectile and Evil are optional.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'seq)
(require 'tab-line)
(require 'url-util)
(require 'project)
(require 'easymenu)
(declare-function projectile-project-root "projectile")
(declare-function projectile-add-known-project "projectile" (project))
(defvar projectile-project-root-cache)
(defvar projectile-known-projects)
(declare-function evil-define-minor-mode-key "evil-core" (state mode key def &rest bindings))
(declare-function evil-normalize-keymaps "evil-core" (&optional state))
(declare-function evil-normal-state "evil-states" (&optional arg))
(declare-function evil-mouse-drag-region "evil-commands" (event))
(declare-function evil-local-mode "evil-core" (&optional arg))
(declare-function evil-insert-state "evil-states" (&optional arg))
(declare-function evil-visual-type "evil-states" (&optional selection))
(declare-function evil-visual-make-selection "evil-states" (mark point &optional type message))
(declare-function evil-scroll-up "evil-commands" (count))
(declare-function evil-scroll-down "evil-commands" (count))
(declare-function evil-scroll-page-up "evil-commands" (count))
(declare-function evil-scroll-page-down "evil-commands" (count))
(declare-function org-cycle "org-cycle" (&optional arg))
(declare-function org-element-context "org-element" (&optional element))
(declare-function org-element-property "org-element" (property element))
(defvar org-inhibit-startup)
(defvar evil-visual-mark)
(defvar evil-visual-point)
(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function vterm-mode "vterm")
(declare-function vterm-copy-mode "vterm" (&optional arg))
(declare-function vterm--sentinel "vterm")
(defvar vterm-shell)
(defvar vterm-exit-functions)
(defvar vterm-kill-buffer-on-exit)
(defvar vterm-buffer-name-string)
(defvar vterm-eval-cmds)
(defvar vterm-enable-manipulate-selection-data-by-osc52)
(declare-function ghostel-exec "ghostel" (buffer program &optional args identity))
(declare-function ghostel-send-string "ghostel" (string &optional raw))
(declare-function ghostel-paste-string "ghostel" (string))
(declare-function ghostel-alt-screen-p "ghostel" ())
(declare-function ghostel--copy-all-text "ghostel-module" (term))
(declare-function ghostel-copy-mode "ghostel" (&optional sticky))
(declare-function ghostel-readonly-exit "ghostel" ())
(declare-function vterm-send-string "vterm" (string &optional paste-p))
(defvar ghostel-kill-buffer-on-exit)
(defvar ghostel-buffer-name-function)
(defvar ghostel-eval-cmds)
(defvar ghostel-enable-osc52)
(defvar ghostel--term)

(defgroup codex-sidebar nil "Codex projects and saved threads." :group 'tools)
(defcustom codex-sidebar-executable "codex" "Codex CLI executable." :type 'string)
(defcustom codex-sidebar-server-arguments '("app-server" "proxy")
  "Arguments for the metadata process.  These never start an inference turn."
  :type '(repeat string))
(defcustom codex-sidebar-terminal-backend
  (if (and (not (locate-library "vterm")) (locate-library "ghostel")) 'ghostel 'vterm)
  "Terminal to use for newly opened threads.  Live threads keep their backend.
Install the selected package and its native module separately."
  :type '(choice (const :tag "vterm" vterm)
                 (const :tag "Ghostel (libghostty-vt)" ghostel)))
(defcustom codex-sidebar-terminal-hook nil
  "Hook run once in each new terminal after its thread and root are set."
  :type 'hook)
(defcustom codex-sidebar-cli-arguments nil
  "Additional CLI arguments for interactive threads." :type '(repeat string))
(defcustom codex-sidebar-cli-workspace nil
  "Keep the CLI workspace in newly opened terminals.
By default Emacs owns sidebar navigation and file previews.  Set this
to non-nil for older clients without the tui_workspace feature."
  :type 'boolean)
(defcustom codex-sidebar-remote-endpoint "unix://"
  "Shared endpoint for terminal threads.  Nil uses the CLI's local resume path."
  :type '(choice (const nil) string))
(defcustom codex-sidebar-remotes nil
  "SSH profiles, each of the form (NAME :host HOST :directory DIR ...).
HOST is an OpenSSH destination or alias.  DIR is an absolute remote
directory for new threads.  Optional :executable defaults to \"codex\".
The remote Codex app-server daemon must already be running.  Connections
are made only when explicitly requested.  The UI runs locally by default.
Set :ui to remote to run the entire CLI in an SSH terminal instead."
  :type '(repeat (cons (string :tag "Name")
                       (plist :options ((:host string) (:directory string)
                                        (:executable string) (:ui (choice (const local) (const remote))))))))

(defcustom codex-sidebar-width 42 "Sidebar width in columns." :type 'integer)
(defcustom codex-sidebar-history-limit 500 "Maximum recent threads to fetch." :type 'integer)
(defcustom codex-sidebar-refresh-interval 5
  "Seconds between metadata checks while visible.  Zero disables checks."
  :type 'natnum)
(defcustom codex-sidebar-project-chat-count 6
  "Number of threads to show before the Show more action in a project."
  :type 'natnum)
(defcustom codex-sidebar-recent-count 12 "Threads shown in the Recent section." :type 'integer)
(defcustom codex-sidebar-request-timeout 30 "RPC timeout in seconds." :type 'number)
(defcustom codex-sidebar-state-file (locate-user-emacs-file "codex-sidebar-state.eld")
  "File holding chosen folders, sort order and folded groups."
  :type 'file)
(defcustom codex-sidebar-project-open-hook '(codex-sidebar-register-project)
  "Hook run after opening a new, resumed, or already running thread.
Each function receives the thread directory as its only argument.
By default, register its Git repository in Projectile's known projects."
  :type 'hook)

(defface codex-sidebar-project-face '((t :inherit font-lock-keyword-face :weight bold))
  "Project heading face.")
(defface codex-sidebar-live-face '((t :inherit success)) "Live terminal indicator.")
(defface codex-sidebar-attention-face '((t :inherit warning :weight bold))
  "Questions and approvals awaiting a decision.")

(defvar codex-sidebar--process nil)
(defvar codex-sidebar--ready nil)
(defvar codex-sidebar--pending (make-hash-table :test #'eql))
(defvar codex-sidebar--queue nil)
(defvar codex-sidebar--sequence 0)
(defvar codex-sidebar--threads nil)
(defvar codex-sidebar--drafts nil)
(defvar codex-sidebar--starting nil)
(defvar codex-sidebar--terminals (make-hash-table :test #'equal))
(defvar codex-sidebar--projects nil)
(defvar codex-sidebar--catalog nil)
(defvar codex-sidebar--catalog-generation 0)
(defvar codex-sidebar--collapsed nil)
(defvar codex-sidebar--sort 'priority)
(defvar codex-sidebar--poll-timer nil)
(defvar codex-sidebar--selected nil)
(defvar codex-sidebar--expanded nil)
(defvar codex-sidebar--state-loaded nil)
(defvar codex-sidebar--generation 0)
(defvar codex-sidebar--status "Not connected")
(defvar codex-sidebar--refreshing nil)
(defvar codex-sidebar--refresh-timer nil)
(defvar codex-sidebar--render-timer nil)
(defvar codex-sidebar--last-refresh 0)
(defvar-local codex-sidebar--full-projects nil)
(defvar-local codex-sidebar--all-recents nil)
(defvar-local codex-sidebar--reveal-id nil)
(defvar-local codex-sidebar-thread-id nil)
(defvar-local codex-sidebar-project-root nil)

(defun codex-sidebar--get (object key)
  "Read KEY from a JSON OBJECT."
  (and (hash-table-p object) (gethash key object)))

;; Key by the entire profile.  Editing a destination must never redirect an
;; existing tab, a pending action or an undo to a different machine.
(cl-defstruct (codex-sidebar--ssh (:constructor codex-sidebar--make-ssh))
  process expanded refreshing refresh-timer threads (generation 0) (status "Connect"))

(defvar codex-sidebar--ssh-states (make-hash-table :test #'equal))

(defun codex-sidebar--ssh-state (profile)
  (or (gethash profile codex-sidebar--ssh-states)
      (puthash profile (codex-sidebar--make-ssh) codex-sidebar--ssh-states)))

(defun codex-sidebar--ssh-command (profile args &optional terminal)
  "Build an OpenSSH argv for PROFILE and Codex ARGS.
Use a clean binary pipe for metadata and a PTY for a TERMINAL.  SSH
passes its remote command to a shell, so quote each argument separately."
  (let* ((options (cdr profile))
         (host (plist-get options :host))
         (exe (or (plist-get options :executable) "codex"))
         (command (cons exe args)))
    (unless (and (stringp host) (not (string-empty-p host))
                 (not (string-prefix-p "-" host))
                 (not (string-match-p "[[:space:][:cntrl:]]" host)))
      (user-error "Set :host to an OpenSSH destination"))
    (unless (and (seq-every-p (lambda (arg) (and (stringp arg)
                                                 (not (string-match-p "[[:cntrl:]]" arg))))
                              command)
                 (not (string-empty-p exe)) (not (string-prefix-p "-" exe)))
      (user-error "Invalid remote Codex command"))
    (list "ssh" (if terminal "-tt" "-T")
          "-o" "BatchMode=yes" "-o" "StrictHostKeyChecking=yes"
          "-o" "ClearAllForwardings=yes" "-o" "ForwardAgent=no"
          "-o" "ConnectTimeout=10" "-o" "ServerAliveInterval=30"
          "--" host (concat "exec " (mapconcat #'shell-quote-argument command " ")))))

(defvar codex-sidebar--ssh-controls (make-hash-table :test #'equal)
  "Private OpenSSH control socket paths by complete host profile.")

(defun codex-sidebar--local-ui-p (profile)
  "Whether PROFILE can use a local CLI with a private Unix socket."
  (and profile (not (eq (plist-get (cdr profile) :ui) 'remote))
       (featurep 'make-network-process '(:family local))))

(defun codex-sidebar--ssh-proxy-command (profile)
  "Build the app-server proxy command shared by the browser and UI.
OpenSSH multiplexes independent channels over one authenticated connection.
Never share a control socket across different Emacs instances or profiles."
  (let ((command (codex-sidebar--ssh-command profile '("app-server" "proxy"))))
    (if (not (codex-sidebar--local-ui-p profile)) command
      (let ((path (or (gethash profile codex-sidebar--ssh-controls)
                      (puthash profile (expand-file-name "mux" (make-temp-file "codex-ssh-" t))
                               codex-sidebar--ssh-controls))))
        (append (list (car command) "-S" path "-o" "ControlMaster=auto"
                      "-o" "ControlPersist=30s")
                (cdr command))))))

(defun codex-sidebar--clear-ssh-controls ()
  "Remove local control sockets on exit.  OpenSSH expires idle masters."
  (maphash (lambda (_profile socket)
             (ignore-errors
               (when (file-exists-p socket) (delete-file socket))
               (delete-directory (file-name-directory socket))))
           codex-sidebar--ssh-controls)
  (clrhash codex-sidebar--ssh-controls))

(defun codex-sidebar--key (profile id)
  "Qualify ID by PROFILE within Emacs only."
  (if profile (cons profile id) id))

(defun codex-sidebar--thread-key (thread)
  (codex-sidebar--key (gethash :remote thread) (gethash "id" thread)))

(defun codex-sidebar--history (profile)
  (if profile (codex-sidebar--ssh-threads (codex-sidebar--ssh-state profile))
    codex-sidebar--threads))

(defun codex-sidebar--set-history (profile threads)
  (codex-sidebar--label-duplicates threads)
  (if profile (setf (codex-sidebar--ssh-threads (codex-sidebar--ssh-state profile)) threads)
    (setq codex-sidebar--threads threads)))

(defun codex-sidebar--all-threads ()
  (append codex-sidebar--threads
          (cl-loop for profile in codex-sidebar-remotes
                   append (codex-sidebar--history profile))))

(defun codex-sidebar--ssh-ready-p (profile)
  (let ((process (codex-sidebar--ssh-process (codex-sidebar--ssh-state profile))))
    (and (process-live-p process) (process-get process 'codex-ready))))

(defun codex-sidebar--ssh-error (profile reason)
  (setf (codex-sidebar--ssh-status (codex-sidebar--ssh-state profile)) reason
        (codex-sidebar--ssh-refreshing (codex-sidebar--ssh-state profile)) nil)
  (codex-sidebar--schedule-render)
  (message "Codex SSH (%s): %s" (car profile) reason))

(defun codex-sidebar--process-error (process reason)
  (if-let* ((profile (process-get process 'codex-remote)))
      (codex-sidebar--ssh-error profile reason)
    (codex-sidebar--error reason)))

(defvar codex-sidebar--directory-cache nil
  "Directory cache bound for the duration of a sidebar render.")

(defun codex-sidebar--directory (directory)
  "Return a canonical local DIRECTORY, including a trailing slash."
  (when (file-remote-p directory) (user-error "Codex sidebar currently supports local directories"))
  (or (and codex-sidebar--directory-cache
           (gethash directory codex-sidebar--directory-cache))
      (let ((root (file-name-as-directory (file-truename (expand-file-name directory)))))
        (when codex-sidebar--directory-cache
          (puthash directory root codex-sidebar--directory-cache)
          (puthash root root codex-sidebar--directory-cache))
        root)))

(defun codex-sidebar--context ()
  "Return the current project, or a temporary directory project."
  (if (and (derived-mode-p 'codex-sidebar-mode) codex-sidebar--selected)
      (cl-find codex-sidebar--selected codex-sidebar--projects :key (lambda (p) (plist-get p :root)) :test #'equal)
    (let* ((root (unless (file-remote-p default-directory)
                   (or (and (featurep 'projectile)
                            (ignore-errors
                              ;; Notice repositories created since the last lookup.
                              (let ((projectile-project-root-cache (make-hash-table :test #'equal)))
                                (projectile-project-root))))
                       (when-let* ((project (project-current nil))) (project-root project))
                       (locate-dominating-file default-directory ".git"))))
           (directory (codex-sidebar--directory (or root default-directory))))
      (list :root directory :name (file-name-nondirectory (directory-file-name directory))
            :temporary (not root)))))

(defun codex-sidebar--load-state ()
  (unless codex-sidebar--state-loaded
    (setq codex-sidebar--state-loaded t)
    (when (file-readable-p codex-sidebar-state-file)
      (condition-case err
          (let ((state (with-temp-buffer
                         (insert-file-contents codex-sidebar-state-file)
                         (read (current-buffer)))))
            (when (eq (plist-get state :version) 1)
              (setq codex-sidebar--projects
                    (cl-remove-if-not
                     (lambda (p) (and (stringp (plist-get p :root))
                                      (file-name-absolute-p (plist-get p :root))
                                      (stringp (plist-get p :name))))
                     (plist-get state :projects))
                    codex-sidebar--collapsed (seq-intersection (plist-get state :collapsed)
                                                               '(pinned recents projects remote))
                    codex-sidebar--sort (if (eq (plist-get state :sort) 'recent) 'recent 'priority)
                    codex-sidebar--expanded (cl-remove-if-not #'stringp (plist-get state :expanded)))))
        (error (display-warning 'codex-sidebar (error-message-string err)))))))

(defun codex-sidebar--save-state ()
  (make-directory (file-name-directory codex-sidebar-state-file) t)
  (let ((temporary (make-temp-file (concat codex-sidebar-state-file "."))))
    (unwind-protect
        (progn
          (with-temp-file temporary
            (let ((print-length nil) (print-level nil))
              (prin1 (list :version 1 :projects codex-sidebar--projects
                           :expanded codex-sidebar--expanded :collapsed codex-sidebar--collapsed
                           :sort codex-sidebar--sort) (current-buffer))))
          (set-file-modes temporary #o600)
          (rename-file temporary codex-sidebar-state-file t))
      (when (file-exists-p temporary) (delete-file temporary)))))

(defun codex-sidebar--remember (project)
  (setq codex-sidebar--projects
        (cons project (cl-remove (plist-get project :root) codex-sidebar--projects
                                :key (lambda (p) (plist-get p :root)) :test #'equal)))
  (codex-sidebar--save-state))

(defun codex-sidebar--error (message-text)
  (setq codex-sidebar--status message-text codex-sidebar--refreshing nil)
  (codex-sidebar--render)
  (message "Codex: %s" message-text))

(defun codex-sidebar--send (message-object process)
  (let ((text (json-serialize message-object :null-object nil :false-object :false)))
    (if (process-get process 'websocket)
        (codex-sidebar--ws-send process 1 (encode-coding-string text 'utf-8))
      (process-send-string process (concat text "\n")))))

(defun codex-sidebar--bytes (number count)
  (apply #'unibyte-string
         (cl-loop for shift from (* 8 (1- count)) downto 0 by 8
                  collect (logand 255 (ash number (- shift))))))

(defun codex-sidebar--ws-send (process opcode payload)
  "Send a masked WebSocket PAYLOAD through the local Codex proxy PROCESS."
  (let* ((size (length payload))
         (mask (apply #'unibyte-string (cl-loop repeat 4 collect (random 256))))
         (masked (copy-sequence payload)))
    (dotimes (i size) (aset masked i (logxor (aref payload i) (aref mask (% i 4)))))
    (process-send-string
     process (concat (unibyte-string (logior 128 opcode))
                     (cond ((< size 126) (unibyte-string (logior 128 size)))
                           ((< size 65536) (concat (unibyte-string 254) (codex-sidebar--bytes size 2)))
                           (t (concat (unibyte-string 255) (codex-sidebar--bytes size 8))))
                     mask masked))))

(defun codex-sidebar--wire-filter (process chunk)
  "Handle JSONL or WebSocket framing without blocking on incomplete input."
  (if (not (process-get process 'websocket))
      (codex-sidebar--filter process chunk)
    (condition-case err
        (let ((data (concat (or (process-get process 'wire-input) "") chunk)))
          (unless (process-get process 'upgraded)
            (when-let* ((end (string-match "\r\n\r\n" data)))
              (let* ((headers (substring data 0 end))
                     (accept (base64-encode-string
                              (secure-hash 'sha1 (concat (process-get process 'ws-key)
                                                       "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") nil nil t) t)))
                (unless (and (string-match-p "\\`HTTP/1.[01] 101" headers)
                             (let ((case-fold-search t))
                               (string-match-p (concat "Sec-WebSocket-Accept: *" (regexp-quote accept)) headers)))
                  (error "Codex WebSocket upgrade failed: %s" (car (split-string headers "\r\n"))))
                (setq data (substring data (+ end 4)))
                (process-put process 'upgraded t)
                (when-let* ((timer (process-get process 'upgrade-timer))) (cancel-timer timer))
                (codex-sidebar--initialize process))))
          (when (process-get process 'upgraded)
            (let ((continue t))
              (while (and continue (>= (length data) 2))
                (let* ((first (aref data 0)) (second (aref data 1))
                       (opcode (logand first 15)) (length-code (logand second 127))
                       (header-size (cond ((= length-code 126) 4) ((= length-code 127) 10) (t 2))))
                  (when (or (/= 0 (logand first 112)) (/= 0 (logand second 128)))
                    (error "Unsupported Codex WebSocket frame"))
                  (if (< (length data) header-size)
                      (setq continue nil)
                    (let ((size (if (< length-code 126) length-code
                                  (let ((n 0))
                                    (cl-loop for i from 2 below header-size
                                             do (setq n (+ (ash n 8) (aref data i)))) n))))
                      (when (> size (* 8 1024 1024)) (error "Codex metadata frame exceeds 8 MiB"))
                      (if (< (length data) (+ header-size size))
                          (setq continue nil)
                        (let ((payload (substring data header-size (+ header-size size))))
                          (setq data (substring data (+ header-size size)))
                          (pcase opcode
                            (8 (delete-process process) (setq continue nil))
                            (9 (codex-sidebar--ws-send process 10 payload))
                            (10 nil)
                            ((or 0 1)
                             (when (= opcode 0)
                               (unless (process-get process 'fragment) (error "Unexpected WebSocket continuation"))
                               (setq payload (concat (process-get process 'fragment) payload)))
                             (if (= 0 (logand first 128))
                                 (process-put process 'fragment payload)
                               (process-put process 'fragment nil)
                               (codex-sidebar--dispatch
                                (json-parse-string (decode-coding-string payload 'utf-8)
                                                   :object-type 'hash-table :array-type 'list
                                                   :null-object nil :false-object :false) process)))
                            (_ (error "Unsupported WebSocket opcode %s" opcode)))))))))))
          (process-put process 'wire-input data))
      (error
       (codex-sidebar--process-error process (error-message-string err))
       (when (process-live-p process) (delete-process process))))))

(cl-defun codex-sidebar--rpc-now (method params success failure &optional (process codex-sidebar--process))
  (let* ((id (cl-incf codex-sidebar--sequence))
         (timer (run-at-time
                 codex-sidebar-request-timeout nil
                 (lambda ()
                   (when-let* ((pending (gethash id codex-sidebar--pending)))
                     (remhash id codex-sidebar--pending)
                     (funcall (nth 1 pending) (format "%s timed out; refresh to retry" method)))))))
    (puthash id (list success failure timer process) codex-sidebar--pending)
    (codex-sidebar--send `((id . ,id) (method . ,method) (params . ,params)) process)))

(defun codex-sidebar--dispatch (message-object &optional process)
  (let ((id (codex-sidebar--get message-object "id"))
        (method (codex-sidebar--get message-object "method"))
        (profile (and process (process-get process 'codex-remote))))
    (cond
     ;; A server request can have the same ID as an outstanding client RPC.
     ;; Observe the request only.  The CLI owns all answers and approvals.
     ((or (and id method) (equal method "serverRequest/resolved"))
      (codex-sidebar--observe-request profile method id (gethash "params" message-object)))
     (id
      (when-let* ((pending (gethash id codex-sidebar--pending))
                  ((eq (nth 3 pending) process)))
        (remhash id codex-sidebar--pending)
        (cancel-timer (nth 2 pending))
        (if-let* ((failure (codex-sidebar--get message-object "error")))
            (funcall (nth 1 pending) (or (codex-sidebar--get failure "message") "RPC error"))
          (funcall (car pending) (codex-sidebar--get message-object "result")))))
     ((and process (eq process codex-sidebar--process)
           (equal (gethash "method" message-object) "account/rateLimits/updated"))
      (let ((limits (codex-sidebar--get (gethash "params" message-object) "rateLimits")))
        (when (and limits (member (gethash "limitId" limits) '(nil "codex")))
          (codex-sidebar--store-usage process limits t))))
     ((and process (eq process codex-sidebar--process)
           (equal (gethash "method" message-object) "account/updated"))
      (codex-sidebar--store-usage process nil)
      (process-put process 'codex-usage-due 0)
      (codex-sidebar--refresh-usage))
     ((and (not profile) (equal (gethash "method" message-object) "project/changed"))
      (codex-sidebar--fetch-projects))
     ((equal method "item/completed")
      (codex-sidebar--observe-question profile (gethash "params" message-object)))
     ((member (gethash "method" message-object)
              '("thread/status/changed" "thread/readState/changed" "thread/settings/updated"))
      (codex-sidebar--update-thread (gethash "method" message-object) (gethash "params" message-object) profile))
     ((member (codex-sidebar--get message-object "method")
              '("thread/started" "thread/archived" "thread/name/updated"
                "thread/section/changed" "thread/project/updated" "turn/completed" "turn/started"))
      (when (member (gethash "method" message-object) '("turn/started" "turn/completed"))
        (codex-sidebar--update-thread (gethash "method" message-object) (gethash "params" message-object) profile))
      (when (equal (codex-sidebar--get message-object "method") "thread/started")
        (codex-sidebar--adopt-thread
         (codex-sidebar--get (codex-sidebar--get message-object "params") "thread") profile))
      (codex-sidebar--schedule-refresh profile)))))

(defun codex-sidebar--adopt-thread (thread &optional profile)
  "Associate a fresh CLI terminal with its server-issued THREAD identifier."
  (when profile (puthash :remote profile thread))
  (let* ((root (codex-sidebar--thread-root thread))
         (draft (cl-find-if
                 (lambda (d)
                   (and (equal profile (gethash :remote d))
                        (string-prefix-p "pending:" (gethash "id" d))
                        (equal root (codex-sidebar--thread-root d))))
                 codex-sidebar--drafts)))
    (when (and draft (not (gethash "forkedFromId" thread)))
      (let* ((old-id (codex-sidebar--thread-key draft)) (id (codex-sidebar--thread-key thread))
             (buffer (gethash old-id codex-sidebar--terminals)))
        (maphash (lambda (key value) (puthash key value draft)) thread)
        (remhash old-id codex-sidebar--terminals)
        (when (buffer-live-p buffer)
          (puthash id buffer codex-sidebar--terminals)
          (with-current-buffer buffer
            (setq codex-sidebar-thread-id id)
            (rename-buffer (format "*codex %s %s*"
                                   (or (car profile) (file-name-nondirectory (directory-file-name root)))
                                   (format "%.8s" (gethash "id" thread))) t)))
        (setq codex-sidebar--starting (delete (codex-sidebar--key profile root) codex-sidebar--starting))
        (codex-sidebar--render)))))

(defun codex-sidebar--filter (process text)
  "Decode complete JSON lines from PROCESS, preserving partial chunks in TEXT."
  (let* ((data (concat (or (process-get process 'partial) "") text))
         (start 0))
    (while (string-match "\n" data start)
      (let ((line (substring data start (match-beginning 0))))
        (setq start (match-end 0))
        (unless (string-empty-p line)
          (condition-case err
              (codex-sidebar--dispatch
               (json-parse-string line :object-type 'hash-table :array-type 'list
                                  :null-object nil :false-object :false) process)
            (error (codex-sidebar--process-error process (error-message-string err)))))))
    (process-put process 'partial (substring data start))))

(defun codex-sidebar--sentinel (process event)
  (when-let* ((timer (process-get process 'upgrade-timer))) (cancel-timer timer))
  (unless (process-live-p process)
    (let* ((profile (process-get process 'codex-remote))
           (state (and profile (codex-sidebar--ssh-state profile)))
           (reason (concat "Metadata server stopped: " (string-trim event))))
      (cond
       (state
        (when (eq (codex-sidebar--ssh-process state) process)
          (cl-incf (codex-sidebar--ssh-generation state))
          (setf (codex-sidebar--ssh-process state) nil
                (codex-sidebar--ssh-refreshing state) nil
                (codex-sidebar--ssh-status state) "Reconnect")
          (codex-sidebar--schedule-render)))
       ((eq process codex-sidebar--process)
        (setq codex-sidebar--ready nil codex-sidebar--process nil)
        (let ((queue codex-sidebar--queue))
          (setq codex-sidebar--queue nil)
          (dolist (request queue) (funcall (nth 3 request) reason)))))
      ;; A connection can only complete or cancel its own requests.
      (maphash (lambda (id request)
                 (when (eq (nth 3 request) process)
                   (remhash id codex-sidebar--pending)
                   (cancel-timer (nth 2 request))
                   (funcall (nth 1 request) reason)))
               codex-sidebar--pending))))

(defun codex-sidebar--handshake (process)
  "Upgrade PROCESS's binary proxy stream to the Codex WebSocket protocol."
  (let ((key (base64-encode-string
              (apply #'unibyte-string (cl-loop repeat 16 collect (random 256))) t)))
    (process-put process 'websocket t)
    (process-put process 'ws-key key)
    (process-put process 'upgrade-timer
                 (run-at-time codex-sidebar-request-timeout nil
                              (lambda ()
                                (when (and (process-live-p process)
                                           (not (process-get process 'upgraded)))
                                  (codex-sidebar--process-error process "WebSocket handshake timed out")
                                  (delete-process process)))))
    (process-send-string process
                         (concat "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                                 "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                                 "Sec-WebSocket-Key: " key "\r\n\r\n"))))

(defun codex-sidebar--ssh-connect (profile)
  "Open just the metadata channel for PROFILE."
  (unless (member profile codex-sidebar-remotes) (user-error "Unknown SSH profile"))
  (let ((state (codex-sidebar--ssh-state profile))
        (default-directory (expand-file-name "~/")))
    (unless (process-live-p (codex-sidebar--ssh-process state))
      (let ((process
             (make-process :name "codex-sidebar-ssh" :buffer nil
                           :stderr (get-buffer-create (format "*Codex SSH %s log*" (car profile)))
                           :command (codex-sidebar--ssh-proxy-command profile)
                           :coding 'binary :connection-type 'pipe :noquery t
                           :filter #'codex-sidebar--wire-filter :sentinel #'codex-sidebar--sentinel)))
        (process-put process 'codex-remote profile)
        (setf (codex-sidebar--ssh-process state) process
              (codex-sidebar--ssh-status state) "Connecting…")
        (codex-sidebar--handshake process)))
    (setf (codex-sidebar--ssh-expanded state) t)
    (codex-sidebar--render)))

(defun codex-sidebar--connect ()
  (unless (process-live-p codex-sidebar--process)
    (unless (executable-find codex-sidebar-executable)
      (user-error "Cannot find %s" codex-sidebar-executable))
    (setq codex-sidebar--ready nil)
    (let ((default-directory (expand-file-name "~/")))
      (setq codex-sidebar--process
            (make-process :name "codex-sidebar-server" :buffer nil
                          :stderr (get-buffer-create "*Codex sidebar server log*")
                          :command
                          (if (equal codex-sidebar-server-arguments '("app-server" "proxy"))
                              (list "/bin/sh" "-c"
                                    (format "%s app-server daemon start >&2 && exec %s app-server proxy"
                                            (shell-quote-argument codex-sidebar-executable)
                                            (shell-quote-argument codex-sidebar-executable)))
                            (cons codex-sidebar-executable codex-sidebar-server-arguments))
                          :coding (if (member "proxy" codex-sidebar-server-arguments) 'binary 'utf-8-unix)
                          :connection-type 'pipe :noquery t
                          :filter #'codex-sidebar--wire-filter :sentinel #'codex-sidebar--sentinel)))
    (if (member "proxy" codex-sidebar-server-arguments)
        (codex-sidebar--handshake codex-sidebar--process)
      (codex-sidebar--initialize codex-sidebar--process))))

(defun codex-sidebar--initialize (process)
  (codex-sidebar--rpc-now
   "initialize" '((clientInfo . ((name . "codex_sidebar")
                                 (title . "Emacs Codex Sidebar") (version . "0.5.0")))
                   (capabilities . ((experimentalApi . t))))
   (lambda (_result)
     (codex-sidebar--send '((method . "initialized")) process)
     (if-let* ((profile (process-get process 'codex-remote)))
         (progn (process-put process 'codex-ready t)
                (codex-sidebar--ssh-refresh profile))
       (setq codex-sidebar--ready t)
       (codex-sidebar--refresh-usage)
       (codex-sidebar--fetch-projects)
       (let ((queue codex-sidebar--queue))
         (setq codex-sidebar--queue nil)
         (dolist (request queue) (apply #'codex-sidebar--rpc-now request)))))
   (lambda (error-text)
     (when (process-live-p process) (delete-process process))
     (codex-sidebar--process-error process error-text))
   process))

(defun codex-sidebar--request-for (profile method params success &optional failure)
  "Send METHOD to PROFILE or to the local client for nil.
Never start an SSH connection implicitly, including when undoing an archive."
  (if (not profile)
      (codex-sidebar--request method params success failure)
    (let ((fail (or failure (apply-partially #'codex-sidebar--ssh-error profile))))
      (if (and (member profile codex-sidebar-remotes) (codex-sidebar--ssh-ready-p profile))
          (codex-sidebar--rpc-now method params success fail
                                  (codex-sidebar--ssh-process (codex-sidebar--ssh-state profile)))
        (funcall fail "Connect to this host first")))))

(defun codex-sidebar--request (method params success &optional failure)
  "Send an asynchronous metadata request; never block Emacs waiting for a reply."
  (let ((request (list method params success (or failure #'codex-sidebar--error))))
    (if (and codex-sidebar--ready (process-live-p codex-sidebar--process))
        (apply #'codex-sidebar--rpc-now request)
      (setq codex-sidebar--queue (append codex-sidebar--queue (list request)))
      (condition-case err
          (codex-sidebar--connect)
        ((error quit)
         ;; A synchronous startup failure has no sentinel to drain the queue.
         (setq codex-sidebar--queue (delq request codex-sidebar--queue))
         (funcall (nth 3 request) (error-message-string err))
         (signal (car err) (cdr err)))))))

(defun codex-sidebar--local-project (directory)
  "Build a project for a local DIRECTORY, preserving the chosen folder."
  (let ((root (codex-sidebar--directory directory)))
    (list :root root :name (if (equal root "/") root (file-name-nondirectory (directory-file-name root))))))

(defun codex-sidebar--server-project (data)
  "Read an app-server project, keeping all its usable local folders."
  (let* ((paths (mapcar (lambda (r) (codex-sidebar--get r "path"))
                        (codex-sidebar--get data "roots")))
         (roots (delete-dups
                 (cl-loop for path in paths
                          when (and (stringp path) (file-name-absolute-p path)
                                    (not (file-remote-p path)) (file-directory-p path))
                          collect (codex-sidebar--directory path)))))
    (when roots
      (list :root (car roots) :roots roots :id (gethash "id" data)
            :name (or (gethash "name" data) (plist-get (codex-sidebar--local-project (car roots)) :name))))))

(defun codex-sidebar--fetch-projects (&optional cursor accumulated generation)
  "Read Codex projects in their saved order.  Older servers can omit this API."
  (let ((token (or generation (cl-incf codex-sidebar--catalog-generation))))
    (codex-sidebar--request
     "project/list" `((limit . 100) (cursor . ,cursor) (sortKey . "position"))
     (lambda (result)
       (when (= token codex-sidebar--catalog-generation)
         (let ((items (append accumulated (gethash "data" result)))
               (next (gethash "nextCursor" result)))
           (if next
               (codex-sidebar--fetch-projects next items token)
             (let ((codex-sidebar--directory-cache (make-hash-table :test #'equal)))
               (setq codex-sidebar--catalog (delq nil (mapcar #'codex-sidebar--server-project items))))
             (codex-sidebar--schedule-render)))))
     #'ignore)))

(defcustom codex-sidebar-notify-function nil
  "Function called with EVENT and BUFFER for an open thread's activity.
EVENT is one of `completed', `input', `approval' or `error'.  Set this to
`codex-sidebar-notify' for Emacs messages and macOS desktop notifications."
  :type '(choice (const :tag "Off" nil) (function :tag "Notification function")))

(defvar codex-sidebar--activities (make-hash-table :test #'equal))

(defcustom codex-sidebar-notification-app nil
  "Optional macOS notification app built with macos/install-notifier.sh.
When unset or missing, use the built-in AppleScript runner."
  :type '(choice (const :tag "Use osascript" nil) directory))

(defcustom codex-sidebar-notification-details nil
  "Include project and saved thread names in notifications.
Leave nil for shared screens.  A prompt preview is never used as a title."
  :type 'boolean)

(defcustom codex-sidebar-notification-sounds
  '((completed . "Glass") (approval . "Ping") (input . "Tink") (error . "Basso"))
  "macOS notification sound names by event.  Omit an event to silence it."
  :type '(alist :key-type (choice (const completed) (const approval) (const input) (const error))
                :value-type string))

(defvar codex-sidebar--last-notified nil)
(defvar-local codex-sidebar--turn-start nil)

(defconst codex-sidebar--notification-script
  "on run argv
  set {heading, contextLine, detail, chime} to argv
  if chime is \"\" then
    display notification detail with title heading subtitle contextLine
  else
    display notification detail with title heading subtitle contextLine sound name chime
  end if
end run"
  "Pass all notification content as data, separate from the AppleScript.")

(defun codex-sidebar--notification-project (thread)
  "Return the project label for THREAD without exposing full paths."
  (when thread
    (or (car (gethash :remote thread))
        (plist-get (codex-sidebar--project-for thread codex-sidebar--catalog) :name)
        (when-let* ((root (codex-sidebar--thread-root thread)))
          (file-name-nondirectory (directory-file-name root))))))

(defun codex-sidebar--notification-line (text width)
  (when (and (stringp text) (not (string-blank-p text)))
    (truncate-string-to-width
     (string-trim (replace-regexp-in-string "[[:cntrl:]]+" " " text)) width nil nil "…")))

(defvar codex-sidebar--notifier nil)

(defun codex-sidebar--notification-key (id)
  "Opaque identifier for ID, including the full SSH profile if remote."
  (let ((print-level nil) (print-length nil))
    (secure-hash 'sha256 (encode-coding-string (prin1-to-string id) 'utf-8))))

(defun codex-sidebar--open-notification (target)
  "Focus the live tab for TARGET or resume exactly that saved conversation."
  (let* ((buffer (cl-find target (codex-sidebar--chat-buffers) :test #'equal
                          :key (lambda (b) (codex-sidebar--notification-key
                                            (buffer-local-value 'codex-sidebar-thread-id b)))))
         (thread (unless buffer
                   (cl-find target (codex-sidebar--all-threads) :test #'equal
                            :key (lambda (th) (codex-sidebar--notification-key
                                               (codex-sidebar--thread-key th))))))
         (window (and buffer (get-buffer-window buffer t)))
         (display-buffer-overriding-action
          (when (or (bound-and-true-p codex-sidebar-terminal-mode)
                    (bound-and-true-p codex-sidebar--reader-source))
            '((display-buffer-same-window)))))
    (cond
     (window (select-window window))
     (buffer (pop-to-buffer buffer '((display-buffer-use-some-window display-buffer-pop-up-window))))
     (thread (codex-sidebar--open-thread thread))
     (t (message "This Codex conversation is no longer available")))
    (when (or buffer thread)
      (when buffer (codex-sidebar--remember-tab (selected-window)))
      (select-frame-set-input-focus (selected-frame)))))

(defun codex-sidebar--notifier-filter (process chunk)
  "Accept complete click events from the native helper, never Lisp or commands."
  (let* ((data (concat (process-get process 'partial) chunk))
         (lines (split-string data "\n" nil)))
    (process-put process 'partial (car (last lines)))
    (dolist (line (butlast lines))
      (cond
       ((string-match (rx string-start "open " (group (= 64 xdigit)) string-end) line)
        ;; Dispatch outside the process filter so resuming a tab can run hooks.
        (run-at-time 0 nil #'codex-sidebar--open-notification (match-string 1 line)))
       ((equal line "denied") (message "Allow Codex Sidebar in System Settings → Notifications"))
       ((equal line "failed") (message "Codex could not deliver the macOS notification"))))))

(defun codex-sidebar--native-notification (executable title subtitle body sound target)
  "Send a single JSON record to EXECUTABLE over a private pipe."
  (unless (and (process-live-p codex-sidebar--notifier)
               (equal executable (car (process-command codex-sidebar--notifier))))
    (when (process-live-p codex-sidebar--notifier) (delete-process codex-sidebar--notifier))
    (setq codex-sidebar--notifier
          (make-process :name "codex-sidebar-notifier" :buffer nil :noquery t
                        :command (list executable "--listen")
                        :connection-type 'pipe :coding 'utf-8-unix
                        :filter #'codex-sidebar--notifier-filter
                        :sentinel (lambda (process _)
                                    (when (and (eq process codex-sidebar--notifier)
                                               (not (process-live-p process)))
                                      (message "Codex notification helper stopped"))))))
  (process-send-string
   codex-sidebar--notifier
   (concat (json-serialize (list :title title :subtitle subtitle :body body
                                 :sound (or sound "") :target (or target ""))) "\n")))

(defun codex-sidebar--desktop-notification (title subtitle body sound &optional target)
  (when (and (eq system-type 'darwin) (file-executable-p "/usr/bin/osascript"))
    (let* ((default-directory (expand-file-name "~/"))
           (app (and codex-sidebar-notification-app
                     (not (file-remote-p codex-sidebar-notification-app))
                     (expand-file-name codex-sidebar-notification-app)))
           (native (and app (expand-file-name "Contents/MacOS/CodexSidebarNotifier" app)))
           (sender (if (and app (file-directory-p app))
                       (list "/usr/bin/open" "-gnW" app "--args" "--notify")
                     (list "/usr/bin/osascript" "-e" codex-sidebar--notification-script "--"))))
      (if (and native (file-regular-p native) (file-executable-p native))
          (codex-sidebar--native-notification native title subtitle body sound target)
        ;; Support the older AppleScript bundle and installations without an app.
        (make-process
         :name "codex-sidebar-notify" :buffer nil :noquery t :connection-type 'pipe
         :command (append sender (list title subtitle body (or sound "")))
         :sentinel (lambda (process _event)
                     (when (and (eq (process-status process) 'exit)
                                (/= (process-exit-status process) 0))
                       (message "Codex could not deliver the macOS notification"))))))))

(defun codex-sidebar-notify (event buffer)
  "Notify about EVENT in BUFFER using its saved title when enabled."
  (let* ((id (buffer-local-value 'codex-sidebar-thread-id buffer))
         (index (cl-position buffer (codex-sidebar--chat-buffers)))
         (thread (and codex-sidebar-notification-details
                      (cl-find id (codex-sidebar--history (car-safe id))
                               :test #'equal :key #'codex-sidebar--thread-key)))
         (project (codex-sidebar--notification-line (codex-sidebar--notification-project thread) 38))
         (name (and (not (string-blank-p (or (codex-sidebar--get thread "name") "")))
                    (codex-sidebar--notification-line (codex-sidebar--title thread) 110)))
         (start (buffer-local-value 'codex-sidebar--turn-start buffer))
         (elapsed (and start (eq event 'completed) (floor (- (float-time) start))))
         (duration (when (and elapsed (>= elapsed 5))
                     (if (< elapsed 60) (format "%ds" elapsed)
                       (format "%dm %02ds" (/ elapsed 60) (% elapsed 60)))))
         (context (string-join (delq nil (list project (when index (format "Tab %d" (1+ index)))
                                                duration)) " · "))
         (title (concat "Codex · "
                        (pcase event
                          ('approval "Approval needed")
                          ('input "Question for you")
                          ('error "Turn failed")
                          ('completed "Ready for review"))))
         (body (or name (pcase event
                          ('approval "Review the requested action in Emacs.")
                          ('input "Codex needs your answer in Emacs.")
                          (_ "Return to the conversation in Emacs.")))))
    (setq codex-sidebar--last-notified buffer)
    (message "%s  %s%s" title context (if name (concat "  —  " name) ""))
    (codex-sidebar--desktop-notification title context body
                                         (alist-get event codex-sidebar-notification-sounds)
                                         (codex-sidebar--notification-key id))))

(defun codex-sidebar-last-notification ()
  "Jump to the last notifying tab even if its number has changed."
  (interactive)
  (let ((buffer codex-sidebar--last-notified)
        (switch-to-buffer-obey-display-actions nil))
    (unless (memq buffer (codex-sidebar--chat-buffers))
      (user-error "No notification from an open thread"))
    (if (bound-and-true-p codex-sidebar-terminal-mode)
        (switch-to-buffer buffer)
      (pop-to-buffer buffer '((display-buffer-use-some-window display-buffer-pop-up-window))))
    (codex-sidebar--remember-tab (selected-window))))

(defun codex-sidebar-preview-notification ()
  "Test a banner.  From a Codex tab, link the banner to that conversation."
  (interactive)
  (let* ((source (bound-and-true-p codex-sidebar--reader-source))
         (id (or codex-sidebar-thread-id
                 (and source (buffer-live-p source)
                      (buffer-local-value 'codex-sidebar-thread-id source)))))
    (codex-sidebar--desktop-notification
     "Codex Sidebar" "Notification preview"
     (if id "Click to return to this conversation in Emacs." "Thread alerts are enabled in Emacs.")
     (alist-get 'completed codex-sidebar-notification-sounds)
     (and id (codex-sidebar--notification-key id)))))

(defvar-local codex-sidebar--unseen-since nil
  "Time of the first background completion since the last visit.")
(defvar-local codex-sidebar--seen-revision nil
  "Server read-state revision already visited in this tab.")

(defun codex-sidebar--unread-time (thread)
  "Return the oldest known unread time for THREAD, or nil if read."
  (let* ((buffer (gethash (codex-sidebar--thread-key thread) codex-sidebar--terminals))
         (state (gethash "readState" thread))
         (position (codex-sidebar--get state "firstUnread"))
         (revision (codex-sidebar--get state "revision"))
         (local (and (buffer-live-p buffer)
                     (buffer-local-value 'codex-sidebar--unseen-since buffer))))
    (or local
        (when (and position
                   (not (and revision (buffer-live-p buffer)
                             (equal revision (buffer-local-value 'codex-sidebar--seen-revision buffer)))))
          ;; The list normally contains just a turn ID.  Prefer the turn's
          ;; completion time when present, otherwise use thread recency.
          (let* ((id (codex-sidebar--get position "turnId"))
                 (turn (and id (cl-find id (gethash "turns" thread) :test #'equal
                                        :key (lambda (item) (gethash "id" item))))))
            (or (codex-sidebar--get turn "completedAt") (codex-sidebar--recency thread)))))))

(defun codex-sidebar--mark-visited ()
  "Acknowledge only the revision displayed in this tab, locally in Emacs."
  (let* ((thread (cl-find codex-sidebar-thread-id
                          (codex-sidebar--history (car-safe codex-sidebar-thread-id))
                          :test #'equal :key #'codex-sidebar--thread-key))
         (state (codex-sidebar--get thread "readState")))
    (when (or codex-sidebar--unseen-since (codex-sidebar--get state "firstUnread"))
      (setq codex-sidebar--unseen-since nil
            codex-sidebar--seen-revision (codex-sidebar--get state "revision"))
      (codex-sidebar--schedule-render))))

(defun codex-sidebar-oldest-unread ()
  "Open the oldest unread local or connected SSH thread, skipping this tab."
  (interactive)
  (let (oldest since)
    (dolist (thread (codex-sidebar--all-threads))
      (let ((time (codex-sidebar--unread-time thread))
            (id (codex-sidebar--thread-key thread))
            (profile (gethash :remote thread)))
        (when (and time (not (equal id codex-sidebar-thread-id))
                   (or (null since) (< time since))
                   (or (codex-sidebar--live-buffer id)
                       (if profile (codex-sidebar--ssh-ready-p profile)
                         (when-let* ((root (codex-sidebar--thread-root thread)))
                           (and (not (file-remote-p root)) (file-directory-p root))))))
          (setq oldest thread since time))))
    (if oldest
        (let ((display-buffer-overriding-action
               (when (bound-and-true-p codex-sidebar-terminal-mode)
                 '((display-buffer-same-window)))))
          (codex-sidebar--open-thread oldest))
      (message "No other unread threads"))))

(defvar-local codex-sidebar--waiting-requests nil
  "Requests awaiting user action in this terminal, keyed by server request ID.")

(defvar-local codex-sidebar--queued-questions 0
  "Number of queued questions reported by Codex or its live terminal footer.")
(defvar-local codex-sidebar--pending-count 0
  "Number of outstanding requests at the last activity check.")

(defun codex-sidebar--observe-question (profile params)
  "Observe structured async questions that leave the turn working."
  (when-let* ((item (codex-sidebar--get params "item"))
              ((equal (gethash "type" item) "agentMessage"))
              (questions (gethash "questions" item))
              (raw (gethash "threadId" params))
              (buffer (codex-sidebar--live-buffer (codex-sidebar--key profile raw))))
    ;; The CLI queue supplies the total and reflects answers on the next poll.
    (with-current-buffer buffer
      (setq codex-sidebar--queued-questions
            (max codex-sidebar--queued-questions (length questions))))
    (codex-sidebar--observe-activity)
    (codex-sidebar--schedule-render)))

(defun codex-sidebar--observe-request (profile method request-id params)
  "Track questions and approvals in PARAMS, including nonblocking questions."
  (when-let* ((raw (or (codex-sidebar--get params "threadId")
                       (codex-sidebar--get params "conversationId")))
              (buffer (codex-sidebar--live-buffer (codex-sidebar--key profile raw)))
              (kind (pcase method
                      ((or "item/tool/requestUserInput" "mcpServer/elicitation/request") 'input)
                      ((or "item/commandExecution/requestApproval" "item/fileChange/requestApproval"
                           "item/permissions/requestApproval" "applyPatchApproval" "execCommandApproval")
                       'approval)
                      ("serverRequest/resolved" 'resolved))))
    (with-current-buffer buffer
      (if (eq kind 'resolved)
          (setq codex-sidebar--waiting-requests
                (assoc-delete-all (gethash "requestId" params) codex-sidebar--waiting-requests))
        (unless (assoc request-id codex-sidebar--waiting-requests)
          (push (cons request-id kind) codex-sidebar--waiting-requests))))
    (codex-sidebar--observe-activity)
    (codex-sidebar--schedule-render)))

(defun codex-sidebar--more-requests-p (state)
  "Record pending requests in this terminal and report an increase.
The status flag, request IDs and CLI queue can all describe the same prompt."
  (let ((count (if (memq state '(input approval))
                   (max 1 (if (eq state 'input) codex-sidebar--queued-questions 0)
                        (cl-count state codex-sidebar--waiting-requests :key #'cdr))
                 0)))
    (prog1 (> count codex-sidebar--pending-count)
      (setq codex-sidebar--pending-count count))))

(defun codex-sidebar--observe-activity ()
  "Track server transitions in live terminals, including polling updates."
  (unless (hash-table-empty-p codex-sidebar--terminals)
    (let ((states (make-hash-table :test #'equal)))
      (dolist (thread (codex-sidebar--all-threads))
        (when-let* ((id (codex-sidebar--thread-key thread))
                    (buffer (codex-sidebar--live-buffer id)))
          (let* ((before (gethash id codex-sidebar--activities))
                 (after (codex-sidebar--activity thread))
                 (more (with-current-buffer buffer (codex-sidebar--more-requests-p after)))
                 (event (cond ((memq after '(approval input error)) after)
                              ((and (eq before 'working) (memq after '(idle unread)))
                               'completed))))
            (when (and (eq after 'working) (memq before '(idle unread error)))
              (with-current-buffer buffer (setq codex-sidebar--turn-start (float-time))))
            (puthash id after states)
            (when (or more (and (not (eq before after))
                                (memq after '(approval input))))
              (setq codex-sidebar--collapsed (delq 'attention codex-sidebar--collapsed)))
            (when (and (eq event 'completed) (not (eq buffer (window-buffer (selected-window)))))
              (with-current-buffer buffer
                (unless codex-sidebar--unseen-since
                  (setq codex-sidebar--unseen-since (float-time)))))
            (when (and codex-sidebar-notify-function event (or more (not (eq before after)))
                       (or before (memq event '(input approval))))
              (condition-case err
                  (funcall codex-sidebar-notify-function event buffer)
                (error (message "Thread notification failed: %s" (error-message-string err))))))))
      (setq codex-sidebar--activities states))))

(defun codex-sidebar--update-thread (method params &optional profile)
  "Apply a metadata notification without opening or resuming a thread."
  (let* ((raw (codex-sidebar--get params "threadId"))
         (id (codex-sidebar--key profile raw))
         (thread (and raw (cl-find id (codex-sidebar--history profile)
                                   :test #'equal :key #'codex-sidebar--thread-key))))
    (when thread
      (pcase method
        ((or "turn/started" "turn/completed")
         (let ((status (make-hash-table :test #'equal))
               (result (codex-sidebar--get (gethash "turn" params) "status")))
           (when (equal result "interrupted") (remhash id codex-sidebar--activities))
           (when-let* ((buffer (codex-sidebar--live-buffer id)))
             (with-current-buffer buffer
               (setq codex-sidebar--waiting-requests nil
                     codex-sidebar--queued-questions 0)))
           (puthash "type" (cond ((equal method "turn/started") "active")
                                 ((equal result "failed") "systemError")
                                 (t "idle"))
                    status)
           (puthash "status" status thread)))
        ("thread/status/changed" (puthash "status" (gethash "status" params) thread))
        ("thread/readState/changed" (puthash "readState" (gethash "readState" params) thread))
        ("thread/settings/updated"
         (when-let* ((model (codex-sidebar--get (gethash "threadSettings" params) "model")))
           (puthash "model" model thread))))
      (codex-sidebar--observe-activity)
      (codex-sidebar--schedule-render))))

;;; Local account usage

(defun codex-sidebar--usage-label (window)
  "Describe WINDOW by its actual duration, independent of its position."
  (let ((minutes (gethash "windowDurationMins" window)))
    (cond ((not (and (integerp minutes) (> minutes 0))) "Usage")
          ((zerop (% minutes 1440)) (format "%dd" (/ minutes 1440)))
          ((zerop (% minutes 60)) (format "%dh" (/ minutes 60)))
          (t (format "%dm" minutes)))))

(defun codex-sidebar--usage-countdown (seconds)
  "Show up to two units of positive SECONDS until reset."
  (let* ((minutes (floor seconds 60))
         (hours (/ minutes 60))
         (days (/ hours 24)))
    (cond ((> days 0) (concat (format "%dd" days)
                              (unless (zerop (% hours 24)) (format " %dh" (% hours 24)))))
          ((> hours 0) (concat (format "%dh" hours)
                               (unless (zerop (% minutes 60)) (format " %dm" (% minutes 60)))))
          ((> minutes 0) (format "%dm" minutes))
          (t "<1m"))))

(defun codex-sidebar--usage-ideal (window now)
  "Return the percentage an even pace would have used by NOW, if known."
  (let ((reset (gethash "resetsAt" window))
        (minutes (gethash "windowDurationMins" window)))
    (when (and reset (integerp minutes) (> minutes 0)
               (<= (- reset now) (* 60 minutes)))
      (* 100.0 (- 1 (/ (- reset now) (* 60.0 minutes)))))))

(defun codex-sidebar--usage-gap (gap)
  "Describe the rounded percentage point GAP from an even pace."
  (cond ((> gap 0) (propertize (format "%dpp over" gap) 'face 'warning))
        ((< gap 0) (propertize (format "%dpp under" (- gap)) 'face 'success))
        (t "on pace")))

(defun codex-sidebar--midnight (now)
  "Return the next local midnight after NOW, including daylight saving changes."
  (pcase-let ((`(,_ ,_ ,_ ,day ,month ,year . ,_) (decode-time now)))
    (float-time (encode-time 0 0 0 (1+ day) month year))))

(defun codex-sidebar--today-share (window now)
  "Share of WINDOW's allowance available from NOW to midnight at an even pace."
  (let ((left (max 0 (- 100 (gethash "usedPercent" window))))
        (seconds (- (gethash "resetsAt" window) now)))
    (* left (min 1.0 (/ (- (codex-sidebar--midnight now) now) seconds)))))

(defun codex-sidebar--usage-today (window now left)
  "Compare today's target with the actual budget LEFT in WINDOW at NOW."
  (let ((midnight (codex-sidebar--midnight now))
        (reset (gethash "resetsAt" window)))
    (when (< midnight reset)
      (let* ((target (codex-sidebar--usage-ideal window midnight))
             (gap (- (gethash "usedPercent" window) target))
             (remaining (- reset now))
             (today (codex-sidebar--today-share window now)))
        (concat
         (format "  %.1f%% by midnight (%s)" target
                 (if (< (abs gap) 0.05) "on target"
                   (format "%.1f percentage points %s"
                           (abs gap) (if (> gap 0) "over" "under"))))
         "\nSpread the rest evenly  "
         (when (> remaining 86400)
           (format "%.1f%% per day, " (/ (* left 86400.0) remaining)))
         (format "%.1f%% more today" today))))))

(defun codex-sidebar--usage-details (window now ideal)
  "Explain local WINDOW usage, its IDEAL pace and today's target at NOW."
  (let* ((used (gethash "usedPercent" window))
         (left (max 0 (- 100 used)))
         (reset (gethash "resetsAt" window)))
    (concat
     (format "%s  %d%% used  %d%% left  %s"
             (codex-sidebar--usage-label window) used left
             (if reset (concat "Resets in " (codex-sidebar--usage-countdown (- reset now)))
               "Reset unknown"))
     (when ideal
       (concat (format "\nEven pace  %.1f%% now" ideal)
               (codex-sidebar--usage-today window now left))))))

(defun codex-sidebar--usage-summary (window goal countdown many compact budget)
  "Format WINDOW with optional GOAL and COUNTDOWN for the mode line.
MANY includes a duration label.  COMPACT shows today's BUDGET in the sidebar."
  (let* ((used (gethash "usedPercent" window))
         (space (if (or compact many) " " "  ")))
    (concat
     (when (or many (not countdown)) (concat (codex-sidebar--usage-label window) " "))
     (format "%d%%" used) (unless many " used")
     (when goal
       (concat (if (and many compact) (format "/%d%%" goal)
                 (concat space (format "%d%% ideal" goal)))
               space (or budget (codex-sidebar--usage-gap (- used goal)))))
     (when countdown
       (if many (concat " ↻" countdown)
         (concat space countdown (unless compact " left")))))))

(defun codex-sidebar--usage-text (windows now &optional compact width)
  "Show local usage against an even pace and count down to the next reset.
With two active WINDOWS, show pace for the longer window and mark the
earliest reset.  Omit expired data at NOW.  COMPACT fits the sidebar WIDTH."
  (let (active next paced)
    (dolist (window windows)
      (let ((reset (codex-sidebar--get window "resetsAt"))
            (used (codex-sidebar--get window "usedPercent")))
        (when (and (integerp used) (or (null reset) (and (integerp reset) (> reset now))))
          (push window active)
          (when (and reset (or (null next) (< reset (gethash "resetsAt" next))))
            (setq next window))
          (when (and (codex-sidebar--usage-ideal window now)
                     (or (null paced) (> (gethash "windowDurationMins" window)
                                         (gethash "windowDurationMins" paced))))
            (setq paced window)))))
    (when active
      (let* ((many (cdr active)) (space (if compact " " "  "))
             (budget
              (when (and compact paced)
                (let ((share (codex-sidebar--today-share paced now)))
                  (propertize
                   (if (<= (gethash "resetsAt" paced) (codex-sidebar--midnight now))
                       (format "%d%% left" share)
                     (format "+%s%% today" (string-remove-suffix ".0" (format "%.1f" share))))
                   'face 'mode-line-emphasis))))
             labels details)
        (dolist (window active)
          (let* ((ideal (codex-sidebar--usage-ideal window now))
                 (goal (and (eq window paced) (round ideal)))
                 (countdown (when (eq window next)
                              (codex-sidebar--usage-countdown (- (gethash "resetsAt" window) now)))))
            (push (codex-sidebar--usage-details window now ideal) details)
            (push (codex-sidebar--usage-summary window goal countdown many compact
                                               (and goal budget)) labels)))
        (let ((text (string-join labels space))
              (available (- (or width 40) 2)))
          (when (and budget (> (string-width text) available))
            (setq text (concat (format "%d%% " (gethash "usedPercent" paced)) budget))
            (when (> (string-width text) available) (setq text budget))
            (when-let* ((reset (and next (gethash "resetsAt" next)))
                        (unit (car (split-string (codex-sidebar--usage-countdown (- reset now))))))
              (when (<= (+ 1 (string-width text) (string-width unit)) available)
                (setq text (concat text " " unit)))))
          (propertize text
                      'help-echo (concat (if compact "Local Codex usage\n"
                                           "Local Codex usage (pp = percentage points)\n")
                                         (string-join details "\n\n"))))))))

(defun codex-sidebar--store-usage (process limits &optional partial)
  "Cache only the two local usage windows, merging sparse PARTIAL updates."
  (let* ((old (and partial (process-get process 'codex-usage)))
         (windows (list (or (codex-sidebar--get limits "primary") (car old))
                        (or (codex-sidebar--get limits "secondary") (cadr old))))
         (now (float-time))
         (due (+ now 300)))
    (dolist (window windows)
      (let ((reset (codex-sidebar--get window "resetsAt")))
        (when (and (integerp reset) (< now reset due)) (setq due reset))))
    (process-put process 'codex-usage windows)
    (process-put process 'codex-usage-due due)
    (force-mode-line-update t)))

(defun codex-sidebar--refresh-usage (&optional force)
  "Read local account limits at most every five minutes or on reset.
FORCE bypasses the cache.  Never connect or send a thread ID for this read."
  (let ((process codex-sidebar--process))
    (when (and codex-sidebar--ready (process-live-p process)
               (not (process-get process 'codex-remote))
               (not (process-get process 'codex-usage-pending))
               (or force (>= (float-time) (or (process-get process 'codex-usage-due) 0))))
      (let ((previous (process-get process 'codex-usage)))
        (process-put process 'codex-usage-pending t)
        (codex-sidebar--rpc-now
         "account/rateLimits/read" '((excludeResetCreditDetails . t))
         (lambda (response)
           (process-put process 'codex-usage-pending nil)
           ;; A live notification may have arrived since this request started.
           (when (eq previous (process-get process 'codex-usage))
             (let ((limits (or (codex-sidebar--get (gethash "rateLimitsByLimitId" response) "codex")
                               (gethash "rateLimits" response))))
               (codex-sidebar--store-usage
                process (when (member (codex-sidebar--get limits "limitId") '(nil "codex"))
                          limits)))))
         (lambda (_reason)
           ;; Quota reads are optional.  Do not disturb the thread browser.
           (process-put process 'codex-usage-pending nil)
           (process-put process 'codex-usage-due (+ (float-time) 60))
           (force-mode-line-update t))
         process)))))

(defun codex-sidebar--usage-mode-line ()
  "Render the cached local account usage without doing I/O."
  (let* ((process codex-sidebar--process)
         (live (and codex-sidebar--ready (process-live-p process)))
         (usage (and live (codex-sidebar--usage-text
                           (process-get process 'codex-usage) (float-time)
                           (derived-mode-p 'codex-sidebar-mode) (window-total-width)))))
    (concat " " (cond (usage
                       ;; Escaping literal percents otherwise leaves gaps in the tooltip.
                       (propertize (string-replace "%" "%%" usage)
                                   'help-echo (get-text-property 0 'help-echo usage)))
                      ((not live) "Usage offline")
                      ((process-get process 'codex-usage-pending) "Usage…")
                      (t "Usage unavailable"))
            " ")))

(defun codex-sidebar--terminal-usage (enable)
  "Add or remove the usage segment locally, retaining other mode-line items."
  (let ((segment '(:eval (codex-sidebar--usage-mode-line))))
    (if enable
        (unless (member segment mode-line-misc-info)
          (setq-local mode-line-misc-info (cons segment mode-line-misc-info)))
      (when (member segment mode-line-misc-info)
        (setq-local mode-line-misc-info (remove segment mode-line-misc-info))
        (when (equal mode-line-misc-info (default-value 'mode-line-misc-info))
          (kill-local-variable 'mode-line-misc-info))))))

(defun codex-sidebar--poll ()
  "Refresh visible history and hosts with open terminals being monitored."
  (when (> codex-sidebar-refresh-interval 0)
    (codex-sidebar--poll-questions))
  (when (and (not (active-minibuffer-window)) (> codex-sidebar-refresh-interval 0))
    (let ((visible (and (get-buffer "*Codex*") (get-buffer-window "*Codex*" 'visible)))
          (watched (mapcar (lambda (buf) (car-safe (buffer-local-value 'codex-sidebar-thread-id buf)))
                           (codex-sidebar--chat-buffers))))
      (when (or visible watched (bound-and-true-p codex-sidebar-terminal-mode))
        (codex-sidebar--refresh-usage))
      (dolist (profile codex-sidebar-remotes)
        (let ((state (codex-sidebar--ssh-state profile)))
          (when (and (not (codex-sidebar--ssh-refreshing state))
                     (or (member profile watched)
                         (and visible (not (memq 'remote codex-sidebar--collapsed))
                              (codex-sidebar--ssh-expanded state))))
            (codex-sidebar--ssh-refresh profile))))
      (when (and (or visible (memq nil watched)) codex-sidebar--ready
                 (not codex-sidebar--refreshing)
                 (>= (- (float-time) codex-sidebar--last-refresh)
                     (1- codex-sidebar-refresh-interval)))
        (codex-sidebar-refresh)))))

(defun codex-sidebar--stop-poll ()
  ;; A closed sidebar must not silence requests in running terminals.
  (unless (codex-sidebar--chat-buffers)
    (when (timerp codex-sidebar--poll-timer)
      (cancel-timer codex-sidebar--poll-timer))
    (setq codex-sidebar--poll-timer nil)))

(defun codex-sidebar--start-poll ()
  (when (and (> codex-sidebar-refresh-interval 0) (not (timerp codex-sidebar--poll-timer)))
    (setq codex-sidebar--poll-timer
          (run-at-time codex-sidebar-refresh-interval codex-sidebar-refresh-interval
                       #'codex-sidebar--poll)))
  (when (derived-mode-p 'codex-sidebar-mode)
    (add-hook 'kill-buffer-hook #'codex-sidebar--stop-poll nil t)))

(defun codex-sidebar-refresh (&optional on-ready)
  "Refresh saved threads, then call ON-READY on success.
Keep the current view on error."
  (interactive)
  (when (called-interactively-p 'interactive)
    (codex-sidebar--refresh-usage t)
    (dolist (profile codex-sidebar-remotes) (codex-sidebar--ssh-refresh profile))
    (when codex-sidebar--ready (codex-sidebar--fetch-projects)))
  (setq codex-sidebar--refreshing t codex-sidebar--status "Loading history…"
        codex-sidebar--last-refresh (float-time))
  (let ((generation (cl-incf codex-sidebar--generation)))
    (codex-sidebar--fetch-page generation nil nil on-ready)))

(defun codex-sidebar--ssh-refresh (profile)
  "Fetch the latest history for a connected PROFILE."
  (when (codex-sidebar--ssh-ready-p profile)
    (let ((state (codex-sidebar--ssh-state profile)))
      (setf (codex-sidebar--ssh-refreshing state) t)
      (codex-sidebar--fetch-page (cl-incf (codex-sidebar--ssh-generation state))
                                nil nil nil profile))))

(defun codex-sidebar--refresh-for (profile)
  (if profile (codex-sidebar--ssh-refresh profile) (codex-sidebar-refresh)))

(defun codex-sidebar--merge-drafts (profile threads)
  "Keep unindexed live terminals belonging to PROFILE ahead of THREADS."
  (let (live)
    (setq codex-sidebar--drafts
          (cl-remove-if
           (lambda (draft)
             (when (equal profile (gethash :remote draft))
               (let ((id (gethash "id" draft)))
                 (if (or (cl-find id threads :key (lambda (th) (gethash "id" th)) :test #'equal)
                         (not (or (codex-sidebar--live-buffer (codex-sidebar--thread-key draft))
                                  (and (string-prefix-p "pending:" id)
                                       (member (codex-sidebar--key profile (codex-sidebar--thread-root draft))
                                               codex-sidebar--starting)))))
                     t
                   (push draft live)
                   nil))))
           codex-sidebar--drafts))
    (nconc (nreverse live) threads)))

(defun codex-sidebar--fetch-page (generation cursor accumulated &optional on-ready profile)
  (let* ((state (and profile (codex-sidebar--ssh-state profile)))
         (current (lambda () (= generation (if state (codex-sidebar--ssh-generation state)
                                             codex-sidebar--generation)))))
    (codex-sidebar--request-for
     profile "thread/list"
     `((limit . ,(min 100 (max 1 (- codex-sidebar-history-limit (length accumulated)))))
       (sortKey . "updated_at") (cursor . ,cursor)
       (modelProviders . [])
       ,@(unless profile
           '((sourceKinds . ["cli" "vscode" "appServer" "unknown"]) (useStateDbOnly . t))))
     (lambda (result)
       (when (funcall current)
         (let* ((states (gethash "readStates" result))
                (data (gethash "data" result))
                (threads (append accumulated data))
                (next (gethash "nextCursor" result)))
           (dolist (thread data)
             (when profile (puthash :remote profile thread))
             (when states (puthash "readState" (gethash (gethash "id" thread) states) thread)))
           (if (and next (< (length threads) codex-sidebar-history-limit))
               (codex-sidebar--fetch-page generation next threads on-ready profile)
             (codex-sidebar--set-history profile (codex-sidebar--merge-drafts profile threads))
             (if state
                 (setf (codex-sidebar--ssh-refreshing state) nil
                       (codex-sidebar--ssh-status state)
                       (format "Online · %d%s" (length threads) (if next "+" "")))
               (setq codex-sidebar--refreshing nil
                     codex-sidebar--status
                     (format "%d threads%s" (length threads) (if next " (history limit reached)" ""))))
             (codex-sidebar--observe-activity)
             (codex-sidebar--schedule-render)
             (when on-ready (funcall on-ready))))))
     (lambda (reason)
       (when (funcall current)
         (if state (codex-sidebar--ssh-error profile reason) (codex-sidebar--error reason)))))))

(defun codex-sidebar--schedule-render ()
  "Apply history updates after navigation has been idle for a moment."
  (when (and (get-buffer "*Codex*") (not (timerp codex-sidebar--render-timer)))
    (setq codex-sidebar--render-timer
          (run-with-idle-timer .3 nil
           (lambda ()
             (setq codex-sidebar--render-timer nil)
             (codex-sidebar--render))))))

(defun codex-sidebar--schedule-refresh (&optional profile)
  (let ((state (and profile (codex-sidebar--ssh-state profile))))
    (unless (timerp (if state (codex-sidebar--ssh-refresh-timer state) codex-sidebar--refresh-timer))
      (let ((timer (run-with-idle-timer
                    .3 nil
                    (lambda ()
                      (if state
                          (progn (setf (codex-sidebar--ssh-refresh-timer state) nil)
                                 (codex-sidebar--ssh-refresh profile))
                        (setq codex-sidebar--refresh-timer nil)
                        (when (and (get-buffer "*Codex*") (not codex-sidebar--refreshing))
                          (codex-sidebar-refresh)))))))
        (if state (setf (codex-sidebar--ssh-refresh-timer state) timer)
          (setq codex-sidebar--refresh-timer timer))))))

(defun codex-sidebar--focus-refresh (_frame)
  (when (and (derived-mode-p 'codex-sidebar-mode) (not codex-sidebar--refreshing)
             (> (- (float-time) codex-sidebar--last-refresh) 2))
    (codex-sidebar--schedule-refresh)))

(defun codex-sidebar--thread-root (thread)
  (when-let* ((cwd (codex-sidebar--get thread "cwd")))
    (if (gethash :remote thread) cwd
      (condition-case nil (codex-sidebar--directory cwd) (error cwd)))))

(defun codex-sidebar--base-title (thread)
  "Return the unadorned title of THREAD, falling back to its preview."
  (let* ((name (codex-sidebar--get thread "name"))
         (title (if (string-blank-p (or name "")) (codex-sidebar--get thread "preview") name)))
    (if (and (stringp title) (not (string-empty-p (string-trim title))))
        (replace-regexp-in-string "[\n\r\t ]+" " " (string-trim title))
      "New thread")))

(defun codex-sidebar--label-duplicates (threads)
  "Disambiguate identical titles in one host's THREADS without saving edits.
Codex can omit forkedFromId from thread/list.  Number by creation, never
recency, and put the number first so it survives narrow tabs."
  (let ((groups (make-hash-table :test #'equal)))
    (dolist (thread threads)
      (remhash :title-prefix thread)
      (push thread (gethash (codex-sidebar--base-title thread) groups)))
    (maphash
     (lambda (_title group)
       (when (cdr group)
         (setq group
               (sort group (lambda (a b)
                             (let ((x (or (gethash "createdAt" a) 0))
                                   (y (or (gethash "createdAt" b) 0)))
                               (if (= x y) (string< (gethash "id" a) (gethash "id" b))
                                 (< x y))))))
         (cl-loop for thread in (cdr group) for n from 2
                  do (puthash :title-prefix (format "#%d  " n) thread))))
     groups)))

(defun codex-sidebar--title (thread)
  "Return the display title of THREAD, including any disambiguating prefix."
  (concat (codex-sidebar--get thread :title-prefix) (codex-sidebar--base-title thread)))

(defun codex-sidebar--live-buffer (id)
  (let ((buffer (gethash id codex-sidebar--terminals)))
    (and (buffer-live-p buffer) (process-live-p (get-buffer-process buffer)) buffer)))

(defun codex-sidebar--row (text entry &optional face)
  (let ((start (point)))
    (insert text "\n")
    (when face (add-face-text-property start (point) face t))
    (add-text-properties
     start (point) (list 'codex-sidebar-entry entry 'mouse-face 'highlight
                         'help-echo (or (plist-get entry :help) (plist-get entry :root) text)))))

(defun codex-sidebar--activity (thread)
  "Return the same activity for badges, priority sorting and notifications."
  (let* ((buffer (codex-sidebar--live-buffer (codex-sidebar--thread-key thread)))
         (status (gethash "status" thread))
         (flags (codex-sidebar--get status "activeFlags")))
    (or (and buffer (cdar (buffer-local-value 'codex-sidebar--waiting-requests buffer)))
        (and buffer (> (buffer-local-value 'codex-sidebar--queued-questions buffer) 0) 'input)
        (pcase (codex-sidebar--get status "type")
          ("active" (cond ((member "waitingOnApproval" flags) 'approval)
                          ((member "waitingOnUserInput" flags) 'input)
                          (t 'working)))
          ("systemError" 'error)
          (_ (if (codex-sidebar--unread-time thread) 'unread 'idle))))))

(defun codex-sidebar--priority (thread)
  (if (eq codex-sidebar--sort 'recent) 0
    (pcase (codex-sidebar--activity thread)
      ((or 'approval 'input 'error) 0)
      ('unread 1) ('working 2) (_ 3))))

(defun codex-sidebar--recency (thread)
  (or (gethash "recencyAt" thread) (gethash "updatedAt" thread)
      (gethash "createdAt" thread) 0))

(defun codex-sidebar--sorted-threads (&optional profile)
  "Sort a copy so the thread picker and server pagination keep their order."
  (cl-stable-sort (copy-sequence (codex-sidebar--history profile))
                  (lambda (a b)
                    (let ((x (codex-sidebar--priority a)) (y (codex-sidebar--priority b)))
                      (if (= x y) (> (codex-sidebar--recency a) (codex-sidebar--recency b))
                        (< x y))))))

(defun codex-sidebar--pinned-p (thread)
  (equal "Pinned" (codex-sidebar--get (gethash "section" thread) "name")))

(defun codex-sidebar--time-label (thread)
  (let* ((time (codex-sidebar--recency thread))
         (age (max 0 (floor (- (float-time) time)))))
    (cond ((zerop time) "")
          ((< age 60) "now")
          ((< age 3600) (format "%dm" (/ age 60)))
          ((< age 86400) (format "%dh" (/ age 3600)))
          ((< age 604800) (format "%dd" (/ age 86400)))
          (t (format-time-string "%b %e" (seconds-to-time time))))))

(defun codex-sidebar--columns (left right)
  "Keep status visible even when the thread title is long."
  (let* ((window (get-buffer-window (current-buffer) t))
         (width (1- (if window (window-body-width window) codex-sidebar-width)))
         (space (max 1 (- width (string-width right) 1)))
         (name (truncate-string-to-width left space nil nil "…")))
    (concat name (make-string (max 1 (- width (string-width name) (string-width right))) ?\s)
            right)))

(defun codex-sidebar--thread-row (thread group)
  (let* ((id (codex-sidebar--thread-key thread))
         (root (codex-sidebar--thread-root thread))
         (model (gethash "model" thread))
         (title (codex-sidebar--title thread))
         (state (codex-sidebar--activity thread))
         (live (codex-sidebar--live-buffer id))
         (face (pcase state
                 ((or 'approval 'input) 'codex-sidebar-attention-face) ('error 'error)
                 ('working 'codex-sidebar-live-face) ('unread 'font-lock-keyword-face)
                 (_ (if live 'font-lock-function-name-face 'shadow))))
         (icon (pcase state
                 ('input "?") ((or 'approval 'error) "!") ('working "●") ('unread "◆")
                 (_ (if live "○" "·"))))
         (badge (pcase state
                  ('approval "Approval") ('input "Needs input") ('error "Error")
                  ('working (or model "Working")) (_ (codex-sidebar--time-label thread)))))
    (codex-sidebar--row
     (codex-sidebar--columns
      (concat (if (symbolp group) "  " "    ") (propertize icon 'face face) " "
              (when (and (eq group 'attention) (gethash :remote thread))
                (concat (car (gethash :remote thread)) " / "))
              (if (and (gethash :remote thread) (codex-sidebar--pinned-p thread)) "★ " "")
              (if (memq state '(input approval unread)) (propertize title 'face 'bold) title))
      (propertize badge 'face face))
     (list :kind 'thread :group group :id id :thread thread :root root :remote (gethash :remote thread)
           :help (string-join (delq nil (list title root model (symbol-name state)
                                              (and live "Terminal open"))) "\n")))))

(defun codex-sidebar--project-for (thread projects)
  "Prefer assigned project ID, then the most specific containing root."
  (let ((id (gethash "projectId" thread)) (cwd (codex-sidebar--thread-root thread))
        best (size 0))
    (or (and id (cl-find id projects :key (lambda (p) (plist-get p :id)) :test #'equal))
        (when cwd
          (dolist (project projects)
            (dolist (path (or (plist-get project :roots) (list (plist-get project :root))))
              (when (and (> (length path) size) (string-prefix-p path cwd))
                (setq best project size (length path)))))
          best))))

(defun codex-sidebar--all-projects (&optional sidebar)
  "Keep app order.  Offer additional local folders in the picker."
  (let* ((catalog codex-sidebar--catalog)
         (projects (copy-sequence catalog))
         (seen (make-hash-table :test #'equal))
         (folders (unless (and sidebar catalog)
                    (append (mapcar #'codex-sidebar--thread-root codex-sidebar--threads)
                            (unless sidebar
                              (append (bound-and-true-p projectile-known-projects)
                                      (project-known-project-roots)))))))
    (dolist (p projects)
      (dolist (root (plist-get p :roots)) (puthash root t seen)))
    (dolist (p codex-sidebar--projects)
      (let ((root (plist-get p :root)))
        (when (and (or (null catalog) (plist-get p :chosen))
                   (not (gethash root seen)) (not (file-remote-p root)) (file-directory-p root))
          (puthash root t seen)
          (setq projects (nconc projects (list p))))))
    (dolist (dir (delete-dups folders))
      (when (and (stringp dir) (not (file-remote-p dir)) (file-directory-p dir))
        (let ((root (codex-sidebar--directory dir)))
          (unless (gethash root seen)
            (puthash root t seen)
            (setq projects (nconc projects (list (codex-sidebar--local-project root))))))))
    projects))

(defun codex-sidebar--entry () (get-text-property (line-beginning-position) 'codex-sidebar-entry))
(defun codex-sidebar--entry-key (entry)
  (list (plist-get entry :kind) (plist-get entry :group)
        (or (plist-get entry :id) (plist-get entry :root))))

(defun codex-sidebar--section (id title count)
  (let ((open (not (memq id codex-sidebar--collapsed))))
    (codex-sidebar--row
     (codex-sidebar--columns (concat (if open "▾ " "▸ ") title)
                             (propertize (number-to-string count) 'face 'shadow))
     (list :kind 'section :id id :help "Click or press TAB to fold or expand")
     (if (eq id 'attention) 'codex-sidebar-attention-face 'bold))
    open))

(defun codex-sidebar--project-rows (project threads)
  (let* ((root (plist-get project :root))
         (expanded (member root codex-sidebar--expanded)))
    (codex-sidebar--row
     (codex-sidebar--columns
      (concat (if expanded "  ▾ " "  ▸ ") (plist-get project :name))
      (propertize (number-to-string (length threads)) 'face 'shadow))
     (list :kind 'project :root root :project project :group 'projects
           :help (string-join (or (plist-get project :roots) (list root)) "\n"))
     'codex-sidebar-project-face)
    (when expanded
      (codex-sidebar--row "    + New thread" (list :kind 'new :root root :project project :group root)
                          'font-lock-function-name-face)
      (let* ((full (member root codex-sidebar--full-projects))
             (extra (- (length threads) codex-sidebar-project-chat-count)))
        (dolist (thread (if full threads (seq-take threads codex-sidebar-project-chat-count)))
          (codex-sidebar--thread-row thread root))
        (when (> extra 0)
          (codex-sidebar--row (if full "    Show less" (format "    Show %d more…" extra))
                              (list :kind 'more :root root :group root) 'shadow))))))

(defun codex-sidebar--remote-rows (profile)
  (let* ((state (codex-sidebar--ssh-state profile))
         (expanded (codex-sidebar--ssh-expanded state))
         (status (codex-sidebar--ssh-status state))
         (threads (codex-sidebar--sorted-threads profile)))
    (codex-sidebar--row
     (codex-sidebar--columns (concat (if expanded "  ▾ " "  ▸ ") (car profile))
                             (propertize (truncate-string-to-width status 17 nil nil "…") 'face 'shadow))
     (list :kind 'remote :id profile :remote profile :group 'remote
           :help (concat status "\nEnter to connect or fold, x to disconnect metadata"))
     'codex-sidebar-project-face)
    (when expanded
      (when (codex-sidebar--ssh-ready-p profile)
        (codex-sidebar--row "    + New thread" (list :kind 'new :remote profile :group profile)
                            'font-lock-function-name-face))
      (dolist (thread (append (seq-filter #'codex-sidebar--pinned-p threads)
                              (seq-remove #'codex-sidebar--pinned-p threads)))
        (codex-sidebar--thread-row thread profile)))))

(defun codex-sidebar-disconnect ()
  "Disconnect the selected SSH browser, leaving interactive terminals alone."
  (interactive)
  (let* ((profile (plist-get (codex-sidebar--entry) :remote))
         (state (and profile (codex-sidebar--ssh-state profile)))
         (process (and state (codex-sidebar--ssh-process state))))
    (unless (process-live-p process) (user-error "Choose a connected remote"))
    (codex-sidebar--goto-row 'remote :id profile)
    (setf (codex-sidebar--ssh-expanded state) nil)
    (delete-process process)
    (codex-sidebar--render)))

(defvar-local codex-sidebar--attention-end nil)
(defvar-local codex-sidebar--attention-header nil)
;; Preserve the clickable keymap when Emacs formats this trusted string.
(put 'codex-sidebar--attention-header 'risky-local-variable t)

(defun codex-sidebar-show-waiting ()
  "Reveal the first row awaiting input in the sidebar."
  (interactive)
  (unless (and (derived-mode-p 'codex-sidebar-mode) codex-sidebar--attention-end)
    (user-error "No waiting threads in this buffer"))
  (when (memq 'attention codex-sidebar--collapsed)
    (setq codex-sidebar--collapsed (delq 'attention codex-sidebar--collapsed))
    (codex-sidebar--render))
  (when (codex-sidebar--goto-row 'thread :group 'attention)
    (set-window-start nil (point-min))))

(defvar codex-sidebar--attention-map
  (define-keymap
   "<header-line> <mouse-1>"
   (lambda (event)
     (interactive "e")
     (select-window (posn-window (event-start event)))
     (codex-sidebar-show-waiting))))

(defun codex-sidebar--update-attention-header (&optional _window _start)
  "Keep a link to pending requests visible when scrolled past them."
  (when (memq header-line-format '(nil codex-sidebar--attention-header))
    (setq-local header-line-format
                (and codex-sidebar--attention-end
                     (seq-some (lambda (win) (>= (window-start win) codex-sidebar--attention-end))
                               (get-buffer-window-list (current-buffer) nil t))
                     'codex-sidebar--attention-header))))

(defun codex-sidebar--contents (projects)
  (let* ((threads (codex-sidebar--sorted-threads))
         (pinned (seq-filter #'codex-sidebar--pinned-p threads))
         (recent (seq-remove #'codex-sidebar--pinned-p threads))
         (all (codex-sidebar--all-threads))
         (working (cl-count 'working all :key #'codex-sidebar--activity))
         (waiting (seq-filter (lambda (th) (memq (codex-sidebar--activity th) '(approval input))) all))
         (groups (make-hash-table :test #'equal)))
    (dolist (thread threads)
      (when-let* ((p (codex-sidebar--project-for thread projects)))
        (push thread (gethash (plist-get p :root) groups))))
    (insert (codex-sidebar--columns
             (propertize codex-sidebar--status 'face 'bold)
             (concat (propertize (format "%d working  " working) 'face 'shadow)
                     (propertize (format "%d waiting" (length waiting))
                                 'face (if waiting 'codex-sidebar-attention-face 'shadow))))
            "\n")
    (codex-sidebar--row
     (codex-sidebar--columns "+ New thread" (propertize "n" 'face 'shadow)) '(:kind compose))
    (codex-sidebar--row
     (codex-sidebar--columns "  Search threads" (propertize "/" 'face 'shadow)) '(:kind search))
    (codex-sidebar--row
     (codex-sidebar--columns (concat "  Sort by " (if (eq codex-sidebar--sort 'priority) "priority" "recency"))
                             (propertize "s" 'face 'shadow))
     '(:kind sort))
    (if waiting
        (progn
          (insert "\n")
          (when (codex-sidebar--section 'attention "Needs your input" (length waiting))
            (dolist (thread waiting) (codex-sidebar--thread-row thread 'attention)))
          (setq codex-sidebar--attention-end (point)
                codex-sidebar--attention-header
                (propertize (format " ↑ Needs your input (%d) " (length waiting))
                            'face 'codex-sidebar-attention-face 'mouse-face 'highlight
                            'local-map codex-sidebar--attention-map
                            'help-echo "Show waiting threads"))
          (add-hook 'window-scroll-functions #'codex-sidebar--update-attention-header nil t))
      (setq codex-sidebar--attention-end nil codex-sidebar--attention-header nil)
      (remove-hook 'window-scroll-functions #'codex-sidebar--update-attention-header t))
    (when pinned
      (insert "\n")
      (when (codex-sidebar--section 'pinned "Pinned" (length pinned))
        (dolist (thread pinned) (codex-sidebar--thread-row thread 'pinned))))
    (insert "\n")
    (when (codex-sidebar--section 'recents "Recents" (length recent))
      (let* ((shown (if codex-sidebar--all-recents recent
                      (seq-take recent codex-sidebar-recent-count)))
             (reveal (and codex-sidebar--reveal-id
                          (cl-find codex-sidebar--reveal-id recent :test #'equal
                                   :key (lambda (th) (gethash "id" th))))))
        (when (and reveal (not (memq reveal shown))) (push reveal shown))
        (dolist (thread shown) (codex-sidebar--thread-row thread 'recents))
        (when (and (> (length recent) codex-sidebar-recent-count)
                   (or codex-sidebar--all-recents (< (length shown) (length recent))))
          (codex-sidebar--row
           (if codex-sidebar--all-recents "  Show less"
             (format "  Show %d more…" (- (length recent) (length shown))))
           '(:kind more :group recents) 'shadow))))
    (insert "\n")
    (when (codex-sidebar--section 'projects "Projects" (length projects))
      (codex-sidebar--row (codex-sidebar--columns "  + Open project…" (propertize "P" 'face 'shadow))
                          '(:kind picker :group projects) 'font-lock-function-name-face)
      (dolist (p projects)
        (codex-sidebar--project-rows p (nreverse (gethash (plist-get p :root) groups)))))
    (when codex-sidebar-remotes
      (insert "\n")
      (when (codex-sidebar--section 'remote "Remote" (length codex-sidebar-remotes))
        (mapc #'codex-sidebar--remote-rows codex-sidebar-remotes)))
    (insert "\n" (propertize "  TAB fold  C-c C-s return  F fork\n" 'face 'shadow))
    (insert (propertize "  p pin  e edit  d archive  u undo  " 'face 'shadow))
    (insert-text-button "? help" 'follow-link t 'action (lambda (_) (codex-sidebar-help)))
    (insert "\n")))

(defun codex-sidebar--save-view (&optional window)
  "Remember the selected entry and its screen row in WINDOW or this buffer."
  (save-excursion
    (when window (goto-char (window-point window)))
    (let ((line (line-number-at-pos)) (entry (codex-sidebar--entry)))
      (list window (and entry (codex-sidebar--entry-key entry)) line (current-column)
            (and window (- (line-number-at-pos (window-start window)) line))
            (and window (window-vscroll window t))))))

(defun codex-sidebar--restore-view (view)
  "Restore VIEW after replacing the sidebar text, even in a background window."
  (pcase-let ((`(,window ,key ,line ,column ,offset ,pixels) view))
    (goto-char (point-min))
    (forward-line (1- line))
    ;; Most refreshes only change badges.  Search only when the row moved.
    ;; Keys include the group to distinguish Recents from project copies.
    (when (and key (not (equal key (codex-sidebar--entry-key (codex-sidebar--entry)))))
      (let ((fallback (point)))
        (goto-char (point-min))
        (while (and (not (eobp))
                    (not (equal key (codex-sidebar--entry-key (codex-sidebar--entry)))))
          (forward-line 1))
        (when (eobp) (goto-char fallback))))
    (move-to-column column)
    (when window
      (set-window-point window (point))
      (forward-line offset)
      (set-window-start window (line-beginning-position) t)
      (when (> pixels 0) (set-window-vscroll window pixels t)))))

(defun codex-sidebar--render ()
  (when-let* ((buffer (get-buffer "*Codex*")))
    (with-current-buffer buffer
      (let* ((inhibit-read-only t)
             (codex-sidebar--directory-cache (make-hash-table :test #'equal))
             (projects (codex-sidebar--all-projects t))
             (view (codex-sidebar--save-view))
             (windows (mapcar #'codex-sidebar--save-view
                              (get-buffer-window-list buffer nil t))))
        (erase-buffer)
        (codex-sidebar--contents projects)
        ;; Erasing resets every window's point marker.  Buffer point alone
        ;; cannot represent a sidebar scrolled while another pane has focus.
        (mapc #'codex-sidebar--restore-view windows)
        (codex-sidebar--restore-view view)
        (codex-sidebar--update-attention-header)))))

(defun codex-sidebar--show ()
  (let ((buffer (get-buffer-create "*Codex*"))
        (origin (selected-window)))
    (with-current-buffer buffer (unless (derived-mode-p 'codex-sidebar-mode) (codex-sidebar-mode)))
    (select-window
     (display-buffer-in-side-window buffer `((side . left) (slot . 0) (window-width . ,codex-sidebar-width))))
    (unless (eq origin (selected-window))
      (set-window-parameter nil 'codex-sidebar-origin origin))
    (set-window-dedicated-p (selected-window) t)
    (codex-sidebar--render)))

(defun codex-sidebar-return-to-panel ()
  "Move back to the originating panel, leaving the sidebar open."
  (interactive)
  (let ((window (window-parameter nil 'codex-sidebar-origin)))
    (unless (and (window-live-p window)
                 (eq (window-frame window) (selected-frame))
                 (not (eq window (selected-window))))
      (setq window (get-mru-window nil nil t)))
    (unless (window-live-p window) (user-error "No other panel in this frame"))
    (select-window window)))

(defun codex-sidebar--goto-row (kind key value)
  "Select the first KIND row with KEY equal to VALUE, returning its position."
  (let ((pos (save-excursion
               (goto-char (point-min))
               (catch 'found
                 (while (not (eobp))
                   (let ((entry (codex-sidebar--entry)))
                     (when (and (eq kind (plist-get entry :kind))
                                (equal value (plist-get entry key)))
                       (throw 'found (point))))
                   (forward-line 1))))))
    (when pos (goto-char pos))))

(defun codex-sidebar--move-by-entry (count &optional kind)
  "Move COUNT selectable rows forward, optionally limited to KIND."
  (let ((step (if (< count 0) -1 1))
        (left (abs count))
        (target (point)))
    (while (and (> left 0) (= (forward-line step) 0))
      (when-let* ((entry (codex-sidebar--entry))
                  ((or (not kind) (eq kind (plist-get entry :kind)))))
        (setq target (point))
        (cl-decf left)))
    (goto-char target)))

(defun codex-sidebar-next-entry (count)
  "Move COUNT selectable rows forward, skipping separators and help."
  (interactive "p")
  (codex-sidebar--move-by-entry count))

(defun codex-sidebar-previous-entry (count)
  "Move COUNT actionable rows backward."
  (interactive "p")
  (codex-sidebar-next-entry (- count)))

(defun codex-sidebar-first-entry ()
  "Jump to the first selectable row."
  (interactive)
  (goto-char (point-min))
  (codex-sidebar-next-entry 1))

(defun codex-sidebar-last-entry ()
  "Jump to the last selectable row."
  (interactive)
  (goto-char (point-max))
  (codex-sidebar-previous-entry 1))

(defun codex-sidebar-next-section (count)
  "Jump COUNT section headings forward without opening folded groups."
  (interactive "p")
  (codex-sidebar--move-by-entry count 'section))

(defun codex-sidebar-previous-section (count)
  "Jump COUNT section headings backward."
  (interactive "p")
  (codex-sidebar-next-section (- count)))

(defun codex-sidebar--scroll-list (lines &optional move)
  "Scroll the single-line sidebar by LINES, moving point with it for MOVE.
Wheel events can arrive before redisplay.  Use the explicit window start
for each step, keeping the cursor on a visible action whenever possible."
  (let* ((height (max 1 (window-body-height)))
         (limit (save-excursion (goto-char (point-max)) (forward-line (- height)) (point)))
         (start (save-excursion (goto-char (window-start)) (forward-line lines)
                                (min (point) limit))))
    (when move
      (forward-line lines)
      ;; A preceding gg or G might not have been redisplayed yet.
      (setq start (min limit (line-beginning-position)
                       (max start (line-beginning-position (- 2 height))))))
    (let ((end (save-excursion (goto-char start) (line-beginning-position height))))
      (cond ((< (point) start) (goto-char start))
            ((> (line-beginning-position) end) (goto-char end)))
      (unless (codex-sidebar--entry)
        (let ((step (if (or (= (point) start) (and (< (point) end) (> lines 0))) 1 -1))
              (from (point)))
          (codex-sidebar-next-entry step)
          (unless (and (<= start (point) end) (codex-sidebar--entry))
            (goto-char from)
            (codex-sidebar-next-entry (- step))
            (unless (<= start (point) end) (goto-char from))))))
    (set-window-start nil start t)))

(defun codex-sidebar-list-scroll-down (&optional count)
  "Scroll down COUNT rows, stopping at the end of the list."
  (interactive "p")
  (codex-sidebar--scroll-list (or count (window-body-height))))

(defun codex-sidebar-list-scroll-up (&optional count)
  "Scroll up COUNT rows, stopping at the top of the list."
  (interactive "p")
  (codex-sidebar--scroll-list (- (or count (window-body-height)))))

(defun codex-sidebar-list-page-down (count)
  "Move COUNT pages down with a two-row overlap."
  (interactive "p")
  (codex-sidebar--scroll-list (* count (max 1 (- (window-body-height) 2))) t))

(defun codex-sidebar-list-page-up (count)
  "Move COUNT pages up."
  (interactive "p")
  (codex-sidebar-list-page-down (- count)))

(defun codex-sidebar-list-half-down (count)
  "Move COUNT half pages down."
  (interactive "p")
  (codex-sidebar--scroll-list (* count (max 1 (/ (window-body-height) 2))) t))

(defun codex-sidebar-list-half-up (count)
  "Move COUNT half pages up."
  (interactive "p")
  (codex-sidebar-list-half-down (- count)))

(defun codex-sidebar-parent ()
  "Fold this group or move to the parent of the current row."
  (interactive)
  (let* ((entry (codex-sidebar--entry))
         (group (plist-get entry :group)))
    (cond
     ((and (eq (plist-get entry :kind) 'section)
           (not (memq (plist-get entry :id) codex-sidebar--collapsed)))
      (codex-sidebar-toggle-project))
     ((and (eq (plist-get entry :kind) 'project)
           (member (plist-get entry :root) codex-sidebar--expanded))
      (codex-sidebar-toggle-project))
     ((and (eq (plist-get entry :kind) 'remote)
           (codex-sidebar--ssh-expanded (codex-sidebar--ssh-state (plist-get entry :remote))))
      (codex-sidebar-toggle-project))
     ((consp group) (codex-sidebar--goto-row 'remote :id group))
     ((stringp group) (codex-sidebar--goto-row 'project :root group))
     (group (codex-sidebar--goto-row 'section :id group)))))

(defun codex-sidebar-expand-or-open ()
  "Expand a folded group, enter its first row, or activate an action."
  (interactive)
  (let* ((entry (codex-sidebar--entry))
         (open (pcase (plist-get entry :kind)
                 ('remote (let ((profile (plist-get entry :remote)))
                            (and (codex-sidebar--ssh-ready-p profile)
                                 (codex-sidebar--ssh-expanded (codex-sidebar--ssh-state profile)))))
                 ('project (member (plist-get entry :root) codex-sidebar--expanded))
                 ('section (not (memq (plist-get entry :id) codex-sidebar--collapsed))))))
    (if open (codex-sidebar-next-entry 1) (codex-sidebar-activate))))

;;;###autoload
(defun codex-sidebar-toggle ()
  "Focus the sidebar from a thread or editor.  Hide it when already focused."
  (interactive)
  (if (derived-mode-p 'codex-sidebar-mode)
      (quit-window)
    (codex-sidebar-open)))

(defun codex-sidebar--reveal (id)
  "Reveal thread ID without changing the user's saved section preferences."
  (when (consp id)
    (setq codex-sidebar--collapsed (delq 'remote codex-sidebar--collapsed))
    (setf (codex-sidebar--ssh-expanded (codex-sidebar--ssh-state (car id))) t)
    (codex-sidebar--render))
  (unless (or (codex-sidebar--goto-row 'thread :id id) (consp id))
    (let* ((thread (cl-find id codex-sidebar--threads :test #'equal
                            :key (lambda (item) (gethash "id" item))))
           (codex-sidebar--directory-cache (make-hash-table :test #'equal))
           (project (and thread (codex-sidebar--project-for thread (codex-sidebar--all-projects t))))
           (group (cond ((and thread (codex-sidebar--pinned-p thread)) 'pinned)
                        (project 'projects) (t 'recents))))
      (setq codex-sidebar--collapsed (delq group codex-sidebar--collapsed))
      (when (eq group 'projects)
        (cl-pushnew (plist-get project :root) codex-sidebar--expanded :test #'equal)
        (cl-pushnew (plist-get project :root) codex-sidebar--full-projects :test #'equal))
      (when (eq group 'recents) (setq codex-sidebar--reveal-id id))
      (codex-sidebar--render)
      (codex-sidebar--goto-row 'thread :id id))))

;;;###autoload
(defun codex-sidebar-open ()
  "Focus the Codex sidebar, returning to the originating thread when possible."
  (interactive)
  (let* ((source (bound-and-true-p codex-sidebar--reader-source))
         (thread-id (or codex-sidebar-thread-id
                        (and source (buffer-live-p source)
                             (buffer-local-value 'codex-sidebar-thread-id source)))))
    (codex-sidebar--load-state)
    (codex-sidebar--show)
    (codex-sidebar--start-poll)
    (when thread-id (codex-sidebar--reveal thread-id))
    (unless (codex-sidebar--entry) (codex-sidebar-first-entry))
    (codex-sidebar-refresh))
  (add-hook 'window-selection-change-functions #'codex-sidebar--focus-refresh))

(defun codex-sidebar--pick-project ()
  "Offer Codex projects first, plus other local folders and a folder picker."
  (let* ((codex-sidebar--directory-cache (make-hash-table :test #'equal))
         (choices (mapcar
                   (lambda (project)
                     (cons (format "%s   %s" (plist-get project :name)
                                   (abbreviate-file-name (plist-get project :root)))
                           project))
                   (codex-sidebar--all-projects)))
         (open "+ Open folder…")
         (completion-extra-properties '(:display-sort-function identity :cycle-sort-function identity))
         (choice (completing-read "Choose project: " (append choices (list (list open))) nil t)))
    (or (cdr (assoc choice choices))
        (when (equal choice open)
          (let ((dir (read-directory-name "Open local folder: " nil nil t)))
            (when (or (file-remote-p dir) (not (file-directory-p dir)))
              (user-error "Choose an existing local directory"))
            (codex-sidebar--local-project dir)))
        (user-error "Choose a project"))))

(defun codex-sidebar--choose (project)
  "Keep an explicitly chosen local PROJECT available without editing Codex."
  (let ((root (plist-get project :root)))
    (setq codex-sidebar--selected root)
    (unless (plist-get project :id)
      (codex-sidebar--remember (plist-put (copy-sequence project) :chosen t)))))

(defun codex-sidebar-select-project ()
  "Focus a project from the Codex list or an explicitly chosen folder."
  (interactive)
  (codex-sidebar--load-state)
  (let* ((project (codex-sidebar--pick-project))
         (root (plist-get project :root)))
    (codex-sidebar--choose project)
    (setq codex-sidebar--collapsed (delq 'projects codex-sidebar--collapsed))
    (cl-pushnew root codex-sidebar--expanded :test #'equal)
    (codex-sidebar--save-state)
    (unless (derived-mode-p 'codex-sidebar-mode) (codex-sidebar-open))
    (codex-sidebar--render)
    (codex-sidebar--goto-row 'project :root root)))

(defun codex-sidebar-compose (&optional choose)
  "Start a thread here.  With CHOOSE, ask for a local project."
  (interactive "P")
  (let* ((entry (unless choose (codex-sidebar--entry)))
         (profile (plist-get entry :remote)))
    (if profile
        (codex-sidebar-new-chat (or (plist-get entry :root)
                                    (plist-get (cdr profile) :directory)
                                    (read-string "Absolute remote directory: "))
                                profile)
      (codex-sidebar--compose-local entry))))

(defun codex-sidebar--compose-local (entry)
  (let* ((group (plist-get entry :group))
         (project (or (plist-get entry :project)
                      (and (stringp group)
                           (cl-find group (codex-sidebar--all-projects t)
                                    :key (lambda (p) (plist-get p :root)) :test #'equal))
                      (codex-sidebar--pick-project)))
         (roots (plist-get project :roots))
         (root (if (cdr roots)
                   (completing-read "Project folder: " roots nil t)
                 (plist-get project :root))))
    (codex-sidebar--choose project)
    (codex-sidebar-new-chat root)))

(defun codex-sidebar-toggle-sort ()
  "Switch between priority and recency for threads in every section."
  (interactive)
  (setq codex-sidebar--sort (if (eq codex-sidebar--sort 'priority) 'recent 'priority))
  (codex-sidebar--save-state)
  (codex-sidebar--render))

(defun codex-sidebar-activate ()
  "Open a thread, toggle a section or activate the selected action."
  (interactive)
  (let ((entry (codex-sidebar--entry)))
    (pcase (plist-get entry :kind)
      ('remote
       (let ((profile (plist-get entry :remote)))
         (if (codex-sidebar--ssh-ready-p profile)
             (codex-sidebar-toggle-project)
           (codex-sidebar--ssh-connect profile))))
      ('thread (codex-sidebar--open-thread (plist-get entry :thread)))
      ((or 'compose 'new) (codex-sidebar-compose))
      ('picker (codex-sidebar-select-project))
      ('search (codex-sidebar-search))
      ('sort (codex-sidebar-toggle-sort))
      ('more
       (let* ((root (plist-get entry :root))
              (full (if root (member root codex-sidebar--full-projects)
                      codex-sidebar--all-recents)))
         (cond ((not root) (setq codex-sidebar--all-recents (not full)))
               (full (setq codex-sidebar--full-projects (delete root codex-sidebar--full-projects)))
               (t (push root codex-sidebar--full-projects)))
         ;; Anchor on the preceding row so we land on the first new thread,
         ;; even when "Show less" is hundreds of entries further down.
         (unless full (forward-line -1))
         (codex-sidebar--render)
         (unless full (codex-sidebar-next-entry 1))))
      ((or 'project 'section) (codex-sidebar-toggle-project)))))

(defun codex-sidebar-toggle-project ()
  "Toggle the current section or project, or fold a thread's parent."
  (interactive)
  (let* ((entry (codex-sidebar--entry))
         (kind (plist-get entry :kind))
         (id (plist-get entry :id))
         (root (plist-get entry :root)))
    (pcase kind
      ('more (codex-sidebar-activate))
      ('remote
       (let ((state (codex-sidebar--ssh-state id)))
         (setf (codex-sidebar--ssh-expanded state) (not (codex-sidebar--ssh-expanded state)))))
      ('section
       (if (memq id codex-sidebar--collapsed)
           (setq codex-sidebar--collapsed (delq id codex-sidebar--collapsed))
         (push id codex-sidebar--collapsed)))
      ('project
       (if (member root codex-sidebar--expanded)
           (setq codex-sidebar--expanded (delete root codex-sidebar--expanded))
         (push root codex-sidebar--expanded)))
      (_ (when (plist-get entry :group)
           (codex-sidebar-parent)
           (when (memq (plist-get (codex-sidebar--entry) :kind) '(section project remote))
             (codex-sidebar-toggle-project)))))
    (when (memq kind '(section project remote))
      (unless (eq kind 'remote) (codex-sidebar--save-state))
      (codex-sidebar--render))))

;;; Optional macOS Caps Lock shortcut

(defcustom codex-sidebar-caps-lock-program "codex-sidebar-caps-lock"
  "Path to the optional focus helper built from macos/CapsLock.m."
  :type 'file)

(defvar codex-sidebar--caps-process nil)

(defun codex-sidebar--sync-caps-lock (&rest _)
  "Tell the helper when the focused window enters or leaves Codex."
  (when (process-live-p codex-sidebar--caps-process)
    (let ((active
           (cl-some (lambda (frame)
                      (and (eq t (frame-focus-state frame))
                           (with-current-buffer (window-buffer (frame-selected-window frame))
                             (or (derived-mode-p 'codex-sidebar-mode)
                                 (bound-and-true-p codex-sidebar-terminal-mode)
                                 (and (bound-and-true-p codex-sidebar--reader-source) t)))))
                    (frame-list))))
      (unless (eq active (process-get codex-sidebar--caps-process 'active))
        (process-send-string codex-sidebar--caps-process (if active "1" "0"))
        (process-put codex-sidebar--caps-process 'active active)))))

;;;###autoload
(define-minor-mode codex-sidebar-caps-lock-mode
  "Temporarily map Caps Lock to F18 while a Codex panel has focus on macOS.
The helper restores the key on focus loss, mode disable or editor exit."
  :global t :group 'codex-sidebar
  (if codex-sidebar-caps-lock-mode
      (let ((default-directory (expand-file-name "~/")))
        (unless (and (eq system-type 'darwin) (executable-find codex-sidebar-caps-lock-program))
          (setq codex-sidebar-caps-lock-mode nil)
          (user-error "Install the Codex sidebar Caps Lock helper for macOS first"))
        (unless (process-live-p codex-sidebar--caps-process)
          (setq codex-sidebar--caps-process
                (make-process :name "codex-sidebar-caps-lock" :noquery t :connection-type 'pipe
                              :command (list codex-sidebar-caps-lock-program)
                              :filter (lambda (_process text) (message "%s" (string-trim text))))))
        (add-hook 'window-selection-change-functions #'codex-sidebar--sync-caps-lock)
        (add-hook 'window-buffer-change-functions #'codex-sidebar--sync-caps-lock)
        (add-function :after after-focus-change-function #'codex-sidebar--sync-caps-lock)
        (codex-sidebar--sync-caps-lock))
    (remove-hook 'window-selection-change-functions #'codex-sidebar--sync-caps-lock)
    (remove-hook 'window-buffer-change-functions #'codex-sidebar--sync-caps-lock)
    (remove-function after-focus-change-function #'codex-sidebar--sync-caps-lock)
    (when (process-live-p codex-sidebar--caps-process)
      (process-send-eof codex-sidebar--caps-process))
    (setq codex-sidebar--caps-process nil)))

;;; Thread tabs

(defvar codex-sidebar--tab-counter 0)
(defvar-local codex-sidebar--tab-order nil)
(defvar-local codex-sidebar--old-tab-line nil)
(defvar-local codex-sidebar--reader-source nil)

(defun codex-sidebar--chat-buffers ()
  "List live threads in opening order, even after draft IDs change."
  (let (buffers)
    (maphash (lambda (id buffer)
               (when (and (codex-sidebar--live-buffer id)
                          (buffer-local-value 'codex-sidebar--tab-order buffer))
                 (push buffer buffers)))
             codex-sidebar--terminals)
    (sort buffers (lambda (a b)
                    (< (buffer-local-value 'codex-sidebar--tab-order a)
                       (buffer-local-value 'codex-sidebar--tab-order b))))))

;; Window-local visit order is independent of the stable numbered tabs.
;; Buffer objects keep their identity when a new draft gets its server ID.
(defun codex-sidebar--remember-tab (window)
  "Record visits in WINDOW, including native tab clicks and buffer switches."
  (let* ((current (window-buffer window))
         (history (window-parameter window 'codex-sidebar-history))
         (previous (nth 1 history)))
    (when (and (eq window (selected-window))
               (buffer-local-value 'codex-sidebar--tab-order current))
      (with-current-buffer current (codex-sidebar--mark-visited)))
    (when (and (buffer-local-value 'codex-sidebar--tab-order current)
               (not (eq current previous)))
      (let ((back (if history
                      (cons previous (car history))
                    (let ((tabs (codex-sidebar--chat-buffers)))
                      (cl-loop for (buffer) in (window-prev-buffers window)
                               when (and (not (eq buffer current)) (memq buffer tabs))
                               collect buffer)))))
        (set-window-parameter window 'codex-sidebar-history
                              (list (seq-take back 100) current nil))))))

(defun codex-sidebar--visit-stack (forward)
  "Return the live part of the visit stack in direction FORWARD."
  (let* ((window (selected-window))
         (history (window-parameter window 'codex-sidebar-history))
         (tabs (codex-sidebar--chat-buffers)))
    (seq-drop-while (lambda (buf) (or (eq buf (window-buffer window)) (not (memq buf tabs))))
                    (nth (if forward 2 0) history))))

(defun codex-sidebar--visit (forward)
  (let ((window (selected-window))
        (switch-to-buffer-obey-display-actions nil))
    (codex-sidebar--remember-tab window)
    (let* ((history (window-parameter window 'codex-sidebar-history))
           (stack (codex-sidebar--visit-stack forward))
           (target (car stack)))
      (unless target (user-error "No %s thread in history" (if forward "later" "earlier")))
      (switch-to-buffer target)
      (set-window-parameter window 'codex-sidebar-history
                            (if forward
                                (list (cons (nth 1 history) (car history)) target (cdr stack))
                              (list (cdr stack) target (cons (nth 1 history) (nth 2 history))))))))

(defun codex-sidebar-back ()
  "Return to the previously visited open thread in this window."
  (interactive)
  (codex-sidebar--visit nil))

(defun codex-sidebar-forward ()
  "Visit the next thread after going back."
  (interactive)
  (codex-sidebar--visit t))

(defun codex-sidebar--history-button (forward)
  (let ((map (make-sparse-keymap)))
    (define-key map [tab-line mouse-1]
                (lambda (event)
                  (interactive "e")
                  (select-window (posn-window (event-start event)))
                  (codex-sidebar--visit forward)))
    (propertize (if forward " → " " ← ")
                'keymap map 'mouse-face 'tab-line-highlight
                'face (if (codex-sidebar--visit-stack forward) 'tab-line-tab 'shadow)
                'help-echo (if forward "Forward (C-c →)" "Back (C-c ←)"))))

(defun codex-sidebar--tabs ()
  "Return clickable tabs for live Codex sessions in this window."
  (cl-loop for buffer in (codex-sidebar--chat-buffers)
           for n from 1
           for id = (buffer-local-value 'codex-sidebar-thread-id buffer)
           for profile = (car-safe id)
           for thread = (cl-find id (codex-sidebar--history profile) :test #'equal
                                 :key #'codex-sidebar--thread-key)
           for title = (concat (when profile (concat (car profile) " · "))
                               (codex-sidebar--title thread))
           for selected = (eq buffer (or codex-sidebar--reader-source (current-buffer)))
           for root = (buffer-local-value 'codex-sidebar-project-root buffer)
           collect `((buffer . ,buffer)
                     (close . ,(apply-partially #'codex-sidebar-close-tab buffer))
                     (selected . ,selected)
                     (hint . ,(concat title "\n" (or root "")))
                     (name . ,(format " %s%d  %s " (if selected "▸ " "  ") n
                                      (truncate-string-to-width title 25 nil nil "…"))))))

(defun codex-sidebar--format-tab (tab tabs)
  "Show the full thread title and project on hover over TAB in TABS."
  (let ((text (tab-line-tab-name-format-default tab tabs)))
    (put-text-property 0 (or (next-single-property-change 0 'keymap text) (length text))
                       'help-echo (alist-get 'hint tab) text)
    text))

(defun codex-sidebar--format-tabs ()
  "Use Emacs tab rendering without adding global workspace tabs."
  (let ((tab-line-new-button-show nil)
        (tab-line-close-button-show t)
        (tab-line-close-modified-button-show nil)
        (tab-line-close-button
         (propertize "× " 'keymap tab-line-tab-close-map 'mouse-face 'tab-line-close-highlight
                     'help-echo "Close terminal, keep thread (C-c w)"))
        (tab-line-tab-name-format-function #'codex-sidebar--format-tab)
        (tab-line-tab-face-functions nil))
    (append (list (codex-sidebar--history-button nil)
                  (codex-sidebar--history-button t))
            (tab-line-format))))

(defun codex-sidebar-close-tab (&optional buffer)
  "Close BUFFER's terminal, keeping its saved thread and the workspace.
Default to the current tab.  Honor the terminal's normal kill queries."
  (interactive)
  (let* ((target (or buffer (current-buffer)))
         (tabs (codex-sidebar--chat-buffers))
         (pos (cl-position target tabs))
         (window (selected-window))
         (next (and pos (eq target (window-buffer window))
                    (or (nth (1+ pos) tabs) (and (> pos 0) (nth (1- pos) tabs))))))
    (unless pos (user-error "Choose a live Codex tab"))
    (when (kill-buffer target)
      (when (and (buffer-live-p next) (window-live-p window))
        (set-window-buffer window next)
        (when (eq window (selected-window)) (set-buffer next))
        (codex-sidebar--remember-tab window))
      (force-mode-line-update t)
      (codex-sidebar--render))))

(defun codex-sidebar-next-tab (&optional count)
  "Select the thread COUNT tabs ahead in this window, wrapping at the end."
  (interactive "p")
  (let* ((tabs (codex-sidebar--chat-buffers))
         (pos (cl-position (current-buffer) tabs)))
    (when pos
      (codex-sidebar-select-tab (1+ (mod (+ pos (or count 1)) (length tabs)))))))

(defun codex-sidebar-previous-tab (&optional count)
  "Select the thread COUNT tabs back in this window."
  (interactive "p")
  (codex-sidebar-next-tab (- (or count 1))))

(defun codex-sidebar-select-tab (number)
  "Select the open thread numbered NUMBER in the current window."
  (interactive (list (if (and (integerp last-command-event)
                              (<= ?1 last-command-event ?9))
                         (- last-command-event ?0)
                       (read-number "Thread tab: "))))
  (let ((buffer (and (integerp number) (> number 0)
                     (nth (1- number) (codex-sidebar--chat-buffers))))
        (switch-to-buffer-obey-display-actions nil))
    (unless buffer (user-error "No thread tab %s" number))
    (switch-to-buffer buffer)
    (codex-sidebar--remember-tab (selected-window))))

;;; Terminal input

(defun codex-sidebar--terminal-input (text &optional paste)
  "Send TEXT to this Codex terminal, using bracketed paste for PASTE."
  (unless (and codex-sidebar-thread-id
               (eq (current-buffer) (codex-sidebar--live-buffer codex-sidebar-thread-id)))
    (user-error "Select a running Codex thread"))
  (cond
   ((derived-mode-p 'ghostel-mode)
    (if paste (ghostel-paste-string text) (ghostel-send-string text t)))
   ((derived-mode-p 'vterm-mode)
    (if paste (vterm-send-string text t)
      (process-send-string (get-buffer-process (current-buffer)) text)))
   (t (user-error "Unsupported Codex terminal"))))

(defun codex-sidebar--scrollback-p ()
  "Return non-nil when Emacs owns the terminal history."
  (or (and (not (consp codex-sidebar-thread-id))
           (member "--no-alt-screen" codex-sidebar-cli-arguments))
      (and (derived-mode-p 'ghostel-mode) (not (ghostel-alt-screen-p)))))

(defun codex-sidebar--scroll (lines)
  "Move toward newer messages by LINES, or older ones if negative."
  (if (codex-sidebar--scrollback-p)
      (scroll-up lines)
    ;; The full-screen TUI owns history.  Send SGR wheel events near the
    ;; top of the transcript, away from the editable composer.
    (let ((event (if (< lines 0) "\e[<64;2;2M" "\e[<65;2;2M")))
      (codex-sidebar--terminal-input
       (apply #'concat (make-list (min 1000 (abs lines)) event))))))

(defvar-local codex-sidebar--reply-timer nil)
(defvar-local codex-sidebar--message-queue nil
  "Directions requested while the terminal is repainting a message jump.")
(defvar-local codex-sidebar--read-after-jump nil
  "Open the reader after the current message jump and its repeats settle.")

(defun codex-sidebar--cancel-reply-jump ()
  (when (timerp codex-sidebar--reply-timer)
    (cancel-timer codex-sidebar--reply-timer))
  (setq codex-sidebar--reply-timer nil codex-sidebar--message-queue nil
        codex-sidebar--read-after-jump nil)
  (remove-hook 'pre-command-hook #'codex-sidebar--cancel-reply-jump t))

(defun codex-sidebar--reply-start ()
  "Find the newest Codex reply marker.  List bullets are indented."
  (save-excursion
    (goto-char (point-max))
    (re-search-backward "^•\\(?:[ \t]\\|$\\)" nil t)))

(defun codex-sidebar--away-from-bottom-p ()
  "Whether the full-screen Codex transcript is paused on earlier text."
  (save-excursion
    (goto-char (point-min))
    (re-search-forward
     (rx line-start (* blank)
         (or (seq (optional "New" (optional " activity") " · ")
                  "↓" (optional " " (or "Back to bottom" "Bottom") (optional " · esc")))
             (seq (optional "enter/") "esc latest" (optional " · " (* nonl))))
         (* blank) line-end)
     nil t)))

(defvar-local codex-sidebar--message-overlay nil)

(defun codex-sidebar--clear-message ()
  (when codex-sidebar--message-overlay
    (delete-overlay codex-sidebar--message-overlay)
    (setq codex-sidebar--message-overlay nil)))

(define-minor-mode codex-sidebar--reply-scroll-mode
  "Temporarily scroll the current reply with j and k."
  :interactive nil
  :lighter nil
  :keymap (define-keymap "j" #'codex-sidebar-scroll-line-down
                         "k" #'codex-sidebar-scroll-line-up)
  (if codex-sidebar--reply-scroll-mode
      (add-hook 'pre-command-hook #'codex-sidebar--check-reply-scroll nil t)
    (codex-sidebar--clear-message)
    (remove-hook 'pre-command-hook #'codex-sidebar--check-reply-scroll t)))

(defun codex-sidebar--check-reply-scroll ()
  "Restore ordinary input on the first command unrelated to scrolling."
  (unless (memq this-command '(codex-sidebar-previous-message codex-sidebar-next-message
                               codex-sidebar-read-response))
    (codex-sidebar--cancel-reply-jump)
    (codex-sidebar--clear-message)
    (unless (or (memq this-command '(codex-sidebar-scroll-line-down codex-sidebar-scroll-line-up
                                     codex-sidebar-scroll-down codex-sidebar-scroll-up
                                     digit-argument universal-argument evil-digit-argument))
                (memq (event-basic-type last-command-event) '(wheel-up wheel-down mouse-4 mouse-5)))
      (codex-sidebar--reply-scroll-mode -1))))

(defun codex-sidebar--copying-p ()
  "Whether this terminal has frozen its display for selection."
  (or (eq (bound-and-true-p ghostel--input-mode) 'copy)
      (bound-and-true-p vterm-copy-mode)))

;; An alternate screen holds one viewport, even in terminal copy mode.
;; Use it immediately, then open the matching saved message as ordinary
;; buffer text.  Never insert history into the terminal emulator's grid.
(defvar-local codex-sidebar--read-token nil)
(defvar-local codex-sidebar--reader nil)
(defvar-local codex-sidebar--reader-row nil)

(defconst codex-sidebar--markdown-markup
  (rx (or (any "*~`|_$[")
          (seq line-start (* blank)
               (or ">" (seq (+ "#") blank) (seq (any "-+") blank)
                   (seq (or (+ "=") (+ "-")) line-end)))))
  "Signs that a saved message may contain Markdown formatting.")

(defun codex-sidebar--org-text (text)
  "Convert saved Markdown TEXT to Org locally, keeping TEXT on failure.
Leave plain replies alone so their indentation and blank lines survive."
  (let ((default-directory (expand-file-name "~/"))
        (coding-system-for-read 'utf-8-unix)
        (coding-system-for-write 'utf-8-unix))
    (if-let* (((string-match-p codex-sidebar--markdown-markup text))
              (pandoc (executable-find "pandoc")))
        (with-temp-buffer
          (insert text)
          ;; Avoid generated CUSTOM_ID drawers and dropped front matter.
          (let ((status (ignore-error file-error
                          (call-process-region
                           (point-min) (point-max) pandoc t '(t nil) nil
                           "--sandbox" "--to=org" "--wrap=preserve"
                           "--from=gfm-gfm_auto_identifiers-yaml_metadata_block-raw_html")))
                (result (buffer-string)))
            (cond ((or (not (equal status 0)) (string-blank-p result)) text)
                  ((string-suffix-p "\n" text) result)
                  (t (string-remove-suffix "\n" result)))))
      text)))

(defun codex-sidebar--response-text (beg end delete)
  "Yank Org text between BEG and END, including hidden markup."
  (if delete (user-error "The response is read-only")
    (buffer-substring-no-properties beg end)))

(defun codex-sidebar-copy-response ()
  "Copy the active region, or the entire response when no region is active."
  (interactive)
  (unless codex-sidebar--reader-source (user-error "Open a response first"))
  (if (use-region-p)
      (call-interactively #'kill-ring-save)
    (kill-new (buffer-substring-no-properties (point-min) (point-max)))
    (message "Copied the response")))

(define-minor-mode codex-sidebar-response-mode
  "Local navigation and copying commands for a read-only response."
  :interactive nil
  :lighter nil
  :keymap (define-keymap
            "q" #'codex-sidebar-response-quit
            "i" #'codex-sidebar-response-insert
            "w" #'codex-sidebar-copy-response
            "SPC" #'scroll-up-command "DEL" #'scroll-down-command
            "?" #'codex-sidebar-help "C-c ?" #'codex-sidebar-help
            "C-c C-s" #'codex-sidebar-open "<f18>" #'codex-sidebar-open
            "C-c /" #'codex-sidebar-search "M-k" #'codex-sidebar-search
            "C-c C-o" #'codex-sidebar-open-link "<f3>" #'isearch-forward))

(defun codex-sidebar--setup-reader (source row)
  "Prepare a read-only Org buffer for the selected ROW from SOURCE."
  ;; Initialize on an empty buffer.  Replies are data, not startup settings
  ;; or a list of language modes to load for source block fontification.
  (require 'org)
  (let ((org-inhibit-startup t)) (org-mode))
  (setq-local buffer-read-only t
              mouse-drag-copy-region 'non-empty
              org-hide-emphasis-markers t
              org-use-sub-superscripts nil
              org-src-fontify-natively nil
              org-confirm-babel-evaluate t)
  (buffer-disable-undo)
  (add-hook 'org-open-at-point-functions #'codex-sidebar--follow-org-link -90 t)
  (visual-line-mode 1)
  (setq-local codex-sidebar--reader-source source codex-sidebar--reader-row row
              filter-buffer-substring-function #'codex-sidebar--response-text
              tab-line-tabs-function #'codex-sidebar--tabs
              tab-line-format '(:eval (codex-sidebar--format-tabs)))
  (codex-sidebar-response-mode 1)
  (when (with-current-buffer source (bound-and-true-p evil-local-mode))
    (setq-local evil-respect-visual-line-mode t)
    (unless (bound-and-true-p evil-local-mode) (evil-local-mode 1))
    (evil-normal-state)
    (evil-normalize-keymaps)))

(defun codex-sidebar--discard-reader ()
  "Release this terminal's temporary response text."
  (when (buffer-live-p codex-sidebar--reader)
    (kill-buffer codex-sidebar--reader))
  (setq codex-sidebar--reader nil))

(defun codex-sidebar-response-quit (&optional keep-selection)
  "Return to the live terminal.  KEEP-SELECTION retains the message anchor."
  (interactive)
  (let ((source codex-sidebar--reader-source)
        (row codex-sidebar--reader-row)
        (switch-to-buffer-obey-display-actions nil))
    (if (not (buffer-live-p source)) (kill-buffer (current-buffer))
      (switch-to-buffer source)
      (codex-sidebar--discard-reader)
      (when-let* (((or keep-selection (bound-and-true-p evil-local-mode)))
                  (rows (codex-sidebar--message-rows nil))
                  (match (or (cl-find row rows :test #'equal)
                             (cl-find (if (consp row) (cdr row) row) rows
                                      :key #'cdr :test #'equal))))
        (codex-sidebar--reply-scroll-mode 1)
        (codex-sidebar--highlight-message (car match))))))

(defun codex-sidebar-response-insert ()
  "Return directly to the unsent draft."
  (interactive)
  (codex-sidebar-response-quit)
  (when (bound-and-true-p codex-sidebar-terminal-mode)
    (codex-sidebar--reply-scroll-mode -1)
    (when (bound-and-true-p evil-local-mode) (evil-insert-state))))

(defun codex-sidebar--reader-navigation (command)
  "Return a binding that runs COMMAND on the original terminal."
  (lambda ()
    (interactive)
    (codex-sidebar-response-quit (memq command '(codex-sidebar-previous-message codex-sidebar-next-message)))
    (when (bound-and-true-p codex-sidebar-terminal-mode)
      (call-interactively command))))

(defun codex-sidebar--reader-plain (text)
  "Ignore Markdown punctuation, case and wrapping when locating TEXT."
  (downcase (replace-regexp-in-string "[^[:alnum:]]" "" text)))

(defun codex-sidebar--reader-item (item)
  "Return only the plain message content from a turn summary ITEM."
  (pcase (gethash "type" item)
    ("agentMessage" (gethash "text" item))
    ("userMessage"
     (mapconcat (lambda (part) (or (gethash "text" part) ""))
                (gethash "content" item) "\n"))))

(defun codex-sidebar--reader-match (items role anchor)
  "Find ANCHOR in newest-first ITEMS.  ROLE is nil for a continuation."
  (cl-loop for item in items
           when (equal (gethash "type" item) (or role "agentMessage"))
           thereis
           (let* ((text (codex-sidebar--reader-item item))
                  (plain (and text (codex-sidebar--reader-plain text)))
                  (offset (and plain (string-match (regexp-quote anchor) plain))))
             (when (and offset (or (not role) (zerop offset)))
               (cons text offset)))))

(defun codex-sidebar--reader-index (start pos offset)
  "Map terminal POS to a character count from START plus saved OFFSET."
  (+ offset (length (codex-sidebar--reader-plain
                     (buffer-substring-no-properties start (max start pos))))))

(defun codex-sidebar--reader-point (index)
  "Find the position of alphanumeric character INDEX in the saved message."
  (goto-char (point-min))
  (if (re-search-forward "[[:alnum:]]" nil t (1+ index))
      (1- (point))
    (point-max)))

(defun codex-sidebar--show-response (start match)
  "Expand the frozen screen at START to MATCH, carrying any visual selection."
  (let* ((source (current-buffer))
         (row (save-excursion
                (goto-char start)
                (cons (line-beginning-position)
                      (string-trim-right
                       (buffer-substring-no-properties (line-beginning-position) (line-end-position))))))
         (visual (eq (bound-and-true-p evil-state) 'visual))
         (type (and visual (evil-visual-type)))
         (cursor (if visual (marker-position evil-visual-point) (point)))
         (mark (and visual (marker-position evil-visual-mark)))
         (offset (cdr match))
         (at (codex-sidebar--reader-index start cursor offset))
         (from (and mark (codex-sidebar--reader-index start mark offset)))
         (switch-to-buffer-obey-display-actions nil))
    ;; Do not steal a selection which has already crossed into another message.
    (unless (save-excursion
              (goto-char (min start cursor (or mark cursor)))
              (re-search-forward "^[•›] " (max start cursor (or mark cursor)) t))
      (when visual (evil-normal-state))
      (codex-sidebar--end-reading)
      (codex-sidebar--discard-reader)
      (setq codex-sidebar--reader (generate-new-buffer "*Codex response*"))
      (add-hook 'kill-buffer-hook #'codex-sidebar--discard-reader nil t)
      (switch-to-buffer codex-sidebar--reader)
      (codex-sidebar--setup-reader source row)
      (let ((inhibit-read-only t)) (insert (car match)))
      (set-buffer-modified-p nil)
      (if from
          (evil-visual-make-selection (codex-sidebar--reader-point from)
                                      (codex-sidebar--reader-point at) type)
        (goto-char (codex-sidebar--reader-point at)))
      (message (if (bound-and-true-p evil-local-mode)
                   "v/V select   y copy   i type   q return"
                 "C-SPC mark   M-w copy region   w copy response   q return   ? help"))
      (current-buffer))))

(defun codex-sidebar--message-excerpt ()
  "Copy just this message's visible rows, excluding the composer and footer."
  (save-excursion
    (let ((beg (line-beginning-position)))
      (forward-line 1)
      (if (re-search-forward
           (rx line-start (or (seq (any "•›") (or blank line-end))
                              (seq (* blank) (optional "New" (optional " activity") " · ")
                                   (or "↓ Back to bottom" "↓ Bottom" "esc latest" "enter/esc latest"))))
           nil t)
          (goto-char (match-beginning 0))
        (goto-char (point-max)))
      (string-trim-right (filter-buffer-substring beg (point))))))

(defun codex-sidebar--expand-excerpt (text)
  "Fill the open reader with TEXT, preserving point and visual markers."
  (let ((inhibit-read-only t)
        (initial (= (point) (point-min))))
    (replace-region-contents (point-min) (point-max)
                             (if (< emacs-major-version 31) (lambda () text) text) 0.1)
    (when initial (goto-char (point-min)))
    (set-buffer-modified-p nil)))

(defun codex-sidebar--read-saved-response (&optional show-excerpt)
  "Expand the selection asynchronously.  SHOW-EXCERPT opens a reader immediately."
  (let* ((source (current-buffer)) (window (selected-window))
         (key codex-sidebar-thread-id) (profile (car-safe key))
         (id (if profile (cdr key) key))
         (role (pcase (char-after (line-beginning-position))
                 (?• "agentMessage") (?› "userMessage")))
         (start (save-excursion
                  (beginning-of-line)
                  (when role (forward-char 1))
                  (skip-chars-forward " \t")
                  (point)))
         (line (buffer-substring-no-properties start (line-end-position)))
         (anchor (truncate-string-to-width (codex-sidebar--reader-plain line) 48))
         (prompt (and (equal role "agentMessage")
                      (save-excursion
                        (when (re-search-backward "^›[ \t]+" nil t)
                          (truncate-string-to-width
                           (codex-sidebar--reader-plain
                            (buffer-substring-no-properties (match-end 0) (line-end-position)))
                           48)))))
         (token (gensym))
         (seen (make-hash-table :test #'equal))
         (reader (when show-excerpt
                   (codex-sidebar--show-response start (cons (codex-sidebar--message-excerpt) 0)))))
    (with-current-buffer source (setq codex-sidebar--read-token token))
    (when (and (stringp id) (not (string-prefix-p "pending:" id))
               (not (string-empty-p anchor))
               (if profile (codex-sidebar--ssh-ready-p profile)
                 (and codex-sidebar--ready (process-live-p codex-sidebar--process))))
      (cl-labels
          ((show (match)
             (let ((text (codex-sidebar--org-text (car match))))
               (if reader (codex-sidebar--expand-excerpt text)
                 (codex-sidebar--show-response start (cons text (cdr match))))))
           (fresh (scope cursor)
             (let ((key (cons scope cursor)))
               (unless (gethash key seen) (puthash key t seen))))
           (receive (callback)
             ;; A late SSH result must never take focus or replace a new selection.
             (lambda (result)
               (when (and (eq window (selected-window)) (eq (or reader source) (window-buffer window))
                          (eq source (codex-sidebar--live-buffer key))
                          (eq token (buffer-local-value 'codex-sidebar--read-token source)))
                 (with-current-buffer (or reader source)
                   (when (and (if reader (and (eq source codex-sidebar--reader-source)
                                              (not (buffer-modified-p)))
                                (codex-sidebar--copying-p))
                              (if (bound-and-true-p evil-local-mode)
                                  (memq (bound-and-true-p evil-state) '(normal visual))
                                (not (use-region-p))))
                     (funcall callback (codex-sidebar--get result "data")
                              (codex-sidebar--get result "nextCursor")))))))
           (progress (turn-id cursor resume)
             ;; Summaries can omit commentary from completed turns too.  Defer
             ;; command output and images instead of downloading tool logs.
             (codex-sidebar--request-for
              profile "thread/items/list"
              `((threadId . ,id) (turnId . ,turn-id) (limit . 48) (sortDirection . "desc")
                (deferImages . t) (deferOutput . ((commandExecution . t) (mcpToolCall . t)))
                ,@(when cursor (list (cons 'cursor cursor))))
              (receive
               (lambda (entries next)
                 (let ((items (mapcar (lambda (entry) (gethash "item" entry)) entries)))
                   (if-let* ((match (codex-sidebar--reader-match items role anchor)))
                       (show match)
                     (if (and next (fresh turn-id next))
                         (progress turn-id next resume)
                       (funcall resume))))))
              (receive (lambda (_data _next) (funcall resume)))))
           (page (cursor)
             (codex-sidebar--request-for
              profile "thread/turns/list"
              `((threadId . ,id) (limit . 12) (sortDirection . "desc")
                (itemsView . "summary") (deferImages . t)
                ,@(when cursor (list (cons 'cursor cursor))))
              (receive
               (lambda (turns next)
                 (let* ((context (and prompt (not (string-empty-p prompt))
                                      (seq-find
                                       (lambda (turn)
                                         (codex-sidebar--reader-match (gethash "items" turn)
                                                                      "userMessage" prompt))
                                       turns)))
                        ;; The same heading can occur in many answers.  Prefer
                        ;; the enclosing prompt over a more recent text match.
                        (items (cl-loop for turn in (if context (list context) turns)
                                        append (reverse (gethash "items" turn))))
                        (match (codex-sidebar--reader-match items role anchor))
                        (turn-id (or (codex-sidebar--get context "id")
                                     (and (not cursor)
                                          (equal (codex-sidebar--get (car turns) "status") "inProgress")
                                          (gethash "id" (car turns)))))
                        (resume (lambda ()
                                  (when (and (not context) next (fresh 'turns next)) (page next)))))
                   (cond (match (show match))
                         (turn-id (progress turn-id nil resume))
                         (t (funcall resume))))))
              ;; Older servers and unsaved replies retain native copy mode.
              #'ignore)))
        (page nil)))))

(defun codex-sidebar--response-position ()
  "Find the highlighted message or latest visible reply, past the gutter."
  (save-excursion
    (if-let* ((start (or (and codex-sidebar--message-overlay
                               (overlay-start codex-sidebar--message-overlay))
                          (codex-sidebar--reply-start))))
        (progn (goto-char start) (forward-char 1))
      ;; A long answer may fill the screen with only continuation lines.
      (goto-char (point-min))
      (when (eq (char-after) ?›) (forward-line 1)))
    (skip-chars-forward " \t\n")
    (point)))

(defun codex-sidebar-read-response (&optional position)
  "Put point in the response for motions, visual selection and yanking.
Use POSITION if supplied, otherwise the selected message or latest reply.
Freeze only the displayed terminal.  The underlying turn keeps running."
  (interactive)
  (if (and codex-sidebar--reply-timer codex-sidebar--reply-scroll-mode
           (eq this-command #'codex-sidebar-read-response))
      (setq codex-sidebar--read-after-jump t)
    (codex-sidebar--read-at-point position (eq this-command #'codex-sidebar-read-response))))

(defun codex-sidebar--read-at-point (position explicit)
  "Read at POSITION or the selected row.  EXPLICIT requests a separate reader."
  (let ((target (or position (codex-sidebar--response-position)))
        (highlighted (and (not position) codex-sidebar--message-overlay
                          (overlay-start codex-sidebar--message-overlay))))
    (codex-sidebar--cancel-reply-jump)
    (codex-sidebar--reply-scroll-mode -1)
    (unless (codex-sidebar--copying-p)
      (cond ((derived-mode-p 'ghostel-mode) (ghostel-copy-mode))
            ((derived-mode-p 'vterm-mode) (vterm-copy-mode 1))
            (t (user-error "Select a Codex terminal"))))
    (when (and (bound-and-true-p evil-local-mode)
               (not (eq (bound-and-true-p evil-state) 'normal)))
      (evil-normal-state))
    (goto-char target)
    (if (bound-and-true-p evil-local-mode)
        (progn
          (message "Read response   v/V select   y copy   i type   q resume")
          (cond ((and highlighted explicit) (codex-sidebar--read-saved-response t))
                ((not (codex-sidebar--scrollback-p)) (codex-sidebar--read-saved-response))))
      ;; A plain terminal keymap owns printable keys, so put point in Org
      ;; immediately.  Keep the visible excerpt if history is unavailable.
      (codex-sidebar--read-saved-response t))))

(defun codex-sidebar--end-reading ()
  "Resume display updates without sending input to Codex."
  (interactive)
  (setq codex-sidebar--read-token nil)
  (when (codex-sidebar--copying-p)
    (cond ((derived-mode-p 'ghostel-mode) (ghostel-readonly-exit))
          ((derived-mode-p 'vterm-mode) (vterm-copy-mode -1)))))

(defun codex-sidebar--before-visual ()
  "Place point before Evil sets the anchor of a new selection."
  (when (and (memq this-command '(evil-visual-char evil-visual-line evil-visual-block))
             (eq (bound-and-true-p evil-state) 'normal)
             (not (codex-sidebar--copying-p))
             (derived-mode-p 'ghostel-mode 'vterm-mode))
    ;; A search or jump can already have placed point above the composer.
    ;; In that case start the selection exactly there.
    (codex-sidebar-read-response
     (and (not codex-sidebar--reply-scroll-mode)
          (save-excursion (forward-line 1) (re-search-forward "^›\\(?:[ \t]\\|$\\)" nil t))
          (point)))))

;;; Native navigation

(defun codex-sidebar--link-file (target)
  "Resolve TARGET against the thread's project and original SSH profile.
Never take an SSH destination or a TRAMP method from model output."
  (let* ((profile (car-safe codex-sidebar-thread-id))
         (host (plist-get (cdr profile) :host))
         (root (or codex-sidebar-project-root default-directory))
         (literal (string-prefix-p "fileref:" target))
         (path (cond
                (literal (substring target 8))
                ((string-match (rx string-start "file://" (group (* (not "/")))
                                   (group "/" (* not-newline)) string-end) target)
                 (let ((authority (downcase (match-string 1 target)))
                       (name (match-string 2 target))
                       (server (if host (car (last (split-string host "@"))) (system-name))))
                   (unless (member authority (list "" "localhost" (downcase server)))
                     (user-error "File link belongs to another host"))
                   name))
                ((string-prefix-p "file:" target) (substring target 5))
                (t target))))
    (unless literal
      (setq path (decode-coding-string
                  (url-unhex-string (encode-coding-string path 'utf-8) t) 'utf-8)))
    (when (or (string-empty-p path)
              (string-match-p (rx cntrl) path)
              (string-match-p (rx string-start (or "//" (seq (+ (any alnum "+.-")) ":"))) path)
              (and profile (string-prefix-p "~" path) (not (string-prefix-p "~/" path)))
              (file-remote-p path))
      (user-error "Unsupported file link"))
    (let ((file (if (and profile (string-prefix-p "~/" path))
                    path
                  (expand-file-name path (file-name-as-directory root)))))
      (when (file-remote-p file) (user-error "Unexpected remote file name"))
      (if (not profile) file
        (unless (and (stringp host)
                     (string-match-p (rx string-start (+ (any alnum "_.@-")) string-end) host))
          (user-error "Use an SSH alias for this project's file links"))
        (concat "/ssh:" host ":" file)))))

(defun codex-sidebar--visit-link (target)
  "Visit TARGET in Emacs.  Keep the conversation open beside the file."
  (let ((source (or codex-sidebar--reader-source (current-buffer))))
    (unless (buffer-live-p source) (user-error "The source terminal is closed"))
    (if (string-match-p (rx string-start "http" (? "s") "://") target)
        (browse-url target)
      (let* ((suffix (string-match
                      (rx (or "#L" "#" "::" ":") (group (+ digit))
                          (? (any ":C") (group (+ digit)))
                          (? "-" (? "L") (+ digit) (? (any ":C") (+ digit))) string-end)
                      target))
             (line (and suffix (string-to-number (match-string 1 target))))
             (col (and suffix (match-string 2 target)))
             (file (with-current-buffer source
                     (codex-sidebar--link-file (substring target 0 suffix))))
             (enable-local-variables :safe)
             (enable-local-eval nil))
        (cond ((file-regular-p file)
               (find-file-other-window file)
               (when line
                 (goto-char (point-min))
                 (forward-line (max 0 (1- line)))
                 (when col (move-to-column (max 0 (1- (string-to-number col)))))))
              ((file-directory-p file) (dired-other-window file))
              (t (user-error "No such file in this thread: %s" file)))))))

(defun codex-sidebar--org-link ()
  "Get the original link at point in a response reader."
  (let ((element (org-element-context)))
    (when (eq (car element) 'link)
      (org-element-property :raw-link element))))

(defun codex-sidebar--follow-org-link ()
  "Keep file clicks in this Org reader on the source terminal's host."
  (when-let* ((link (codex-sidebar--org-link))
              ((not (string-prefix-p "#" link))))
    (codex-sidebar--visit-link link)
    t))

(defun codex-sidebar--terminal-link (pos)
  "Read a terminal hyperlink at POS without opening it or probing the disk."
  (let ((uri (get-text-property pos 'help-echo)))
    (when (and (stringp uri)
               (or (get-text-property pos 'ghostel-link-id)
                   (get-text-property pos 'ghostel-link-text)))
      ;; Ghostel resolves detected paths against the local PTY directory,
      ;; which need not be the project directory on the SSH server.
      (if-let* (((string-prefix-p "fileref:" uri))
                (raw (get-text-property pos 'ghostel-link-text)))
          (concat "fileref:" raw)
        uri))))

(defconst codex-sidebar--displayed-file
  (rx "(" (group (or (seq (* (not (any "()\n"))) "/" (+ (not (any "()\n"))))
                     (seq (+ (not (any "()\n"))) "." alpha (* (any alnum "_-"))
                          (? (or ":" "#L") (+ digit) (? (any ":C") (+ digit)))))) ")")
  "File targets rendered as label (path) with the CLI workspace off.")

(defun codex-sidebar--possible-label-p ()
  "Is point on a link label whose target may only exist in the saved reply?"
  (let ((face (get-text-property (point) 'face)))
    (and (not codex-sidebar--reader-source)
         (or (and (consp face) (plist-get face :underline))
             (save-excursion
               (re-search-forward codex-sidebar--displayed-file (line-end-position) t))))))

(defun codex-sidebar--label-targets (turns line column)
  "Find Markdown targets in TURNS with an exact label at COLUMN of LINE.
Return all distinct matches so a repeated label never guesses a file."
  (let ((case-fold-search nil) targets)
    (dolist (turn turns)
      (dolist (item (gethash "items" turn))
        (when (equal (gethash "type" item) "agentMessage")
          (let ((text (or (gethash "text" item) "")) (start 0))
            (while (string-match
                    (rx "[" (group (+ (not (any "[]\n")))) "]("
                        (group (+ (not (any "()\n")))) ")")
                    text start)
              (setq start (match-end 0))
              (let ((label (match-string 1 text))
                    (target (match-string 2 text)))
                (when (and (string-match (regexp-quote label) line
                                         (max 0 (- (1+ column) (length label))))
                           (<= (match-beginning 0) column)
                           (< column (match-end 0)))
                  (cl-pushnew target targets :test #'equal))))))))
    targets))

(defun codex-sidebar--resolve-label (pos)
  "Resolve a clicked label at POS when the terminal did not receive a URI."
  (let* ((source (current-buffer)) (window (selected-window))
         (key codex-sidebar-thread-id) (profile (car-safe key))
         (id (if profile (cdr key) key))
         (beg (save-excursion (goto-char pos) (line-beginning-position)))
         (line (save-excursion
                 (goto-char pos)
                 (buffer-substring-no-properties beg (line-end-position)))))
    (codex-sidebar--request-for
     profile "thread/turns/list"
     `((threadId . ,id) (limit . 12) (sortDirection . "desc")
       (itemsView . "summary") (deferImages . t))
     (lambda (result)
       ;; A redraw or tab change while waiting must never open a stale target.
       (when (and (eq window (selected-window)) (eq source (window-buffer window))
                  (eq source (codex-sidebar--live-buffer key)))
         (with-current-buffer source
           (when (and (<= beg (point-max))
                      (equal line (save-excursion
                                    (goto-char beg)
                                    (buffer-substring-no-properties beg (line-end-position)))))
             (let ((targets (codex-sidebar--label-targets (gethash "data" result) line (- pos beg))))
               (if (length= targets 1)
                   (condition-case err
                       (codex-sidebar--visit-link (car targets))
                     (error (message "%s" (error-message-string err))))
                 (message "No unique link here.  Use C-c r to open the full response.")))))))
     (lambda (err) (message "Could not resolve link: %s" err)))))

(defun codex-sidebar--link-at-point ()
  "Find a target in an Org response or on the current terminal row."
  (if codex-sidebar--reader-source (codex-sidebar--org-link)
    (or (codex-sidebar--terminal-link (point))
        (let ((pos (point)) (end (line-end-position)))
          (save-excursion
            (beginning-of-line)
            (catch 'link
              (while (re-search-forward codex-sidebar--displayed-file end t)
                (when (<= (match-beginning 0) pos (1- (point)))
                  (throw 'link (match-string-no-properties 1))))))))))

(defun codex-sidebar--link-choices ()
  "Collect links from this response or terminal screen for completion."
  (let* ((root (and codex-sidebar-project-root
                    (directory-file-name codex-sidebar-project-root)))
         (headers (and root (mapcar (lambda (s) (concat "fileref:" s))
                                    (list root (abbreviate-file-name root)))))
         links)
    (save-excursion
      (goto-char (point-min))
      (if codex-sidebar--reader-source
          (while (search-forward "[[" nil t)
            (when-let* ((target (codex-sidebar--org-link))) (push target links)))
        (while (< (point) (point-max))
          (when-let* ((target (codex-sidebar--terminal-link (point)))
                      ((not (member (directory-file-name target) headers))))
            (push target links))
          (goto-char (next-single-property-change (point) 'help-echo nil (point-max))))
        (goto-char (point-min))
        (while (re-search-forward codex-sidebar--displayed-file nil t)
          (unless (codex-sidebar--terminal-link (match-beginning 1))
            (push (match-string-no-properties 1) links)))))
    (delete-dups links)))

(defun codex-sidebar-open-link ()
  "Visit the link at point, or choose a link from the current response."
  (interactive)
  (if-let* ((target (codex-sidebar--link-at-point)))
      (codex-sidebar--visit-link target)
    (if (codex-sidebar--possible-label-p)
        (codex-sidebar--resolve-label (point))
      (pcase (codex-sidebar--link-choices)
        ('nil (user-error "No link here.  Try the full response with C-c r"))
        (links (codex-sidebar--visit-link
                (if (cdr links) (completing-read "Open link: " links nil t)
                  (car links))))))))

(defun codex-sidebar--mouse-press (event)
  "Keep EVENT in Emacs.  Codex opens previews on press, before release."
  (interactive "e")
  (select-window (posn-window (event-start event)))
  (let ((pos (posn-point (event-start event))))
    (when (and (integer-or-marker-p pos)
               (not (save-excursion
                      (goto-char pos)
                      (or (codex-sidebar--link-at-point) (codex-sidebar--possible-label-p)))))
      (if (eq (bound-and-true-p evil-state) 'normal)
          (evil-mouse-drag-region event)
        (mouse-drag-region event)))))

(defun codex-sidebar--mouse-click (event)
  "Visit the link under EVENT without passing the click to Codex."
  (interactive "e")
  (let* ((posn (event-start event)) (pos (posn-point posn)))
    (select-window (posn-window posn))
    (when (integer-or-marker-p pos)
      (if-let* ((target (save-excursion (goto-char pos) (codex-sidebar--link-at-point))))
          (codex-sidebar--visit-link target)
        (if (save-excursion (goto-char pos) (codex-sidebar--possible-label-p))
            (codex-sidebar--resolve-label pos)
          (mouse-set-point event))))))

(defun codex-sidebar--copy-text (original beg end delete)
  "Strip the two-column Codex gutter from complete rows copied via ORIGINAL.
Leave a partial first row alone and retain indentation inside the gutter."
  (if (or delete (not (or (codex-sidebar--copying-p) (mouse-event-p last-command-event))))
      (funcall original beg end delete)
    (let ((whole (save-excursion (goto-char (min beg end)) (bolp)))
          (text (substring-no-properties (funcall original beg end delete))))
      (replace-regexp-in-string
       (if whole "^[•› ] " "\n[•› ] ") (if whole "" "\n") text t t))))

(defun codex-sidebar-top ()
  "Show the beginning of the transcript without interrupting the turn."
  (interactive)
  (codex-sidebar--cancel-reply-jump)
  (codex-sidebar--clear-message)
  (if (codex-sidebar--scrollback-p)
      (goto-char (point-min))
    (codex-sidebar--terminal-input "\e[1;5H"))) ; Ctrl-Home

(defun codex-sidebar-bottom ()
  "Return to the latest output and follow the conversation."
  (interactive)
  (codex-sidebar--end-reading)
  (codex-sidebar--cancel-reply-jump)
  (codex-sidebar--reply-scroll-mode -1)
  (if (codex-sidebar--scrollback-p)
      (goto-char (point-max))
    (codex-sidebar--terminal-input "\e[1;5F"))) ; Ctrl-End

(defun codex-sidebar--message-rows (scrollback)
  "Return (POSITION . TEXT) for visible message starts in transcript order.
Ignore indented bullets, the composer, and the repeated prompt pinned to
the first row of a full-screen terminal.  SCROLLBACK has no pinned row."
  (save-excursion
    (goto-char (point-min))
    (let (rows)
      (while (re-search-forward "^[•›]\\(?:[ \t]\\|$\\)" nil t)
        (let ((start (line-beginning-position)))
          (unless (and (not scrollback) (= start (point-min)) (eq (char-after start) ?›))
            (push (cons start (unless scrollback
                                (string-trim-right
                                 (buffer-substring-no-properties start (line-end-position)))))
                  rows))))
      (when (and rows (eq (char-after (caar rows)) ?›)) (pop rows))
      (nreverse rows))))

(defun codex-sidebar--highlight-message (position)
  "Mark the message at POSITION without moving the terminal's input cursor."
  (codex-sidebar--clear-message)
  (save-excursion
    (goto-char position)
    (setq codex-sidebar--message-overlay (make-overlay position (line-end-position)))
    (overlay-put codex-sidebar--message-overlay 'evaporate t)
    (overlay-put codex-sidebar--message-overlay 'face 'highlight)))

(defun codex-sidebar--after-scroll (lines callback)
  "Scroll LINES, calling CALLBACK after a redraw in this terminal.
Ignore a late SSH redraw after another command or a change of window."
  (let ((buffer (current-buffer)) (window (selected-window))
        (before (buffer-substring-no-properties (point-min) (point-max)))
        (deadline (+ (float-time) 1.5)))
    (codex-sidebar--scroll lines)
    (cl-labels ((check ()
                  (when (buffer-live-p buffer)
                    (with-current-buffer buffer
                      (setq codex-sidebar--reply-timer nil)
                      (cond
                       ((not (and (eq window (selected-window)) (eq buffer (window-buffer window))
                                  (eq buffer (codex-sidebar--live-buffer codex-sidebar-thread-id))))
                        (codex-sidebar--cancel-reply-jump))
                       ((not (equal before (buffer-substring-no-properties (point-min) (point-max))))
                        (funcall callback)
                        ;; Process key repeats only after the preceding jump has landed.
                        (while (and codex-sidebar--message-queue (not codex-sidebar--reply-timer))
                          (codex-sidebar--move-message (pop codex-sidebar--message-queue)))
                        (when (and codex-sidebar--read-after-jump (not codex-sidebar--reply-timer))
                          (codex-sidebar--read-at-point nil t)))
                       ((< (float-time) deadline) (wait-for-paint))
                       ((and codex-sidebar--read-after-jump codex-sidebar--message-overlay)
                        (codex-sidebar--read-at-point nil t))
                       (t (codex-sidebar--cancel-reply-jump) (message "No further messages"))))))
                (wait-for-paint ()
                  (setq codex-sidebar--reply-timer (run-at-time .035 nil #'check))))
      (wait-for-paint))))

(defun codex-sidebar--show-message (row)
  "Highlight ROW, bringing it near the top if the terminal can scroll."
  (let ((lines (- (line-number-at-pos (car row)) 3)))
    (if (or (<= lines 0) (not (codex-sidebar--away-from-bottom-p)))
        (codex-sidebar--highlight-message (car row))
      ;; Keep space for the sticky prompt.  The last page can clamp the
      ;; scroll, so find the chosen row again instead of assuming row three.
      (codex-sidebar--after-scroll
       lines (lambda ()
               (when-let* ((match (cl-find (cdr row) (codex-sidebar--message-rows nil)
                                           :key #'cdr :test #'equal)))
                 (codex-sidebar--highlight-message (car match))))))))

(defun codex-sidebar--message-page (forward previous pages)
  "Look for the first new message FORWARD or backward past PREVIOUS.
Both lists run in travel order.  Adjacent pages deliberately overlap."
  (let* ((rows (codex-sidebar--message-rows nil))
         (ordered (if forward rows (nreverse rows)))
         (labels (mapcar #'cdr ordered)))
    (while (and previous (not (equal previous (seq-take labels (length previous)))))
      (setq previous (cdr previous)))
    (if-let* ((target (nth (length previous) ordered)))
        (codex-sidebar--show-message target)
      ;; At the very start a partial page can contain only old rows.
      ;; Retain the first selection if the next scroll cannot move.
      (when (and (not forward) ordered)
        (codex-sidebar--highlight-message (car (car (last ordered)))))
      (codex-sidebar--page-messages forward ordered pages))))

(defun codex-sidebar--page-messages (forward ordered pages)
  "Go one page beyond ORDERED in direction FORWARD, bounded by PAGES."
  (cond
   ((and forward (not (codex-sidebar--away-from-bottom-p))) (codex-sidebar-bottom))
   ((zerop pages) (message "No further message found"))
   (t
    ;; Leave overlap for the sticky prompt and the back-to-bottom row.
    ;; A multiline draft can substantially reduce the visible transcript.
    (let ((step (save-excursion
                  (goto-char (point-max))
                  (max 1 (- (if (re-search-backward "^›" nil t) (line-number-at-pos)
                              (window-body-height)) 6)))))
      (codex-sidebar--after-scroll
       (if forward step (- step))
       (lambda () (codex-sidebar--message-page forward (mapcar #'cdr ordered) (1- pages))))))))

(defun codex-sidebar--move-message (forward)
  "Move one message FORWARD, or back one message if nil."
  (codex-sidebar--end-reading)
  (if codex-sidebar--reply-timer
      (setq codex-sidebar--message-queue (nconc codex-sidebar--message-queue (list forward)))
    (codex-sidebar--step-message forward)))

(defun codex-sidebar--step-message (forward)
  "Find an adjacent message in direction FORWARD in a settled viewport."
  (let* ((scrollback (codex-sidebar--scrollback-p))
         (rows (codex-sidebar--message-rows scrollback))
         (ordered (if forward rows (nreverse rows)))
         (selected (and codex-sidebar--message-overlay (overlay-start codex-sidebar--message-overlay)))
         (from (cond (selected selected)
                     (scrollback (point))
                     ((codex-sidebar--away-from-bottom-p)
                      (save-excursion (goto-char (point-min)) (forward-line 1) (point)))
                     (t (point-max))))
         (target (seq-find (lambda (row) (if forward (> (car row) from) (< (car row) from)))
                           ordered)))
    (codex-sidebar--reply-scroll-mode 1)
    (cond
     ((and target scrollback)
      (goto-char (car target))
      (set-window-start nil (point))
      (codex-sidebar--highlight-message (point)))
     (target (codex-sidebar--show-message target))
     ((not scrollback) (codex-sidebar--page-messages forward ordered 128))
     (forward (codex-sidebar-bottom))
     (t (message "Already at the first message")))))

(defun codex-sidebar-previous-message ()
  "Move to the previous prompt or reply, starting at the latest message."
  (interactive)
  (codex-sidebar--move-message nil))

(defun codex-sidebar-next-message ()
  "Move to the next prompt or reply, returning to input after the last."
  (interactive)
  (codex-sidebar--move-message t))

(defun codex-sidebar--seek-reply (buffer window page before deadline)
  "Inspect BUFFER in WINDOW after Codex has painted a new PAGE.
PAGE zero waits for Ctrl-End.  Subsequent pages overlap by one row.
Never block Emacs while waiting for a terminal redraw or an SSH round trip."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (codex-sidebar--cancel-reply-jump)
      (when (and (eq window (selected-window)) (eq buffer (window-buffer window))
                 (eq buffer (codex-sidebar--live-buffer codex-sidebar-thread-id)))
        (let* ((screen (buffer-substring-no-properties (point-min) (point-max)))
               (waiting (if (zerop page) (codex-sidebar--away-from-bottom-p)
                          (equal before screen)))
               (start (unless waiting (codex-sidebar--reply-start))))
          (cond
           (start
            ;; Allow one row for the sticky prompt.  If the whole reply
            ;; already fits at the bottom, leave the terminal following it.
            (when (> page 0)
              (let ((rows (- (line-number-at-pos start) 2)))
                (when (> rows 0) (codex-sidebar--scroll rows)))))
           ((or (>= page 128) (and waiting (>= (float-time) deadline)))
            (codex-sidebar-bottom)
            (message "No reply start found in the Codex transcript"))
           (t
            (unless waiting
              (codex-sidebar--terminal-input "\e[5~") ; Page Up
              (setq page (1+ page) before screen deadline (+ (float-time) 1.5)))
            (add-hook 'pre-command-hook #'codex-sidebar--cancel-reply-jump nil t)
            (setq codex-sidebar--reply-timer
                  (run-at-time .035 nil #'codex-sidebar--seek-reply
                               buffer window page before deadline)))))))))

(defun codex-sidebar-last-reply ()
  "Show the latest reply from the beginning and scroll with j and k."
  (interactive)
  (codex-sidebar--end-reading)
  (codex-sidebar--cancel-reply-jump)
  (if (codex-sidebar--scrollback-p)
      (let ((start (or (codex-sidebar--reply-start) (user-error "No reply in scrollback"))))
        (goto-char start)
        (set-window-start nil start))
    (when (codex-sidebar--away-from-bottom-p) (codex-sidebar-bottom))
    (codex-sidebar--seek-reply (current-buffer) (selected-window) 0 nil (+ (float-time) 1.5)))
  (codex-sidebar--reply-scroll-mode 1))

(defun codex-sidebar-scroll-line-up (count)
  "Scroll toward older messages by COUNT lines."
  (interactive "p")
  (codex-sidebar--scroll (- count)))

(defun codex-sidebar-scroll-line-down (count)
  "Scroll toward newer messages by COUNT lines."
  (interactive "p")
  (codex-sidebar--scroll count))

(defun codex-sidebar-scroll-up (&optional count)
  "Scroll half a window toward older messages, or COUNT lines."
  (interactive "P")
  (codex-sidebar--scroll (- (if count (prefix-numeric-value count)
                             (max 1 (/ (window-body-height) 2))))))

(defun codex-sidebar-scroll-down (&optional count)
  "Scroll half a window toward newer messages, or COUNT lines."
  (interactive "P")
  (codex-sidebar--scroll (if count (prefix-numeric-value count)
                           (max 1 (/ (window-body-height) 2)))))

(defun codex-sidebar--scroll-pages (pages)
  "Scroll PAGES of transcript, using negative numbers for older output."
  (let ((older (< pages 0))
        (count (min 1000 (abs pages))))
    (if (codex-sidebar--scrollback-p)
        (dotimes (_ count) (if older (scroll-down) (scroll-up)))
      ;; Codex knows how many rows the draft and streaming status occupy.
      (codex-sidebar--terminal-input
       (apply #'concat (make-list count (if older "\e[5~" "\e[6~")))))))

(defun codex-sidebar-scroll-page-up (count)
  "Scroll COUNT pages toward older messages."
  (interactive "p")
  (codex-sidebar--scroll-pages (- count)))

(defun codex-sidebar-scroll-page-down (count)
  "Scroll COUNT pages toward newer messages."
  (interactive "p")
  (codex-sidebar--scroll-pages count))

(defun codex-sidebar--file-input (file)
  "Return a safe quoted path for Codex's interactive paste handler."
  (when (or (string-match-p "[[:cntrl:]]" (expand-file-name file)) (file-remote-p file)
            (not (file-regular-p file)) (not (file-readable-p file)))
    (user-error "Choose a readable local file without control characters"))
  (let* ((path (expand-file-name file))
         (quoted (concat "\"" (replace-regexp-in-string "[\"\\\\]" "\\\\\\&" path) "\"")))
    ;; An image needs a paste event of its own with no surrounding text.
    (if (member (downcase (or (file-name-extension path) "")) '("png" "jpg" "jpeg" "webp" "gif"))
        quoted
      (concat " " quoted " "))))

(defun codex-sidebar--require-local-attachment ()
  (when (consp codex-sidebar-thread-id)
    (user-error "Use a file on the remote host.  Local attachments are not transferred")))

(defun codex-sidebar-attach-file (file)
  "Attach an image or insert a local FILE reference without submitting."
  (interactive (progn (codex-sidebar--require-local-attachment)
                      (list (read-file-name "Codex file or image: " nil nil t))))
  (codex-sidebar--require-local-attachment)
  (codex-sidebar--terminal-input (codex-sidebar--file-input file) t))

(defconst codex-sidebar--mac-pasteboard-script
  "ObjC.import('AppKit');
const board = $.NSPasteboard.generalPasteboard;
const files = [];
const items = board.pasteboardItems;
for (let i = 0; i < items.count; i++) {
  const url = ObjC.unwrap(items.objectAtIndex(i).stringForType('public.file-url'));
  if (url && url.startsWith('file:///')) {
    files.push(ObjC.unwrap($.NSURL.URLWithString(url).path));
  }
}
const image = board.availableTypeFromArray(['public.png', 'public.tiff', 'public.jpeg']);
JSON.stringify(files.length ? files : (ObjC.unwrap(image) ? 'image' : null));"
  "Read Finder file URLs or identify an image without reading its bytes.")

(defun codex-sidebar--clipboard ()
  "Return local macOS file names, the symbol `image', or nil."
  (if (eq system-type 'darwin)
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8-unix))
          (unless (zerop (call-process "/usr/bin/osascript" nil '(t nil) nil
                                       "-l" "JavaScript" "-e"
                                       codex-sidebar--mac-pasteboard-script))
            (user-error "Could not read the pasteboard.  Use C-c C-f to select a file"))
          (goto-char (point-min))
          (let ((data (json-parse-buffer :array-type 'list :null-object nil)))
            (if (equal data "image") 'image data))))
    (when (seq-some (lambda (type) (string-prefix-p "image/" (format "%s" type)))
                    (gui-get-selection 'CLIPBOARD 'TARGETS))
      'image)))

(defcustom codex-sidebar-clipboard-function #'codex-sidebar--clipboard
  "Function to identify an image or files on the system clipboard.
Return the symbol `image' for a bitmap, a list of local file names, or nil."
  :type 'function)

(defun codex-sidebar-attach-clipboard ()
  "Paste copied files or ask Codex to attach a clipboard image.
Leave the prompt in the composer for review."
  (interactive)
  (codex-sidebar--require-local-attachment)
  (pcase (funcall codex-sidebar-clipboard-function)
    ('image (codex-sidebar--terminal-input "\C-v"))
    ((and (pred consp) files)
     ;; Validate the entire selection before pasting the first item.
     (dolist (input (mapcar #'codex-sidebar--file-input files))
       (codex-sidebar--terminal-input input t)))
    (_ (user-error "Copy an image or Finder files, or choose a file with C-c C-f"))))

(defun codex-sidebar-send-tab ()
  "Forward Tab to the Codex composer for native completion."
  (interactive)
  (codex-sidebar--terminal-input "\t"))

(defun codex-sidebar--queued-question-count (&optional previous)
  "Count questions at the Shift-Left hint, keeping PREVIOUS while browsing."
  (save-excursion
    (save-match-data
      (goto-char (point-max))
      (forward-line -20)
      (if (re-search-forward
           (rx line-start (* blank) "?" (+ blank) (group (+ digit)) " question" (? "s") (* blank) "\n"
               (* blank) "⇧←" (+ blank) "to answer" (* blank) line-end)
           nil t)
          (string-to-number (match-string-no-properties 1))
        ;; Opening the picker or scrolling up can hide the whole composer.
        ;; A normal prompt without the answer hint means the queue cleared.
        (if (and previous (> previous 0)
                 (or (not (re-search-forward "^›\\(?:[ \t]\\|$\\)" nil t))
                     (codex-sidebar--away-from-bottom-p)))
            previous
          0)))))

(defun codex-sidebar--queued-question-p ()
  "Whether the displayed terminal offers Shift-Left for queued questions."
  (> (codex-sidebar--queued-question-count) 0))

(defun codex-sidebar--terminal-questions ()
  "Read the live question count without redrawing or focusing this terminal."
  (cond
   ;; Ghostel defers rendering hidden tabs.  Only read the native grid on
   ;; the alternate screen, where it cannot include unbounded scrollback.
   ((and (bound-and-true-p ghostel--term) (fboundp 'ghostel--copy-all-text)
         (ghostel-alt-screen-p))
    (let ((screen (ignore-errors (ghostel--copy-all-text ghostel--term)))
          (previous codex-sidebar--queued-questions))
      (cond ((null screen) codex-sidebar--queued-questions)
            ((or (> previous 0) (string-match-p "⇧←" screen))
             (with-temp-buffer (insert screen) (codex-sidebar--queued-question-count previous)))
            (t 0))))
   ((codex-sidebar--copying-p) codex-sidebar--queued-questions)
   (t (codex-sidebar--queued-question-count codex-sidebar--queued-questions))))

(defun codex-sidebar--poll-questions ()
  "Detect questions delivered only to the CLI, even while a turn continues."
  (let (changed)
    (maphash
     (lambda (id buffer)
       (when (codex-sidebar--live-buffer id)
         (with-current-buffer buffer
           (let ((count (codex-sidebar--terminal-questions)))
             (unless (= count codex-sidebar--queued-questions)
               (setq codex-sidebar--queued-questions count
                     changed t))))))
     codex-sidebar--terminals)
    (when changed
      (codex-sidebar--observe-activity)
      (codex-sidebar--schedule-render))))

(defun codex-sidebar-send-backtab ()
  "Open a queued question when prompted, otherwise send Shift-Tab."
  (interactive)
  (codex-sidebar--end-reading)
  (codex-sidebar--terminal-input (if (codex-sidebar--queued-question-p) "\e[1;2D" "\e[Z")))

(defconst codex-sidebar--question-key
  '(menu-item "" codex-sidebar-send-backtab :filter
    (lambda (cmd) (when (codex-sidebar--queued-question-p) cmd)))
  "Let Shift-Left reach the question picker ahead of Evil word motions.")

(defconst codex-sidebar--empty-left-key
  '(menu-item "" codex-sidebar-open :filter
    (lambda (cmd)
      (when (and (not (codex-sidebar--copying-p))
                 (save-excursion
                   (goto-char (point-max))
                   (forward-line -5)
                   (search-forward "← for agents" nil t)))
        cmd)))
  "Use the Emacs sidebar when moving left would open the CLI agent list.")

(defvar codex-sidebar-terminal-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "M-k") #'codex-sidebar-search)
    (define-key map (kbd "TAB") #'codex-sidebar-send-tab)
    (define-key map [backtab] #'codex-sidebar-send-backtab)
    (define-key map [S-left] codex-sidebar--question-key)
    (define-key map (kbd "<tab>") #'codex-sidebar-send-tab)
    (define-key map [S-tab] #'codex-sidebar-send-backtab)
    (define-key map [f18] #'codex-sidebar-open)
    (define-key map (kbd "C-c TAB") #'codex-sidebar-send-tab)
    (define-key map (kbd "C-c <tab>") #'codex-sidebar-send-tab)
    (dotimes (n 9)
      (define-key map (kbd (format "C-c %d" (1+ n))) #'codex-sidebar-select-tab))
    (define-key map (kbd "M-<up>") #'codex-sidebar-previous-message)
    (define-key map (kbd "M-<down>") #'codex-sidebar-next-message)
    (define-key map (kbd "C-<tab>") #'codex-sidebar-oldest-unread)
    (define-key map (kbd "C-c <up>") #'codex-sidebar-last-reply)
    (define-key map (kbd "C-c r") #'codex-sidebar-read-response)
    (define-key map (kbd "C-c <down>") #'codex-sidebar-bottom)
    (define-key map (kbd "C-c <left>") #'codex-sidebar-back)
    (define-key map (kbd "C-c <right>") #'codex-sidebar-forward)
    (define-key map (kbd "C-c !") #'codex-sidebar-last-notification)
    (define-key map (kbd "C-c w") #'codex-sidebar-close-tab)
    (define-key map (kbd "C-c C-v") #'codex-sidebar-attach-clipboard)
    (define-key map (kbd "C-c C-f") #'codex-sidebar-attach-file)
    (define-key map [codex-sidebar-previous] #'codex-sidebar-previous-tab)
    (define-key map (kbd "M-[") #'codex-sidebar-previous-tab)
    (define-key map (kbd "M-]") #'codex-sidebar-next-tab)
    (define-key map (kbd "C-]") #'codex-sidebar-next-tab)
    (define-key map (kbd "C-c ]") #'codex-sidebar-next-tab)
    (define-key map (kbd "C-c [") #'codex-sidebar-previous-tab)
    map))

(defconst codex-sidebar--panel-bindings
  (list (kbd "C-c C-s") #'codex-sidebar-open
        (kbd "C-c /") #'codex-sidebar-search
        (kbd "C-c ?") #'codex-sidebar-help
        (kbd "C-c C-b") #'codex-sidebar-fork
        (kbd "C-c C-p") #'codex-sidebar-previous-message
        (kbd "C-c C-n") #'codex-sidebar-next-message)
  "Portable panel keys, including for text terminals.")

(cl-loop for (key command) on codex-sidebar--panel-bindings by #'cddr
         do (define-key codex-sidebar-terminal-mode-map key command))

(dolist (key '("M-<up>" "M-<down>" "C-c C-p" "C-c C-n" "C-c C-b"
               "C-c <up>" "C-c <down>" "C-<tab>" "C-c w" "C-c !"
               "C-c <left>" "C-c <right>" "C-c [" "C-c ]" "M-[" "M-]"))
  (define-key codex-sidebar-response-mode-map (kbd key)
              (codex-sidebar--reader-navigation (lookup-key codex-sidebar-terminal-mode-map (kbd key)))))

(define-key codex-sidebar-terminal-mode-map (kbd "C-v") #'codex-sidebar-scroll-page-down)
(define-key codex-sidebar-terminal-mode-map (kbd "M-v") #'codex-sidebar-scroll-page-up)

(defconst codex-sidebar--native-bindings
  (list [down-mouse-1] #'codex-sidebar--mouse-press
        [down-mouse-2] #'ignore
        [mouse-1] #'codex-sidebar--mouse-click
        [drag-mouse-1] #'mouse-set-region
        [remap ghostel-open-link-at-click] #'codex-sidebar--mouse-click
        [remap ghostel-open-link-at-point] #'codex-sidebar-open-link
        (kbd "C-c C-o") #'codex-sidebar-open-link
        (kbd "C-/") #'codex-sidebar-open
        (kbd "C-t") #'codex-sidebar-read-response
        [f3] #'isearch-forward)
  "Use Emacs for navigation in both terminal and Evil maps.")

(cl-loop for (key binding) on codex-sidebar--native-bindings by #'cddr
         do (define-key codex-sidebar-terminal-mode-map key binding))
(define-key codex-sidebar-terminal-mode-map [left] codex-sidebar--empty-left-key)

(define-minor-mode codex-sidebar-terminal-mode
  "Show open thread tabs and provide Codex-specific terminal keys."
  :lighter nil
  (codex-sidebar--terminal-usage codex-sidebar-terminal-mode)
  (if codex-sidebar-terminal-mode
      (progn
        (setq-local mouse-drag-copy-region 'non-empty)
        (add-hook 'pre-command-hook #'codex-sidebar--before-visual -10 t)
        (add-hook 'evil-insert-state-entry-hook #'codex-sidebar--end-reading 10 t)
        (add-function :around (local 'filter-buffer-substring-function) #'codex-sidebar--copy-text)
        (add-hook 'window-buffer-change-functions #'codex-sidebar--remember-tab nil t)
        (add-hook 'window-selection-change-functions #'codex-sidebar--remember-tab nil t))
    (kill-local-variable 'mouse-drag-copy-region)
    (remove-hook 'pre-command-hook #'codex-sidebar--before-visual t)
    (remove-hook 'evil-insert-state-entry-hook #'codex-sidebar--end-reading t)
    (remove-function (local 'filter-buffer-substring-function) #'codex-sidebar--copy-text)
    (codex-sidebar--end-reading)
    (remove-hook 'window-selection-change-functions #'codex-sidebar--remember-tab t)
    (codex-sidebar--cancel-reply-jump)
    (codex-sidebar--reply-scroll-mode -1)
    (remove-hook 'window-buffer-change-functions #'codex-sidebar--remember-tab t))
  (cond
   ((and codex-sidebar-terminal-mode (not codex-sidebar--tab-order))
    (setq codex-sidebar--tab-order (cl-incf codex-sidebar--tab-counter)
          codex-sidebar--old-tab-line (cons tab-line-format tab-line-tabs-function))
    (setq-local tab-line-tabs-function #'codex-sidebar--tabs
                tab-line-format '(:eval (codex-sidebar--format-tabs))))
   ((and (not codex-sidebar-terminal-mode) codex-sidebar--tab-order)
    (setq-local tab-line-format (car codex-sidebar--old-tab-line)
                tab-line-tabs-function (cdr codex-sidebar--old-tab-line))
    (setq codex-sidebar--tab-order nil codex-sidebar--old-tab-line nil)))
  (when (bound-and-true-p evil-local-mode)
    (evil-normalize-keymaps))
  (force-mode-line-update t))

(defun codex-sidebar--decode-bracket (_map)
  "Decode a literal Ctrl-[ before Evil turns it into Escape.
Graphical Emacs reports a physical Escape as a distinct function key.
Keep Meta keys and terminal-frame escape sequences intact."
  (when (and (or (bound-and-true-p codex-sidebar-terminal-mode) codex-sidebar--reader-source)
             (display-graphic-p)
             (equal (vconcat (this-single-command-keys)) [27]))
    [codex-sidebar-previous]))

(defun codex-sidebar--live-key (command)
  "Use COMMAND only while live, leaving Evil's native motions in copy mode."
  (list 'menu-item "" command :filter
        (lambda (cmd) (unless (codex-sidebar--copying-p) cmd))))

(with-eval-after-load 'evil
  (advice-add 'evil-esc :before-until #'codex-sidebar--decode-bracket)
  (apply #'evil-define-minor-mode-key '(normal insert) 'codex-sidebar-terminal-mode
         codex-sidebar--panel-bindings)
  (apply #'evil-define-minor-mode-key '(normal insert visual) 'codex-sidebar-terminal-mode
         codex-sidebar--native-bindings)
  (evil-define-minor-mode-key 'insert 'codex-sidebar-terminal-mode
    [left] codex-sidebar--empty-left-key)
  (evil-define-minor-mode-key 'normal 'codex-sidebar--reader-source
    "gf" #'codex-sidebar-open-link
    [f3] #'isearch-forward
    (kbd "C-c C-o") #'codex-sidebar-open-link
    (kbd "C-/") #'codex-sidebar-open
    "i" #'codex-sidebar-response-insert
    "q" #'codex-sidebar-response-quit
    (kbd "TAB") #'org-cycle
    (kbd "<tab>") #'org-cycle
    "gt" (codex-sidebar--reader-navigation #'codex-sidebar-next-tab)
    "gT" (codex-sidebar--reader-navigation #'codex-sidebar-previous-tab)
    (kbd "<escape>") #'codex-sidebar-response-quit)
  (dolist (key '("M-<up>" "M-<down>" "C-c <up>" "C-c <down>"
                 "C-<tab>" "M-[" "M-]" "<codex-sidebar-previous>" "C-]" "C-c w"
                 "C-c <left>" "C-c <right>" "C-c !" "C-c [" "C-c ]"))
    (evil-define-minor-mode-key 'normal 'codex-sidebar--reader-source
      (kbd key) (codex-sidebar--reader-navigation
                 (lookup-key codex-sidebar-terminal-mode-map (kbd key)))))
  (evil-define-minor-mode-key '(normal visual) 'codex-sidebar--reader-source
    [f18] #'codex-sidebar-open
    ;; Use the same end position as the terminal, without Evil's extra
    ;; inclusive character at the end of a mouse selection.
    [drag-mouse-1] #'mouse-set-region
    (kbd "M-k") #'codex-sidebar-search
    (kbd "C-d") #'evil-scroll-down (kbd "C-u") #'evil-scroll-up
    (kbd "C-f") #'evil-scroll-page-down (kbd "C-b") #'evil-scroll-page-up)
  ;; Named minor-mode bindings precede terminal passthrough maps regardless
  ;; of whether evil-ghostel was autoloaded before or after the sidebar.
  (evil-define-minor-mode-key '(normal insert visual) 'codex-sidebar-terminal-mode
    [f18] #'codex-sidebar-open
    (kbd "M-k") #'codex-sidebar-search)
  (evil-define-minor-mode-key '(normal insert) 'codex-sidebar-terminal-mode
    (kbd "M-<up>") #'codex-sidebar-previous-message
    (kbd "M-<down>") #'codex-sidebar-next-message
    (kbd "C-<tab>") #'codex-sidebar-oldest-unread
    (kbd "C-c <up>") #'codex-sidebar-last-reply
    (kbd "C-c r") #'codex-sidebar-read-response
    (kbd "C-c <down>") #'codex-sidebar-bottom
    (kbd "C-c <left>") #'codex-sidebar-back
    (kbd "C-c <right>") #'codex-sidebar-forward
    (kbd "C-c !") #'codex-sidebar-last-notification
    (kbd "C-c w") #'codex-sidebar-close-tab
    [codex-sidebar-previous] #'codex-sidebar-previous-tab
    (kbd "M-[") #'codex-sidebar-previous-tab
    (kbd "M-]") #'codex-sidebar-next-tab
    (kbd "C-]") #'codex-sidebar-next-tab
    (kbd "TAB") #'codex-sidebar-send-tab
    [backtab] #'codex-sidebar-send-backtab
    [S-left] codex-sidebar--question-key
    (kbd "<tab>") #'codex-sidebar-send-tab
    [S-tab] #'codex-sidebar-send-backtab
    (kbd "C-y") (codex-sidebar--live-key #'codex-sidebar-scroll-line-up)
    (kbd "C-e") (codex-sidebar--live-key #'codex-sidebar-scroll-line-down)
    (kbd "C-u") (codex-sidebar--live-key #'codex-sidebar-scroll-up)
    (kbd "C-d") (codex-sidebar--live-key #'codex-sidebar-scroll-down))
  (evil-define-minor-mode-key '(normal insert) 'codex-sidebar--reply-scroll-mode
    (kbd "<escape>") #'codex-sidebar-read-response
    "j" #'codex-sidebar-scroll-line-down
    "k" #'codex-sidebar-scroll-line-up)
  ;; A streaming redraw moves the terminal cursor.  In normal state
  ;; navigate the transcript itself, independently of reply jumps.
  (evil-define-minor-mode-key 'normal 'codex-sidebar-terminal-mode
    "gf" #'codex-sidebar-open-link
    "gr" #'codex-sidebar-read-response
    "q" '(menu-item "" codex-sidebar--end-reading :filter
          (lambda (cmd) (and (codex-sidebar--copying-p) cmd)))
    (kbd "<escape>") '(menu-item "" codex-sidebar--end-reading :filter
                       (lambda (cmd) (and (codex-sidebar--copying-p) cmd)))
    "j" (codex-sidebar--live-key #'codex-sidebar-scroll-line-down)
    "k" (codex-sidebar--live-key #'codex-sidebar-scroll-line-up)
    "gg" (codex-sidebar--live-key #'codex-sidebar-top)
    "G" (codex-sidebar--live-key #'codex-sidebar-bottom)
    (kbd "C-b") (codex-sidebar--live-key #'codex-sidebar-scroll-page-up)
    (kbd "C-f") (codex-sidebar--live-key #'codex-sidebar-scroll-page-down)
    "gt" #'codex-sidebar-next-tab
    "gT" #'codex-sidebar-previous-tab))

;;; Local UI for remote threads

(defvar-local codex-sidebar--relay nil
  "Private Unix socket serving this terminal's local Codex UI.")

(defun codex-sidebar--relay-closed (process _event)
  "Close both ends of one UI connection when either PROCESS exits."
  (unless (process-live-p process)
    (when-let* ((listener (process-get process 'codex-listener)))
      (process-put listener 'codex-clients (delq process (process-get listener 'codex-clients))))
    (when-let* ((peer (process-get process 'codex-peer)))
      (process-put process 'codex-peer nil)
      (when (process-live-p peer) (delete-process peer)))))

(defun codex-sidebar--relay-bytes (process bytes)
  "Pass opaque app-server BYTES from PROCESS to its peer."
  (let ((peer (process-get process 'codex-peer)))
    (if (process-live-p peer)
        (condition-case nil
            (process-send-string peer bytes)
          (error (delete-process process)))
      (delete-process process))))

(defun codex-sidebar--relay-accept (profile listener client _message)
  "Connect CLIENT on LISTENER to PROFILE's existing Codex daemon.
Use a separate binary SSH channel for each connection, including
reconnects.  Only the local Codex CLI handles terminal input and redraws."
  (let ((default-directory (expand-file-name "~/")))
    (condition-case err
        (let ((ssh (make-process
                    :name "codex-sidebar-ui-ssh" :buffer nil :noquery t
                    :command (codex-sidebar--ssh-proxy-command profile)
                    :stderr (get-buffer-create (format "*Codex SSH %s log*" (car profile)))
                    :coding 'binary :connection-type 'pipe
                    :filter #'codex-sidebar--relay-bytes :sentinel #'codex-sidebar--relay-closed)))
          (process-put client 'codex-listener listener)
          (process-put listener 'codex-clients (cons client (process-get listener 'codex-clients)))
          (process-put client 'codex-peer ssh)
          (process-put ssh 'codex-peer client))
      (error
       (delete-process client)
       (message "Codex SSH (%s): %s" (car profile) (error-message-string err))))))

(defun codex-sidebar--start-relay (profile)
  "Listen for one terminal's Codex UI in a private local directory."
  (let* ((default-directory (expand-file-name "~/"))
         (dir (make-temp-file "codex-ui-" t))
         (socket (expand-file-name "ui.sock" dir))
         listener)
    (unwind-protect
        (progn
          (setq listener
                (make-network-process
                 :name "codex-sidebar-ui" :family 'local :service socket :server t
                 :buffer nil :coding 'binary :noquery t
                 :filter #'codex-sidebar--relay-bytes :sentinel #'codex-sidebar--relay-closed
                 :log (apply-partially #'codex-sidebar--relay-accept profile)))
          (process-put listener 'codex-socket socket)
          listener)
      (unless listener
        (when (file-exists-p socket) (delete-file socket))
        (delete-directory dir)))))

(defun codex-sidebar--stop-relay (listener)
  "Release LISTENER, its SSH connections and its private directory."
  (when-let* ((listener) (socket (process-get listener 'codex-socket)))
    (process-put listener 'codex-socket nil)
    (when (process-live-p listener) (delete-process listener))
    (dolist (client (copy-sequence (process-get listener 'codex-clients)))
      (when (process-live-p client) (delete-process client)))
    (ignore-errors (delete-file socket))
    (ignore-errors (delete-directory (file-name-directory socket)))))

(defun codex-sidebar--stop-relays ()
  "Close any remaining UI sockets on Emacs shutdown."
  (dolist (process (process-list))
    ;; Emacs copies the listener's process properties to accepted clients.
    (when (and (eq (process-status process) 'listen) (process-get process 'codex-socket))
      (codex-sidebar--stop-relay process)))
  (codex-sidebar--clear-ssh-controls))

(add-hook 'kill-emacs-hook #'codex-sidebar--stop-relays)

(defun codex-sidebar--terminal-exit (buffer _event)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (codex-sidebar--stop-relay codex-sidebar--relay)
      (setq codex-sidebar--relay nil)
      (let ((profile (car-safe codex-sidebar-thread-id)))
        (setq codex-sidebar--starting
              (delete (codex-sidebar--key profile codex-sidebar-project-root) codex-sidebar--starting))
        (codex-sidebar--schedule-refresh profile)))))

(defun codex-sidebar--terminal-sentinel (process event)
  ;; vterm's sentinel reads buffer-local settings, but can be called with an
  ;; unrelated buffer current.  Honor the Codex terminal's exit cleanup setting.
  (when-let* ((buffer (process-buffer process)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer (vterm--sentinel process event)))))

(defun codex-sidebar-register-project (directory)
  "If Projectile is loaded, register DIRECTORY's enclosing Git repository.
Ordinary directories are left alone.  A Git worktree's .git file also
counts as a repository, and Projectile's ignored projects are respected."
  (when (and (featurep 'projectile) (not (file-remote-p directory)))
    (when-let* ((root (locate-dominating-file directory ".git")))
      (projectile-add-known-project (codex-sidebar--directory root)))))

(defun codex-sidebar--start-vterm (args)
  "Run Codex with ARGS in the current buffer via vterm."
  (unless (require 'vterm nil t)
    (user-error "Install vterm or set codex-sidebar-terminal-backend to ghostel"))
  (let ((vterm-shell (mapconcat #'shell-quote-argument
                                (cons codex-sidebar-executable args) " "))
        (vterm-exit-functions (cons #'codex-sidebar--terminal-exit vterm-exit-functions))
        (vterm-kill-buffer-on-exit t)
        (vterm-buffer-name-string nil))
    (vterm-mode)
    (setq-local vterm-kill-buffer-on-exit t
                vterm-buffer-name-string nil
                vterm-eval-cmds nil
                vterm-enable-manipulate-selection-data-by-osc52 nil)
    (add-hook 'vterm-exit-functions #'codex-sidebar--terminal-exit nil t)
    (set-process-sentinel (get-buffer-process (current-buffer))
                          #'codex-sidebar--terminal-sentinel)))

(defun codex-sidebar--start-ghostel (args)
  "Run Codex with literal ARGS in the current buffer via libghostty-vt."
  (unless (and (require 'ghostel nil t) (fboundp 'ghostel-exec))
    (user-error "Install Ghostel with ghostel-exec or select the vterm backend"))
  ;; Ghostel owns the native PTY event pipe and its sentinel.
  (ghostel-exec (current-buffer) codex-sidebar-executable args)
  (setq-local ghostel-kill-buffer-on-exit t
              ghostel-buffer-name-function nil
              ghostel-eval-cmds nil
              ghostel-enable-osc52 nil)
  (add-hook 'ghostel-exit-functions #'codex-sidebar--terminal-exit nil t))

(defun codex-sidebar--forget-terminal ()
  "Forget a manually killed terminal, including a pending new thread."
  (when (eq (gethash codex-sidebar-thread-id codex-sidebar--terminals)
            (current-buffer))
    (remhash codex-sidebar-thread-id codex-sidebar--activities)
    (remhash codex-sidebar-thread-id codex-sidebar--terminals)
    (unless (get-buffer "*Codex*") (codex-sidebar--stop-poll))
    (codex-sidebar--terminal-exit (current-buffer) nil)))

(defun codex-sidebar--terminal-command (thread root fresh relay)
  "Build the CLI argv for THREAD in ROOT, starting a new thread if FRESH.
RELAY is the local UI socket for an SSH thread.  Never use the local
server, local project flags or a local working directory for a remote root."
  (let* ((profile (gethash :remote thread))
         (endpoint (cond (relay (concat "unix://" (process-get relay 'codex-socket)))
                         (profile "unix://")
                         (t codex-sidebar-remote-endpoint)))
         (args (append (unless fresh '("resume")) (list "--cd" root)
                       (when endpoint (list "--remote" endpoint))
                       (unless codex-sidebar-cli-workspace '("--disable" "tui_workspace"))
                       (unless profile codex-sidebar-cli-arguments)
                       (unless fresh (list (gethash "id" thread))))))
    (if (and profile (not relay)) (codex-sidebar--ssh-command profile args t)
      (cons codex-sidebar-executable args))))

(defun codex-sidebar--launch (thread root fresh)
  "Display and start THREAD in ROOT, omitting resume for a FRESH thread."
  (let* ((id (gethash "id" thread))
         (profile (gethash :remote thread))
         (layout (current-window-configuration))
         (buffer (generate-new-buffer
                  (format "*codex %s %.8s*"
                          (or (car profile) (file-name-nondirectory (directory-file-name root))) id)))
         relay started)
    (unwind-protect
        (progn
          (when (codex-sidebar--local-ui-p profile)
            (setq relay (codex-sidebar--start-relay profile)))
          (let ((command (codex-sidebar--terminal-command thread root fresh relay)))
            (unless (executable-find (car command))
              (user-error "Cannot find %s" (car command)))
            ;; Both terminal emulators size the PTY from the displayed window.
            (pop-to-buffer buffer '((display-buffer-use-some-window display-buffer-pop-up-window)))
            (setq default-directory (if profile (expand-file-name "~/") root))
            (let ((codex-sidebar-executable (car command)))
              (pcase codex-sidebar-terminal-backend
                ('ghostel (codex-sidebar--start-ghostel (cdr command)))
                ('vterm (codex-sidebar--start-vterm (cdr command)))
                (_ (user-error "Unknown Codex terminal backend: %s" codex-sidebar-terminal-backend)))))
          ;; The server may have assigned a real ID while the terminal started.
          (setq-local codex-sidebar-thread-id (codex-sidebar--thread-key thread)
                      codex-sidebar--relay relay
                      codex-sidebar-project-root root)
          (add-hook 'kill-buffer-hook #'codex-sidebar--forget-terminal nil t)
          (puthash codex-sidebar-thread-id buffer codex-sidebar--terminals)
          (setq started t)
          (codex-sidebar-terminal-mode 1)
          (codex-sidebar--observe-activity)
          (codex-sidebar--start-poll)
          (run-hooks 'codex-sidebar-terminal-hook))
      (unless started
        (codex-sidebar--stop-relay relay)
        (when (buffer-live-p buffer) (kill-buffer buffer))
        (set-window-configuration layout)))))

(defun codex-sidebar--open-thread (thread &optional fresh)
  "Show THREAD's live terminal, or open it with the configured backend.
If FRESH, start a new thread."
  (let* ((id (codex-sidebar--thread-key thread))
         (profile (gethash :remote thread))
         (root (codex-sidebar--thread-root thread))
         (existing (codex-sidebar--live-buffer id)))
    (if existing
        (pop-to-buffer existing '((display-buffer-use-some-window display-buffer-pop-up-window)))
      (if profile
          (progn
            (unless (and (member profile codex-sidebar-remotes) (codex-sidebar--ssh-ready-p profile))
              (user-error "Connect to %s first" (car profile)))
            (codex-sidebar--check-remote-root root))
        (unless (and root (file-directory-p root))
          (user-error "Thread directory no longer exists: %s" root)))
      (when-let* ((old (gethash id codex-sidebar--terminals)))
        (when (buffer-live-p old) (kill-buffer old)))
      (codex-sidebar--launch thread root fresh))
    (codex-sidebar--remember-tab (selected-window))
    (unless profile (run-hook-with-args 'codex-sidebar-project-open-hook root))
    (codex-sidebar--render)))

(defun codex-sidebar--check-remote-root (root)
  (unless (and (stringp root) (string-prefix-p "/" root)
               (not (string-match-p "[[:cntrl:]]" root)))
    (user-error "Choose an absolute remote directory")))

(defun codex-sidebar-new-chat (&optional root profile)
  "Start a new CLI thread in ROOT, optionally on SSH PROFILE."
  (interactive)
  (if profile
      (codex-sidebar--check-remote-root root)
    (setq root (or root codex-sidebar--selected))
    (unless (and root (file-directory-p root)) (user-error "Select an existing project first"))
    (setq root (codex-sidebar--directory root)))
  (let ((key (codex-sidebar--key profile root)))
    (when (member key codex-sidebar--starting) (user-error "Codex is still starting for this project"))
    (push key codex-sidebar--starting)
    (codex-sidebar--request-for
     profile
     ;; Ensure our subscription is initialized before the CLI announces its thread.
     "thread/loaded/list" (make-hash-table :test #'equal)
     (lambda (_result)
       (let ((thread (make-hash-table :test #'equal)))
         (when profile (puthash :remote profile thread))
         (puthash "cwd" root thread)
         (puthash "createdAt" (floor (float-time)) thread)
         (puthash "id" (format "pending:%s:%s" (float-time) (cl-incf codex-sidebar--sequence)) thread)
         (push thread codex-sidebar--drafts)
         (codex-sidebar--set-history profile (cons thread (codex-sidebar--history profile)))
         (condition-case err
             (codex-sidebar--open-thread thread t)
           ((error quit)
            (unless (codex-sidebar--live-buffer (codex-sidebar--thread-key thread))
              (setq codex-sidebar--starting (delete key codex-sidebar--starting)
                    codex-sidebar--drafts (delq thread codex-sidebar--drafts))
              (codex-sidebar--set-history profile (delq thread (codex-sidebar--history profile))))
            (signal (car err) (cdr err))))))
     (lambda (error-text)
       (setq codex-sidebar--starting (delete key codex-sidebar--starting))
       (if profile (codex-sidebar--ssh-error profile error-text) (codex-sidebar--error error-text))))))

(defun codex-sidebar--read-chat (show-ids)
  "Offer thread titles and directories in history order, with IDs if SHOW-IDS."
  (let* ((counts (make-hash-table :test #'equal))
         (codex-sidebar--directory-cache (make-hash-table :test #'equal))
         (candidates
          (mapcar (lambda (thread)
                    (let* ((root (codex-sidebar--thread-root thread))
                           (profile (gethash :remote thread))
                           (label (format "%s  [%s]" (codex-sidebar--title thread)
                                          (if profile (concat (car profile) " · " root)
                                            (if root (abbreviate-file-name root)
                                              "unknown directory")))))
                      (cl-incf (gethash label counts 0))
                      (cons label thread)))
                  (codex-sidebar--all-threads)))
         (completion-extra-properties '(:display-sort-function identity
                                        :cycle-sort-function identity)))
    (dolist (pair candidates)
      (when (or show-ids (> (gethash (car pair) counts) 1))
        (setcar pair (concat (car pair) "  " (gethash "id" (cdr pair))))))
    (if (null candidates)
        (message "No saved Codex threads")
      (let ((choice (completing-read "Open conversation: " candidates nil t)))
        (when-let* ((thread (cdr (assoc choice candidates))))
          ;; Keep the reader intact on cancellation.  Confirmed choices
          ;; should switch tabs in the same panel, even with other splits.
          (when codex-sidebar--reader-source (codex-sidebar-response-quit))
          (let ((display-buffer-overriding-action
                 (if codex-sidebar-terminal-mode
                     '((display-buffer-same-window))
                   display-buffer-overriding-action)))
            (codex-sidebar--open-thread thread)))))))

;;;###autoload
(defun codex-sidebar-search (&optional show-ids)
  "Find a thread by title or project, even before opening the sidebar.
With prefix SHOW-IDS, include full IDs for all threads, not just duplicates."
  (interactive "P")
  (if (codex-sidebar--all-threads)
      (codex-sidebar--read-chat show-ids)
    (let ((window (selected-window))
          (buffer (window-buffer)))
      (message "Loading Codex threads…")
      (codex-sidebar-refresh
       (lambda ()
         ;; Don't enter the minibuffer in a process filter or steal focus
         ;; if the user moved elsewhere while waiting for the first page.
         (run-at-time 0 nil
                      (lambda ()
                        (when (and (eq window (selected-window))
                                   (eq buffer (window-buffer))
                                   (not (active-minibuffer-window)))
                          (codex-sidebar--read-chat show-ids)))))))))

(defvar codex-sidebar--last-archive nil
  "Last successfully archived thread, for one-step undo.")

(defun codex-sidebar--saved-thread ()
  (let* ((thread (plist-get (codex-sidebar--entry) :thread))
         (id (codex-sidebar--get thread "id")))
    (unless id (user-error "Choose a thread"))
    (when (or (string-prefix-p "pending:" id) (memq thread codex-sidebar--drafts))
      (user-error "Send the first message before changing this thread"))
    thread))

(defun codex-sidebar--pin-section (profile callback &optional cursor)
  "Find the server's Pinned section, creating it only after the last page."
  (codex-sidebar--request-for profile
   "threadSection/list" `((cursor . ,cursor) (limit . 100))
   (lambda (result)
     (let ((section (cl-find "Pinned" (gethash "data" result)
                             :key (lambda (item) (gethash "name" item)) :test #'equal))
           (next (gethash "nextCursor" result)))
       (cond (section (funcall callback section))
             (next (codex-sidebar--pin-section profile callback next))
             (t (codex-sidebar--request-for profile
                 "threadSection/create" '((name . "Pinned"))
                 (lambda (reply) (funcall callback (gethash "section" reply))))))))))

(defun codex-sidebar-toggle-pin ()
  "Move the selected thread into or out of the server's Pinned section."
  (interactive)
  (let* ((thread (codex-sidebar--saved-thread))
         (id (gethash "id" thread))
         (old (codex-sidebar--get (gethash "section" thread) "name"))
         (unpin (codex-sidebar--pinned-p thread))
         (move (lambda (section)
                 (let ((target (codex-sidebar--get section "id")))
                   (unless (or target unpin) (user-error "Missing Pinned section ID"))
                   (codex-sidebar--request-for (gethash :remote thread)
                    "thread/section/move" `((threadId . ,id) (sectionId . ,target))
                    (lambda (_reply)
                      (puthash "section" section thread)
                      (codex-sidebar--refresh-for (gethash :remote thread))))))))
    (cond (unpin (funcall move nil))
          ((or (not old) (yes-or-no-p (format "Move from %s to Pinned? " old)))
           (codex-sidebar--pin-section (gethash :remote thread) move)))))

(defun codex-sidebar--fork-title (thread)
  "Suggest a distinct title for a new branch of THREAD."
  (let* ((base (unless (string-blank-p (or (gethash "name" thread) ""))
                 (replace-regexp-in-string (rx string-start "Fork " (+ digit) " — ")
                                           "" (codex-sidebar--base-title thread))))
         (titles (mapcar #'codex-sidebar--base-title (codex-sidebar--history (gethash :remote thread)))))
    (cl-loop for n from 1 for title = (concat (format "Fork %d" n) (and base (concat " — " base)))
             unless (member title titles) return title)))

(defun codex-sidebar--fork-thread (parent title ready)
  "Create a fork of PARENT, save TITLE on the child, then call READY."
  (let ((profile (gethash :remote parent)) (source (gethash "id" parent)))
    (codex-sidebar--request-for
     profile "thread/fork"
     `((threadId . ,source) (excludeTurns . t) (deferGoalContinuation . t))
     (lambda (reply)
       (let* ((child (gethash "thread" reply))
              (id (codex-sidebar--get child "id")))
         (if (or (not (stringp id)) (string-empty-p id) (equal source id))
             (message "Codex did not return a new thread ID")
           (when profile (puthash :remote profile child))
           ;; The terminal owns the conversation.  Release the metadata
           ;; client's subscription even if the rename fails.
           (codex-sidebar--request-for profile "thread/unsubscribe" `((threadId . ,id)) #'ignore #'ignore)
           (cl-labels ((finish ()
                         (codex-sidebar--set-history
                          profile (cons child (cl-remove id (codex-sidebar--history profile)
                                                         :key (lambda (th) (gethash "id" th))
                                                         :test #'equal)))
                         (codex-sidebar--schedule-render)
                         (funcall ready child)))
             (codex-sidebar--request-for
              profile "thread/name/set" `((threadId . ,id) (name . ,title))
              (lambda (_) (puthash "name" title child) (finish))
              (lambda (reason)
                (finish)
                (message "Fork created. Rename it with e in the sidebar (%s)" reason))))))))))

(defun codex-sidebar-fork ()
  "Fork the selected saved thread into a separately named tab."
  (interactive)
  (let* ((window (selected-window)) (buffer (current-buffer))
         (parent (if (derived-mode-p 'codex-sidebar-mode)
                     (codex-sidebar--saved-thread)
                   (cl-find codex-sidebar-thread-id (codex-sidebar--history (car-safe codex-sidebar-thread-id))
                            :key #'codex-sidebar--thread-key :test #'equal))))
    (unless (and parent (not (string-prefix-p "pending:" (gethash "id" parent)))
                 (not (memq parent codex-sidebar--drafts)))
      (user-error "Choose a saved thread to fork"))
    (let* ((suggestion (codex-sidebar--fork-title parent))
           (title (string-trim (read-string (format-prompt "Fork title" suggestion) nil nil suggestion))))
      (when (or (string-empty-p title) (equal title (codex-sidebar--base-title parent)))
        (user-error "Choose a distinct title for the fork"))
      (codex-sidebar--fork-thread
       parent title
       (lambda (child)
         (run-at-time 0 nil
                      (lambda ()
                        (if (and (eq window (selected-window)) (eq buffer (window-buffer window))
                                 (not (active-minibuffer-window)))
                            (codex-sidebar--open-thread child)
                          (message "Fork ready in the sidebar")))))))))

(defun codex-sidebar-rename-chat ()
  "Rename the saved thread on the current line."
  (interactive)
  (let* ((thread (codex-sidebar--saved-thread))
         (name (string-trim (read-string "Thread title: " (codex-sidebar--base-title thread)))))
    (when (string-empty-p name) (user-error "Title cannot be empty"))
    (codex-sidebar--request-for (gethash :remote thread)
     "thread/name/set" `((threadId . ,(gethash "id" thread)) (name . ,name))
     (lambda (_result)
       (puthash "name" name thread)
       (codex-sidebar--label-duplicates (codex-sidebar--history (gethash :remote thread)))
       (codex-sidebar--render)))))

(defun codex-sidebar-archive-chat ()
  "Archive the selected thread after confirmation."
  (interactive)
  (let ((thread (codex-sidebar--saved-thread)))
    (when (codex-sidebar--live-buffer (codex-sidebar--thread-key thread))
      (user-error "Close this thread's terminal before archiving"))
    (when (memq (codex-sidebar--activity thread) '(working approval input))
      (user-error "Wait for the current turn to finish before archiving"))
    (when (yes-or-no-p (format "Archive %s? " (codex-sidebar--title thread)))
      (codex-sidebar--request-for (gethash :remote thread)
       "thread/archive" `((threadId . ,(gethash "id" thread)))
       (lambda (_result)
         (setq codex-sidebar--last-archive thread)
         (codex-sidebar--refresh-for (gethash :remote thread))
         (message "Archived thread. Press u in the sidebar to restore it."))))))

(defun codex-sidebar-undo-archive ()
  "Restore the last thread archived from this sidebar."
  (interactive)
  (let ((thread codex-sidebar--last-archive))
    (unless thread (user-error "No recent archive to undo"))
    (codex-sidebar--request-for (gethash :remote thread)
     "thread/unarchive" `((threadId . ,(gethash "id" thread)))
     (lambda (_result)
       (when (eq thread codex-sidebar--last-archive)
         (setq codex-sidebar--last-archive nil))
       (codex-sidebar--refresh-for (gethash :remote thread))
       (message "Restored %s" (codex-sidebar--title thread))))))

;;;###autoload
(defun codex-sidebar-help ()
  "Show the workflow and keys for the current editing style."
  (interactive)
  (with-help-window "*Codex sidebar keys*"
    (princ "Open with M-x codex-sidebar-open.  Press / to find a thread or n to start.\n\n")
    (princ "Across panels\n  C-c C-s       Switch between sidebar and original panel\n")
    (princ "  C-c /         Search titles, projects and connected hosts\n")
    (princ "  C-c ?         Show this guide\n\n")
    (princ "Sidebar\n  C-n / C-p     Next / previous row (also ↓ / ↑)\n")
    (princ "  ← / →         Parent or fold / enter or open\n")
    (princ "  C-v / M-v     Page down / up      { / }  Previous / next group\n")
    (princ "  RET / TAB     Open / fold or expand\n")
    (princ "  n / P / F     New thread / choose project / fork selected thread\n")
    (princ "  p / e / s     Pin / rename / change sort order\n")
    (princ "  d / u         Archive after confirmation / undo archive\n")
    (princ "  RET / x       Connect / disconnect on an SSH host\n")
    (princ "  ! / q         Last notification / hide sidebar\n\n")
    (princ "Live thread\n  C-c [ / ]     Previous / next tab     C-c w  Close tab, keep history\n")
    (princ "  C-c ← / →     Back / forward          C-c !  Last notification\n")
    (princ "  C-Tab         Oldest unread           C-c C-b  Fork into a new tab\n")
    (princ "  C-c C-p / C-n Previous / next message (also M-↑ / M-↓)\n")
    (princ "  C-c ↑ / ↓     Latest reply / live prompt\n")
    (princ "  C-c r         Read the selected message or latest reply\n")
    (princ "  C-c C-o       Open a link             C-c C-f  Attach a local file\n")
    (princ "  Shift-Tab     Answer queued questions at the ⇧← hint\n\n")
    (princ "Org reader\n  C-SPC / M-w   Mark / copy selection   w  Copy the response\n")
    (princ "  C-s           Search                  q  Return to the terminal\n")
    (when (featurep 'evil)
      (princ "\nEvil\n  j/k  Lines    C-d/C-u  Half pages    C-f/C-b  Pages    gg/G  Ends\n")
      (princ "  gr   Read in a thread or refresh in the sidebar     gf  Open link\n")
      (princ "  v/V  Select   y  Copy   i  Resume typing   Esc after a jump  Read\n"))))

(defvar codex-sidebar-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "M-k") #'codex-sidebar-search)
    (define-key map [f18] #'codex-sidebar-return-to-panel)
    (define-key map (kbd "RET") #'codex-sidebar-activate)
    (define-key map (kbd "TAB") #'codex-sidebar-toggle-project)
    (define-key map (kbd "n") #'codex-sidebar-compose)
    (define-key map (kbd "s") #'codex-sidebar-toggle-sort)
    (define-key map (kbd "<tab>") #'codex-sidebar-toggle-project)
    (define-key map (kbd "g") #'codex-sidebar-refresh)
    (define-key map (kbd "!") #'codex-sidebar-last-notification)
    (define-key map (kbd "C-<tab>") #'codex-sidebar-oldest-unread)
    (define-key map (kbd "x") #'codex-sidebar-disconnect)
    (define-key map (kbd "p") #'codex-sidebar-toggle-pin)
    (define-key map (kbd "P") #'codex-sidebar-select-project)
    (define-key map (kbd "e") #'codex-sidebar-rename-chat)
    (define-key map (kbd "d") #'codex-sidebar-archive-chat)
    (define-key map (kbd "u") #'codex-sidebar-undo-archive)
    (define-key map (kbd "?") #'codex-sidebar-help)
    (define-key map (kbd "/") #'codex-sidebar-search)
    (define-key map (kbd "r") #'codex-sidebar-rename-chat)
    (define-key map (kbd "a") #'codex-sidebar-archive-chat)
    (define-key map [mouse-1] (lambda (event) (interactive "e") (mouse-set-point event) (codex-sidebar-activate)))
    map))

(defconst codex-sidebar--list-bindings
  (list [down] #'codex-sidebar-next-entry [up] #'codex-sidebar-previous-entry
        [next] #'codex-sidebar-list-page-down [prior] #'codex-sidebar-list-page-up
        [home] #'codex-sidebar-first-entry [end] #'codex-sidebar-last-entry
        "}" #'codex-sidebar-next-section "{" #'codex-sidebar-previous-section))

(cl-loop for (key command) on codex-sidebar--list-bindings by #'cddr
         do (define-key codex-sidebar-mode-map key command))

(dolist (binding '(("C-n" . codex-sidebar-next-entry) ("C-p" . codex-sidebar-previous-entry)
                   ("C-v" . codex-sidebar-list-page-down) ("M-v" . codex-sidebar-list-page-up)
                   ("SPC" . codex-sidebar-list-page-down) ("DEL" . codex-sidebar-list-page-up)
                   ("M-<" . codex-sidebar-first-entry) ("M->" . codex-sidebar-last-entry)
                   ("<left>" . codex-sidebar-parent) ("<right>" . codex-sidebar-expand-or-open)
                   ("C-c C-s" . codex-sidebar-return-to-panel) ("C-c /" . codex-sidebar-search)
                   ("C-c ?" . codex-sidebar-help) ("F" . codex-sidebar-fork)
                   ("C-c C-b" . codex-sidebar-fork)))
  (define-key codex-sidebar-mode-map (kbd (car binding)) (cdr binding)))

(defun codex-sidebar--setup-list-scrolling ()
  "Use sidebar row scrolling with the user's native mouse wheel settings."
  (setq-local scroll-conservatively 101
              scroll-margin 0
              mwheel-scroll-up-function #'codex-sidebar-list-scroll-down
              mwheel-scroll-down-function #'codex-sidebar-list-scroll-up))

(define-derived-mode codex-sidebar-mode special-mode "Codex"
  "Navigate pinned and recent threads and browse Codex projects."
  (codex-sidebar--setup-list-scrolling)
  (hl-line-mode 1)
  (setq-local truncate-lines t cursor-type 'box
              mode-line-format '("%e" (:eval (codex-sidebar--usage-mode-line)))))

;; The menu is local to each panel.  Keep it usable without a modifier
;; convention, function keys, or an external keyboard remapper.
(dolist (map (list codex-sidebar-mode-map codex-sidebar-terminal-mode-map
                   codex-sidebar-response-mode-map))
  (define-key map [menu-bar codex-sidebar]
              (cons "Codex"
                    (easy-menu-create-menu
                     "Codex"
                     (append
                      '(["Find Conversation…" codex-sidebar-search t])
                      (cond
                       ((eq map codex-sidebar-mode-map)
                        '(["New Thread…" codex-sidebar-compose t]
                          ["Choose Project…" codex-sidebar-select-project t]
                          ["Fork Thread…" codex-sidebar-fork (eq (plist-get (codex-sidebar--entry) :kind) 'thread)]
                          ["Refresh" codex-sidebar-refresh t]
                          ["Return to Panel" codex-sidebar-return-to-panel t]))
                       ((eq map codex-sidebar-terminal-mode-map)
                        '(["Show Sidebar" codex-sidebar-open t]
                          ["Fork Thread…" codex-sidebar-fork t]
                          ["Read Response" codex-sidebar-read-response t]
                          ["Attach File…" codex-sidebar-attach-file (not (consp codex-sidebar-thread-id))]
                          ["Close Tab" codex-sidebar-close-tab t]))
                       (t '(["Show Sidebar" codex-sidebar-open t]
                            ["Copy Response or Region" codex-sidebar-copy-response t]
                            ["Return to Thread" codex-sidebar-response-quit t])))
                      '("--" ["Keyboard Shortcuts" codex-sidebar-help t]))))))

;; Give Evil a local prefix map for g.  Overriding the whole special-mode
;; map would mask gg and other motion keys, including Doom's leader.
(with-eval-after-load 'evil
  (evil-set-initial-state 'codex-sidebar-mode 'motion)
  (apply #'evil-define-key* 'motion codex-sidebar-mode-map codex-sidebar--list-bindings)
  (evil-define-key* 'motion codex-sidebar-mode-map
    (kbd "C-e") #'codex-sidebar-list-scroll-down
    (kbd "C-y") #'codex-sidebar-list-scroll-up
    (kbd "C-d") #'codex-sidebar-list-half-down
    (kbd "C-u") #'codex-sidebar-list-half-up
    (kbd "C-f") #'codex-sidebar-list-page-down
    (kbd "C-b") #'codex-sidebar-list-page-up
    (kbd "M-k") #'codex-sidebar-search
    "j" #'codex-sidebar-next-entry
    "k" #'codex-sidebar-previous-entry
    "h" #'codex-sidebar-parent
    "l" #'codex-sidebar-expand-or-open
    "gg" #'codex-sidebar-first-entry
    "G" #'codex-sidebar-last-entry
    "gr" #'codex-sidebar-refresh
    "q" #'quit-window
    [f18] #'codex-sidebar-return-to-panel
    (kbd "RET") #'codex-sidebar-activate
    (kbd "TAB") #'codex-sidebar-toggle-project
    (kbd "<tab>") #'codex-sidebar-toggle-project
    "n" #'codex-sidebar-compose
    "F" #'codex-sidebar-fork
    (kbd "C-c C-b") #'codex-sidebar-fork
    (kbd "C-c C-s") #'codex-sidebar-return-to-panel
    "s" #'codex-sidebar-toggle-sort
    "!" #'codex-sidebar-last-notification
    (kbd "C-<tab>") #'codex-sidebar-oldest-unread
    "x" #'codex-sidebar-disconnect
    "p" #'codex-sidebar-toggle-pin
    "P" #'codex-sidebar-select-project
    "e" #'codex-sidebar-rename-chat
    "d" #'codex-sidebar-archive-chat
    "u" #'codex-sidebar-undo-archive
    "?" #'codex-sidebar-help
    "/" #'codex-sidebar-search
    "r" #'codex-sidebar-rename-chat
    "a" #'codex-sidebar-archive-chat))

(provide 'codex-sidebar)
;;; codex-sidebar.el ends here
