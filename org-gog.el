;;; org-gog.el --- Import Google calendars into Org -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))

;;; Commentary:
;; Set `org-gog-accounts', then use `org-gog-sync' or `org-gog-auto-sync-mode'.

;;; Code:
(require 'org)
(require 'json)
(require 'subr-x)
(require 'cl-lib)

(defgroup org-gog nil "Google Calendar import via gog." :group 'org)
(defcustom org-gog-accounts nil "Account emails and target files."
  :type '(alist :key-type string :value-type file))
(defcustom org-gog-program "gog" "Path to gog." :type 'string)
(defcustom org-gog-days 90 "Days including today." :type 'natnum)
(defcustom org-gog-lookback 0 "Additional days before today." :type 'natnum)
(defcustom org-gog-interval 3600 "Seconds between imports." :type 'natnum)

(defun org-gog--window ()
  (unless (and (natnump org-gog-lookback) (> org-gog-days 0))
    (user-error "Invalid org-gog import window"))
  (pcase-let ((`(,_ ,_ ,_ ,d ,m ,y . ,_) (decode-time)))
    (mapcar (lambda (n) (format-time-string "%FT%T%:z" (encode-time 0 0 0 (+ n d) m y)))
            (list (- org-gog-lookback) org-gog-days))))

(defun org-gog--dates (event)
  "Return (STAMP FIRST LAST) with inclusive local dates for EVENT."
  (let* ((start (alist-get 'start event))
         (end (alist-get 'end event))
         (day (and (alist-get 'date start) t))
         (system-time-locale "C")
         (parse (lambda (obj)
                  (date-to-time (if day (concat (alist-get 'date obj) "T00:00:00Z")
                                  (alist-get 'dateTime obj)))))
         (a (funcall parse start)) (b (funcall parse end))
         (last (if (time-less-p a b) (time-subtract b 1) b))
         (from (format-time-string "%F %a" a day))
         (to (format-time-string "%F %a" (if day last b) day)))
    (when (time-less-p b a) (error "Invalid event interval"))
    (list (cond
           (day (if (equal from to) (format "<%s>" from)
                  (format "<%s>--<%s>" from to)))
           ((equal from to) (format "<%s %s-%s>" from (format-time-string "%R" a)
                                    (format-time-string "%R" b)))
           (t (format "<%s %s>--<%s %s>" from (format-time-string "%R" a)
                      to (format-time-string "%R" b))))
          (substring from 0 10) (format-time-string "%F" last day))))

(defun org-gog--line (value)
  (when value
    (let ((text (string-trim (replace-regexp-in-string "[\r\n]+" " " value))))
      (unless (string-empty-p text) text))))

(defun org-gog--title (event)
  ;; Keep Google titles from introducing TODO states, priorities or tags.
  (let ((title (or (org-gog--line (alist-get 'summary event)) "(Untitled)")))
    (when (string-match-p (concat "\\`\\(?:" org-todo-regexp
                                  "\\|\\[#[^]]\\]\\|COMMENT\\)\\(?: \\|\\'\\)") title)
      (setq title (concat "\u200b" title)))
    (if (string-match-p ":[[:alnum:]_@#%:]+:\\'" title)
        (concat title "\u200b") title)))

(defun org-gog--get (key)
  (let ((value (org-entry-get nil (concat "GOG_" key) nil t)))
    (if (and value (member key '("BASE_TIME" "CONFLICT_TIME")))
        (subst-char-in-string ?› ?> (subst-char-in-string ?‹ ?< value))
      value)))

(defun org-gog--put (key value)
  (unless (equal value (org-gog--get key))
    (let ((name (concat "GOG_" key)))
      ;; Org Agenda also scans property drawers for active timestamps.
      (when (and value (member key '("BASE_TIME" "CONFLICT_TIME")))
        (setq value (subst-char-in-string ?> ?› (subst-char-in-string ?< ?‹ value))))
      (if value (org-entry-put nil name value) (org-entry-delete nil name)))))

(defun org-gog--stamp (&optional replacement)
  "Read or replace the dedicated timestamp line, never the notes."
  (save-excursion
    (org-end-of-meta-data)
    (let* ((line (buffer-substring-no-properties (point) (line-end-position)))
           (ts "[<[]\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)\\(?: [^]>]*\\)?[]>]"))
      (when (string-match-p (concat "\\`" ts "\\(?:--" ts "\\)?\\'") line)
        (when replacement
          (delete-region (point) (line-end-position))
          (insert replacement))
        line))))

(defun org-gog--field (key local remote setter)
  "Merge one field, retaining the common ancestor on conflict."
  (let* ((base-key (concat "BASE_" key))
         (base (org-gog--get base-key))
         (conflict (concat "CONFLICT_" key)))
    (cond
     ((or (equal local remote) (equal local base))
      (unless (equal local remote) (funcall setter remote))
      (org-gog--put base-key remote)
      (org-gog--put conflict nil))
     ((equal remote base) (org-gog--put conflict nil))
     (t (org-gog--put conflict (or remote "(removed)"))
        (message "org-gog: Conflict in %s for %s" key (org-gog--get "EVENT_ID"))))))

(defun org-gog--inactive (stamp)
  (subst-char-in-string ?> ?\] (subst-char-in-string ?< ?\[ stamp)))

(defun org-gog--update (event dates)
  (let ((stamp (org-gog--stamp)) (base (org-gog--get "BASE_TIME"))
        (original (alist-get 'originalStartTime event)))
    (if (not (and stamp base (org-gog--get "BASE_TITLE")))
        (message "org-gog: Skipped ambiguous entry %s" (org-gog--get "EVENT_ID"))
      (when (and (equal (org-gog--get "MISSING") "yes")
                 (equal stamp (org-gog--inactive base)))
        (org-gog--stamp base)
        (setq stamp base))
      (org-gog--put "MISSING" nil)
      (org-gog--field "TITLE" (org-get-heading t t t t) (org-gog--title event)
                      #'org-edit-headline)
      (org-gog--field "TIME" stamp (car dates) #'org-gog--stamp)
      (org-gog--field "LOCATION" (org-gog--get "LOCATION")
                      (org-gog--line (alist-get 'location event))
                      (lambda (v) (org-gog--put "LOCATION" v)))
      (org-gog--put "FIRST" (nth 1 dates))
      (org-gog--put "LAST" (nth 2 dates))
      (org-gog--put "ETAG" (org-gog--line (alist-get 'etag event)))
      (org-gog--put "LINK" (org-gog--line (alist-get 'htmlLink event)))
      (org-gog--put "SERIES_ID" (alist-get 'recurringEventId event))
      (org-gog--put "ORIGINAL_START" (or (alist-get 'dateTime original)
                                         (alist-get 'date original))))))

(defun org-gog--missing (window)
  (let ((first (org-gog--get "FIRST")) (last (org-gog--get "LAST"))
        (base (org-gog--get "BASE_TIME")) (stamp (org-gog--stamp)))
    (when (and first last base
               (string< first (substring (cadr window) 0 10))
               (not (string< last (substring (car window) 0 10))))
      (cond
       ((not stamp) (message "org-gog: Ambiguous timestamp: %s" (org-gog--get "EVENT_ID")))
       ((or (equal stamp base) (and (equal (org-gog--get "MISSING") "yes")
                                    (equal stamp (org-gog--inactive base))))
        (when (equal stamp base) (org-gog--stamp (org-gog--inactive base)))
        (org-gog--put "MISSING" "yes"))
       (t (org-gog--put "MISSING" "review")
          (message "org-gog: Missing event with edited time: %s" (org-gog--get "EVENT_ID")))))))

(defun org-gog--index (account calendar)
  (let ((index (make-hash-table :test #'equal)))
    (goto-char (point-min))
    (while (re-search-forward org-heading-regexp nil t)
      (save-excursion
        (beginning-of-line)
        (when (and (equal (org-gog--get "ACCOUNT") account)
                   (equal (org-gog--get "CALENDAR_ID") calendar))
          (when-let* ((id (org-gog--get "EVENT_ID")))
            (puthash id (if (gethash id index) 'duplicate (point-marker)) index)))))
    index))

(defun org-gog--id (item)
  (or (org-gog--line (alist-get 'id item)) (error "Missing gog ID")))

(defun org-gog--merge (account calendar events window)
  "Reconcile a complete calendar response in the current widened buffer."
  (let ((index (org-gog--index account calendar))
        (seen (make-hash-table :test #'equal)))
    ;; Previously imported locations follow the normal missing-event path.
    (seq-doseq (event (seq-remove (lambda (item)
                                    (equal (alist-get 'eventType item) "workingLocation"))
                                  events))
      (let* ((id (org-gog--id event)) (pos (gethash id index))
             (dates (org-gog--dates event)))
        (when (gethash id seen) (error "Duplicate event in response: %s" id))
        (puthash id t seen)
        (unless (eq pos 'duplicate)
          (if pos (goto-char pos)
            (goto-char (point-max))
            (unless (bolp) (insert "\n"))
            (let ((start (point)) (title (org-gog--title event)))
              (insert "* " title "\n" (car dates) "\n")
              (goto-char start)
              (org-gog--put "ACCOUNT" account)
              (org-gog--put "CALENDAR_ID" calendar)
              (org-gog--put "EVENT_ID" id)
              (org-gog--put "BASE_TITLE" title)
              (org-gog--put "BASE_TIME" (car dates))))
          (org-gog--update event dates))))
    (maphash (lambda (id pos)
               (cond ((eq pos 'duplicate) (message "org-gog: Duplicate Org ID: %s" id))
                     ((not (gethash id seen)) (goto-char pos) (org-gog--missing window))))
             index)))

(defun org-gog--apply (file account calendar events window)
  (with-current-buffer (or (find-buffer-visiting file) (find-file-noselect file))
    (unless (derived-mode-p 'org-mode) (error "Not an Org buffer: %s" file))
    (unless (verify-visited-file-modtime (current-buffer))
      (error "Changed on disk: %s" file))
    (let ((dirty (buffer-modified-p)))
      (save-restriction
        (widen)
        (save-excursion
          (atomic-change-group (org-gog--merge account calendar events window))))
      (when (and (not dirty) (buffer-modified-p)) (save-buffer)))))

(defvar org-gog--timer nil)
(defvar org-gog--running nil)

(defun org-gog--response (key)
  (goto-char (point-min))
  (let* ((json (json-parse-buffer :object-type 'alist))
         (items (alist-get key json)))
    (skip-chars-forward " \t\n\r")
    (unless (and (eobp) (vectorp items)
                 (member (alist-get 'nextPageToken json) '(nil "")))
      (error "Incomplete %s response" key))
    items))

(defun org-gog--next (jobs window failures)
  "Run one job at a time so two imports never race to update a file."
  (if (null jobs)
      (progn (setq org-gog--running nil)
             (message "org-gog: Import finished (%d failures)" failures))
    (pcase-let* ((`((,account ,file ,calendar) . ,rest) jobs)
                 (out (generate-new-buffer " *org-gog*"))
                 (err (generate-new-buffer " *org-gog errors*"))
                 (args (if calendar
                           (list "events" "--all-pages" "--from" (car window)
                                 "--to" (cadr window) "--" calendar)
                         '("calendars" "--all")))
                 (finish
                  (lambda (failure)
                    (kill-buffer out)
                    (kill-buffer err)
                    (when failure
                      (message "org-gog: %s %s: %s" account (or calendar "") failure))
                    (org-gog--next rest window (if failure (1+ failures) failures)))))
      (condition-case ex
          (make-process
           :name "org-gog" :buffer out :stderr err :noquery t
           :connection-type 'pipe :coding 'utf-8-unix
           :command (append (list org-gog-program "calendar" "--account" account
                                  "--json" "--no-input") args)
           :sentinel
           (lambda (proc _status)
             (when (memq (process-status proc) '(exit signal))
               (funcall
                finish
                (condition-case problem
                    (with-current-buffer out
                      (unless (and (eq (process-status proc) 'exit)
                                   (zerop (process-exit-status proc)))
                        (error "gog failed: %s" (with-current-buffer err (string-trim (buffer-string)))))
                      (if calendar
                          (org-gog--apply file account calendar (org-gog--response 'events) window)
                        (setq rest
                              (append (mapcar (lambda (cal) (list account file (org-gog--id cal)))
                                              (org-gog--response 'calendars))
                                      rest)))
                      nil)
                  (error (error-message-string problem)))))))
        (error (funcall finish (error-message-string ex)))))))

;;;###autoload
(defun org-gog-sync ()
  "Import configured Google calendars asynchronously into their Org buffers."
  (interactive)
  (unless org-gog-accounts (user-error "Set org-gog-accounts first"))
  (unless org-gog--running
    (let ((window (org-gog--window))
          (jobs (mapcar (lambda (pair) (list (car pair) (expand-file-name (cdr pair)) nil))
                        org-gog-accounts)))
      (setq org-gog--running t)
      (org-gog--next jobs window 0))))

;;;###autoload
(define-minor-mode org-gog-auto-sync-mode
  "Import immediately and every `org-gog-interval' seconds."
  :global t :group 'org-gog
  (when org-gog--timer (cancel-timer org-gog--timer))
  (setq org-gog--timer nil)
  (when org-gog-auto-sync-mode
    (unless (> org-gog-interval 0) (user-error "Expected a positive interval"))
    (org-gog-sync)
    (setq org-gog--timer (run-at-time org-gog-interval org-gog-interval #'org-gog-sync))))

(provide 'org-gog)
;;; org-gog.el ends here
