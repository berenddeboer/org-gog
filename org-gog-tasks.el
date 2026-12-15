;;; org-gog-tasks.el --- Move Google Tasks into Org -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "29.1"))

;;; Commentary:
;; Configure the Google desktop client, account, list and file, then run
;; `org-gog-tasks-authorize' and `org-gog-tasks-import'.

;;; Code:
(require 'org)
(require 'json)
(require 'plstore)
(require 'url-http)
(require 'cl-lib)
(require 'subr-x)

(defgroup org-gog-tasks nil "Google Tasks inbox import." :group 'org)
(defcustom org-gog-tasks-account nil "Google email address." :type '(choice (const nil) string))
(defcustom org-gog-tasks-list "Process Focus" "Exact list title." :type 'string)
(defcustom org-gog-tasks-file nil "Destination Org file." :type '(choice (const nil) file))
(defcustom org-gog-tasks-client-file nil "Desktop OAuth client JSON." :type '(choice (const nil) file))
(defcustom org-gog-tasks-interval 900 "Seconds between imports." :type 'natnum)

(defvar url-http-response-status)
(defvar url-http-end-of-headers)

(defconst org-gog-tasks--api "https://tasks.googleapis.com/tasks/v1/")
(defvar org-gog-tasks--running nil)
(defvar org-gog-tasks--timer nil)
(defvar org-gog-tasks--cached nil)

(defun org-gog-tasks--client ()
  (unless (and org-gog-tasks-account (not (string-blank-p org-gog-tasks-account))
               org-gog-tasks-client-file)
    (user-error "Set org-gog-tasks-account and org-gog-tasks-client-file"))
  (with-temp-buffer
    (insert-file-contents org-gog-tasks-client-file)
    (let* ((json (json-parse-buffer :object-type 'alist))
           (client (or (alist-get 'installed json) json)))
      (unless (and (alist-get 'client_id client) (alist-get 'client_secret client))
        (user-error "Expected a Google Desktop app client JSON file"))
      client)))

(defun org-gog-tasks--refresh-token (client &optional token)
  (let ((key (concat org-gog-tasks-account "/" (alist-get 'client_id client))))
    (if (and (not token) (equal key (car org-gog-tasks--cached)))
        (cdr org-gog-tasks--cached)
      (let ((store (plstore-open (locate-user-emacs-file "org-gog-tasks.plstore")))
            (plstore-select-keys 'silent))
        (unwind-protect
            (if token
                (progn
                  (plstore-put store key nil (list :refresh token))
                  (plstore-save store))
              (setq token (plist-get (cdr (plstore-get store key)) :refresh)))
          (plstore-close store))
        (unless token (user-error "Run M-x org-gog-tasks-authorize first"))
        (setq org-gog-tasks--cached (cons key token))
        token))))

(defun org-gog-tasks--form (pairs)
  (mapconcat (lambda (pair)
               (concat (symbol-name (car pair)) "=" (url-hexify-string (cdr pair))))
             pairs "&"))

(defun org-gog-tasks--response ()
  (unless (and (bound-and-true-p url-http-response-status)
               (<= 200 url-http-response-status 299))
    (error "Google request failed (HTTP %s)" (bound-and-true-p url-http-response-status)))
  (unless (= url-http-response-status 204)
    (goto-char url-http-end-of-headers)
    (json-parse-string (decode-coding-string (buffer-substring-no-properties
                                             (point) (point-max)) 'utf-8)
                       :object-type 'alist :array-type 'list :false-object nil)))

(defun org-gog-tasks--request (url callback &optional token form etag)
  "Call CALLBACK with decoded JSON.  ETAG requests a conditional DELETE."
  (let ((url-request-method (cond (form "POST") (etag "DELETE") (t "GET")))
        (url-request-data (and form (org-gog-tasks--form form)))
        (url-request-extra-headers
         (append (when token `(("Authorization" . ,(concat "Bearer " token))))
                 (when form '(("Content-Type" . "application/x-www-form-urlencoded")))
                 (when etag `(("If-Match" . ,etag)))))
        (url-max-redirections 0))
    (url-retrieve
     url (lambda (status)
           (let ((buffer (current-buffer)))
             (unwind-protect
                 (condition-case err
                     (progn
                       (when (plist-get status :error)
                         (error "Google request failed: %s" (plist-get status :error)))
                       (funcall callback (org-gog-tasks--response)))
                   ((error quit)
                    (setq org-gog-tasks--running nil)
                    (message "Google Tasks: %s" (error-message-string err))))
               (kill-buffer buffer))))
     nil t t)))

(defun org-gog-tasks--token (client fields callback)
  (org-gog-tasks--request
   "https://oauth2.googleapis.com/token"
   (lambda (data)
     (unless (alist-get 'access_token data) (error "No Google access token"))
     (funcall callback data))
   nil (append `((client_id . ,(alist-get 'client_id client))
                 (client_secret . ,(alist-get 'client_secret client))) fields)))

(defun org-gog-tasks--nonce ()
  (base64url-encode-string (gnutls-hash-digest 'SHA256 '(iv-auto 32)) t))

(defun org-gog-tasks--browser-code (client verifier)
  "Receive one OAuth redirect on an ephemeral IPv4 loopback port."
  (let* ((state (org-gog-tasks--nonce))
         code denied
         (server
          (make-network-process
           :name "org-gog-oauth" :server t :host "127.0.0.1" :service t
           :family 'ipv4 :noquery t :coding 'binary
           :filter
           (lambda (connection chunk)
             (let ((line (concat (process-get connection 'request) chunk)))
               (process-put connection 'request line)
               (when (string-match "\\`GET /\\?\\([^ ]+\\) HTTP/" line)
                 (let ((query (url-parse-query-string (match-string 1 line))))
                   (when (equal state (cadr (assoc "state" query)))
                     (setq code (cadr (assoc "code" query)) denied (not code))))
                 (process-send-string connection
                                      "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nReturn to Emacs.")
                 (delete-process connection))))))
         (redirect (format "http://127.0.0.1:%s/" (process-contact server :service)))
         (until (+ (float-time) 300)))
    (unwind-protect
        (progn
          (browse-url
           (concat "https://accounts.google.com/o/oauth2/v2/auth?"
                   (org-gog-tasks--form
                    `((client_id . ,(alist-get 'client_id client))
                      (login_hint . ,org-gog-tasks-account) (redirect_uri . ,redirect)
                      (response_type . "code") (access_type . "offline") (prompt . "consent")
                      (scope . "openid email https://www.googleapis.com/auth/tasks")
                      (state . ,state) (code_challenge_method . "S256")
                      (code_challenge . ,(base64url-encode-string
                                          (secure-hash 'sha256 verifier nil nil t) t))))))
          (while (and (not code) (not denied) (< (float-time) until))
            (accept-process-output nil 0.2))
          (unless code (user-error "Google authorization cancelled or timed out"))
          `((grant_type . "authorization_code") (code . ,code)
            (redirect_uri . ,redirect) (code_verifier . ,verifier)))
      (delete-process server))))

;;;###autoload
(defun org-gog-tasks-authorize ()
  "Authorize Google Tasks in the browser and encrypt the refresh token."
  (interactive)
  (let* ((client (org-gog-tasks--client))
         (account org-gog-tasks-account)
         (verifier (org-gog-tasks--nonce)))
    (org-gog-tasks--token
     client (org-gog-tasks--browser-code client verifier)
     (lambda (data)
       (org-gog-tasks--request
        "https://openidconnect.googleapis.com/v1/userinfo"
        (lambda (profile)
          (unless (and (equal account org-gog-tasks-account)
                       (equal (downcase account) (downcase (alist-get 'email profile)))
                       (alist-get 'email_verified profile))
            (user-error "Google account mismatch"))
          (org-gog-tasks--refresh-token client (or (alist-get 'refresh_token data)
                                                  (error "No refresh token")))
          (message "Google Tasks authorized for %s" account))
        (alist-get 'access_token data))))))

(defun org-gog-tasks--pages (url token callback &optional previous page)
  (org-gog-tasks--request
   (concat url (when page (concat "&pageToken=" (url-hexify-string page))))
   (lambda (data)
     (let ((all (append previous (alist-get 'items data)))
           (next (alist-get 'nextPageToken data)))
       (if (and next (not (string-empty-p next)))
           (org-gog-tasks--pages url token callback all next)
         (funcall callback all))))
   token))
(defun org-gog-tasks--id (object)
  (let ((id (alist-get 'id object)))
    (unless (and (stringp id) (not (string-empty-p id)))
      (error "Missing Google Tasks ID"))
    id))

(defun org-gog-tasks--ordered (tasks)
  "Return open tasks parent-first, retaining sibling order."
  (let ((children (make-hash-table :test #'equal))
        (open (make-hash-table :test #'equal)) result)
    (dolist (task tasks)
      (when (and (equal (alist-get 'status task) "needsAction")
                 (not (alist-get 'deleted task)))
        (unless (and (stringp (alist-get 'etag task))
                     (not (string-blank-p (alist-get 'etag task))))
          (error "Missing Google task version"))
        (when (gethash (org-gog-tasks--id task) open)
          (error "Duplicate Google task"))
        (puthash (org-gog-tasks--id task) task open)))
    (dolist (task tasks)
      (when (eq task (gethash (org-gog-tasks--id task) open))
        (push task (gethash (and (gethash (alist-get 'parent task) open)
                                 (alist-get 'parent task)) children))))
    (cl-labels ((visit (parent)
                  (dolist (task (reverse (gethash parent children)))
                    (push task result)
                    (visit (org-gog-tasks--id task)))))
      (visit nil))
    (unless (= (length result) (hash-table-count open))
      (error "Invalid Google task hierarchy"))
    (nreverse result)))

(defun org-gog-tasks--key (source task)
  ;; Ignore changes to position or etag alone, e.g. after removing a child.
  (let ((print-length nil) (print-level nil) (print-escape-newlines t))
    (secure-hash 'sha256
                 (prin1-to-string
                  (cons source (mapcar (lambda (field) (alist-get field task))
                                       '(id parent title notes due deadline)))))))

(defun org-gog-tasks--insert (task level key)
  (let* ((title (string-trim (replace-regexp-in-string
                              "[\r\n]+" " " (or (alist-get 'title task) ""))))
         (notes (alist-get 'notes task))
         (due (alist-get 'due task))
         (date (alist-get 'date (alist-get 'deadline task))))
    (unless (bolp) (insert "\n"))
    (insert (make-string level ?*) " TODO "
            (if (string-empty-p title) "(Untitled)" title) "\n")
    (when due (insert "SCHEDULED: <" (substring due 0 10) ">"))
    (when date
      (when due (insert " "))
      (insert (format "DEADLINE: <%04d-%02d-%02d>"
                      (alist-get 'year date) (alist-get 'month date) (alist-get 'day date))))
    (when (or due date) (insert "\n"))
    (insert ":PROPERTIES:\n:GOG_TASK_KEY: " key "\n:END:\n")
    (when (and notes (not (string-empty-p notes)))
      ;; Fixed-width text prevents notes from injecting headings or directives.
      (dolist (line (split-string notes "\r?\n"))
        (insert ": " line "\n")))))

(defun org-gog-tasks--merge (source tasks)
  (let ((existing (make-hash-table :test #'equal))
        (parents (make-hash-table :test #'equal)))
    (org-map-entries
     (lambda ()
       (when-let* ((key (org-entry-get nil "GOG_TASK_KEY")))
         (when (gethash key existing) (error "Duplicate GOG_TASK_KEY"))
         (puthash key (point-marker) existing))))
    (dolist (task tasks)
      (let* ((key (org-gog-tasks--key source task))
             (parent (gethash (alist-get 'parent task) parents))
             (position (gethash key existing)))
        (unless position
          (let ((level (if parent
                           (progn (goto-char parent)
                                  (prog1 (1+ (org-outline-level)) (org-end-of-subtree t t)))
                         (goto-char (point-max)) 1)))
            (unless (bolp) (insert "\n"))
            (setq position (point-marker))
            (org-gog-tasks--insert task level key)))
        (puthash (org-gog-tasks--id task) position parents)))))

(defun org-gog-tasks--save (file source tasks)
  "Save TASKS and verify the actual file before allowing remote cleanup."
  (with-current-buffer (or (find-buffer-visiting file) (find-file-noselect file))
    (unless (and (derived-mode-p 'org-mode) (not (buffer-modified-p))
                 (verify-visited-file-modtime (current-buffer)))
      (user-error "Need a clean, up-to-date Org buffer: %s" file))
    (save-restriction
      (widen)
      (save-excursion
        (atomic-change-group (org-gog-tasks--merge source tasks)))
      (let ((expected (buffer-substring-no-properties (point-min) (point-max))))
        (when (buffer-modified-p) (save-buffer))
        (unless (and (not (buffer-modified-p))
                     (with-temp-buffer
                       (insert-file-contents file)
                       (equal expected (buffer-string))))
          (error "Could not verify saved tasks in %s" file))))))

(defun org-gog-tasks--finish (count)
  (setq org-gog-tasks--running nil)
  (message "Google Tasks: moved %d task(s) to Org" count))

(defun org-gog-tasks--delete (url token queue count)
  (if (null queue)
      (org-gog-tasks--finish count)
    (let* ((task (car queue))
           (id (org-gog-tasks--id task))
           (endpoint (concat url "/" (url-hexify-string id))))
      ;; Deleting one task can invalidate other tasks' list-response ETags.
      (org-gog-tasks--request
       endpoint
       (lambda (current)
         (let ((etag (alist-get 'etag current)))
           (unless (and (equal "needsAction" (alist-get 'status current))
                        (not (alist-get 'deleted current))
                        (equal (org-gog-tasks--key nil current)
                               (org-gog-tasks--key nil task))
                        (stringp etag) (not (string-blank-p etag)))
             (error "Task changed during cleanup; saved tasks retained, retry import"))
           (org-gog-tasks--request
            endpoint
            (lambda (_) (org-gog-tasks--delete url token (cdr queue) (1+ count)))
            token nil etag)))
       token))))

(defun org-gog-tasks--task-pages (url token callback)
  (org-gog-tasks--pages
   (concat url "?maxResults=100&showCompleted=true&showHidden=true") token callback))

(defun org-gog-tasks--process (url token file source preview all)
  (let ((tasks (org-gog-tasks--ordered all)))
    (cond
     (preview
      (setq org-gog-tasks--running nil)
      (with-output-to-temp-buffer "*Google Tasks preview*"
        (princ (format "%d open task(s) → %s\n\n" (length tasks) file))
        (with-temp-buffer
          (org-mode)
          (org-gog-tasks--merge source tasks)
          (princ (buffer-string)))))
     ((null tasks) (org-gog-tasks--finish 0))
     (t
      (org-gog-tasks--save file source tasks)
      ;; Recheck the entire list: deleting a parent could remove new children.
      (org-gog-tasks--task-pages url token
       (lambda (current)
         (unless (equal tasks (org-gog-tasks--ordered current))
           (error "List changed during import; saved tasks retained, retry import"))
         (let (protected queue)
           (dolist (task current)
             (unless (member task tasks) (push (alist-get 'parent task) protected)))
           (dolist (task (reverse tasks))
             (if (member (org-gog-tasks--id task) protected)
                 (push (alist-get 'parent task) protected)
               (push task queue)))
           (when (< (length queue) (length tasks))
             (message "Google Tasks: retained parents with unimported children"))
           (org-gog-tasks--delete url token (nreverse queue) 0))))))))

(defun org-gog-tasks--fetch (token account title file preview)
  (org-gog-tasks--pages
   (concat org-gog-tasks--api "users/@me/lists?maxResults=100") token
   (lambda (lists)
     (let ((matches (cl-remove-if-not
                     (lambda (list) (equal title (alist-get 'title list))) lists)))
       (unless (= 1 (length matches))
         (error "Expected one list titled %S, found %d" title (length matches)))
       (let* ((id (org-gog-tasks--id (car matches)))
              (url (concat org-gog-tasks--api "lists/" (url-hexify-string id) "/tasks")))
         (org-gog-tasks--task-pages url token
          (lambda (all)
            (org-gog-tasks--process url token file (list account id) preview all))))))))

;;;###autoload
(defun org-gog-tasks-import (&optional preview)
  "Move open tasks to Org.  With prefix argument PREVIEW, only show them."
  (interactive "P")
  (when org-gog-tasks--running (user-error "Google Tasks import already running"))
  (unless (and org-gog-tasks-file (not (string-blank-p org-gog-tasks-file))
               (not (string-blank-p org-gog-tasks-list)))
    (user-error "Configure org-gog-tasks-file and org-gog-tasks-list"))
  (let* ((client (org-gog-tasks--client))
         (account org-gog-tasks-account)
         (title org-gog-tasks-list)
         (file (expand-file-name org-gog-tasks-file))
         (refresh (org-gog-tasks--refresh-token client)))
    (setq org-gog-tasks--running t)
    (condition-case err
        (org-gog-tasks--token
         client `((grant_type . "refresh_token") (refresh_token . ,refresh))
         (lambda (data)
           (org-gog-tasks--fetch (alist-get 'access_token data) account title file preview)))
      ((error quit)
       (setq org-gog-tasks--running nil)
       (signal (car err) (cdr err))))))

;;;###autoload
(define-minor-mode org-gog-tasks-auto-import-mode
  "Periodically move Google Tasks into Org."
  :global t :group 'org-gog-tasks
  (when org-gog-tasks--timer (cancel-timer org-gog-tasks--timer))
  (setq org-gog-tasks--timer nil)
  (when org-gog-tasks-auto-import-mode
    (unless (and (integerp org-gog-tasks-interval) (> org-gog-tasks-interval 0))
      (setq org-gog-tasks-auto-import-mode nil)
      (user-error "Expected a positive import interval"))
    (setq org-gog-tasks--timer
          (run-at-time 0 org-gog-tasks-interval
                       (lambda ()
                         (unless org-gog-tasks--running
                           (condition-case err (org-gog-tasks-import)
                             (error (message "Google Tasks: %s" (error-message-string err))))))))))

(provide 'org-gog-tasks)
;;; org-gog-tasks.el ends here