# org-gog

Import Google Calendar and [Google Tasks](#google-tasks--org) into editable
Org files. Calendar access is read-only via [gogcli](https://github.com/steipete/gogcli).
The optional Tasks importer moves tasks into Org using native Emacs HTTP.

## Google Tasks → Org

`org-gog-tasks.el` moves open tasks from **one exact, case-sensitive list**
into a local Org file. It runs independently of Calendar, using Emacs's
HTTP and OAuth code. Personal Gmail works. No `gog` executable is needed.

1. In [Google Cloud](https://console.cloud.google.com/apis/library/tasks.googleapis.com),
   enable the **Google Tasks API** for your project. Configure the OAuth
   consent screen for an external audience and add your Gmail address as a
   test user if the project is in Testing.
2. Create an OAuth client of type **Desktop app** and download its JSON.
   An existing desktop client works too, including a JSON file with
   `client_id` and `client_secret` at the top level. Use the same project
   as in step 1.
3. Load the module in Emacs 29.1+ with GnuTLS and GnuPG available:

```elisp
(add-to-list 'load-path "~/src/org-gog")
(require 'org-gog-tasks)
(setq org-gog-tasks-account "you@gmail.com"
      org-gog-tasks-client-file "~/.config/gogcli/credentials-personal.json"
      org-gog-tasks-list "Process Focus"
      org-gog-tasks-file "~/org/gtd.org"
      org-gog-tasks-interval 900)
```

4. Run `M-x org-gog-tasks-authorize`. Sign in with the configured account
   in your local browser within five minutes. Emacs uses a loopback callback
   with PKCE, checks the email, then stores the refresh token encrypted
   using `plstore` in `org-gog-tasks.plstore` under `user-emacs-directory`.
   Enter your encryption passphrase when prompted. External projects in
   Testing typically issue refresh tokens that expire after seven days;
   run the command again to renew access.
5. Run **`C-u M-x org-gog-tasks-import`** to preview without writing or
   deleting anything. Run **`M-x org-gog-tasks-import`** to move the tasks.
   Check `*Messages*` for the result. The destination directory must exist.
6. Optional: `(org-gog-tasks-auto-import-mode 1)` imports immediately and
   every 15 minutes. Restart the mode after changing the interval.

Use a dedicated capture list. Google grants read/write access to Tasks
for the account; the importer requires a single matching list. It appends
`* TODO` headings, nests open subtasks, copies notes as fixed-width text,
and maps Google's scheduled date (`due`) to `SCHEDULED` and explicit
deadline to `DEADLINE`. Recurrence rules are not imported.

The importer skips a destination with unsaved edits. It saves and verifies
the Org file, checks the list again, then deletes imported tasks child-first
with their Google versions. Completed tasks, parents with completed children,
and the list itself stay in Google. If cleanup fails, retry the import.
Keep the `GOG_TASK_KEY` properties in the destination until cleanup succeeds:
they prevent duplicate entries on retry. If a task's content changed in
Google, its new version imports separately to preserve both versions.

## Try Calendar offline

From this checkout, start a separate Emacs with the sample calendar:

```sh
emacs -Q -L . -l org-gog.el --eval '
(progn
  (setq org-gog-program (expand-file-name "test/gog")
        org-gog-accounts (list (cons "demo@example.com"
                                     (make-temp-file "demo-" nil ".org"))))
  (find-file (cdar org-gog-accounts))
  (org-gog-sync))'
```

The test executable reads `test/fixtures/demo@example.com/` and never calls
Google. It returns fixed December 2026 dates regardless of the requested window.
Rename the meeting locally, change its time in `team.json`, then run
`M-x org-gog-sync` again. Both edits should appear. Change the summary in the
fixture to see a title conflict. Use a copy of the fixtures with
`ORG_GOG_FIXTURES` to experiment without changing the checkout.

## Configure Calendar

Use Emacs 29.1 or newer with Org and an authenticated `gog` on Emacs's
`exec-path` (or set `org-gog-program` to its absolute path). The target
directories must exist. In your Emacs init file:

```elisp
(add-to-list 'load-path "~/src/org-gog")
(require 'org-gog)

(setq org-gog-accounts
      '(("work@example.com" . "~/org/work-calendar.org")
        ("personal@gmail.com" . "~/org/personal-calendar.org")))

;; Optional: include these files in your agenda.
(dolist (account org-gog-accounts)
  (add-to-list 'org-agenda-files (expand-file-name (cdr account))))

;; Optional: import now and every hour.
(org-gog-auto-sync-mode 1)
```

Run `M-x org-gog-sync` for a manual import. The default window starts at
local midnight today and covers 90 days. Set `org-gog-days` for the forward
range (including today), `org-gog-lookback` for additional prior days, and
`org-gog-interval` for the timer interval in seconds. Restart the mode after
changing the interval. Overlapping runs are skipped.

## Editing and reconciliation

Each account imports all listed calendars, including shared calendars.
Google working locations are skipped by event type. Ordinary all-day events
and appointments named “Home” still import.
The importer requests all pages separately per calendar: a failed or incomplete
request never counts as an empty calendar. Check `*Messages*` for failures,
conflicts and skipped entries. A calendar that disappears from the calendar
list is left alone.

New events are appended as top-level headings. An example after import:

```org
* Board meeting
:PROPERTIES:
:GOG_ACCOUNT: work@example.com
:GOG_CALENDAR_ID: work@example.com
:GOG_EVENT_ID: abc123
:GOG_BASE_TITLE: Board meeting
:GOG_BASE_TIME: ‹2026-12-14 Mon 14:00-15:30›
:GOG_FIRST: 2026-12-14
:GOG_LAST: 2026-12-14
:GOG_ETAG: "xyz789"
:END:
<2026-12-14 Mon 14:00-15:30>
Notes go here.
```

- Edit the title, `GOG_LOCATION` or the timestamp immediately after the
  property drawer. Keep other `GOG_*` properties intact. Add notes, tags,
  priorities, TODO states and children, or move the heading within its file.
  Deleting it locally allows the next import to recreate it.
- The account, calendar ID and event ID identify each entry. Meetings on
  multiple calendars appear separately. Duplicate identities and ambiguous
  timestamp lines are reported and skipped.
- Google changes apply to unedited fields. If you and Google changed the
  same field differently, your edit stays and `GOG_CONFLICT_TITLE`,
  `GOG_CONFLICT_TIME` or `GOG_CONFLICT_LOCATION` shows Google's version.
  To accept it, copy the value into the field and sync again. For times,
  replace `‹›` with `<>` (metadata must not create extra agenda entries).
  For `(removed)`, delete the location property. Keeping your edit leaves the
  conflict visible. Local changes are never uploaded.
- Missing events whose last Google dates overlap the window get
  `GOG_MISSING: yes` and an inactive timestamp. They reactivate on return.
  Locally edited times stay untouched with `GOG_MISSING: review`.
  Older history stays in the file.
- Recurring events are separate occurrences with series and original-start
  metadata. Times use Emacs's local timezone. All-day dates are preserved;
  Google's exclusive end becomes Org's inclusive last day.
- Emacs applies each calendar to the live buffer when its response arrives.
  Clean buffers are saved after changes. Buffers with unsaved edits stay
  unsaved. If the file changed on disk, reconcile it before retrying.

References: [gog calendar events](https://github.com/steipete/gogcli/blob/v0.17.0/docs/commands/gog-calendar-events.md),
[Google event dates](https://developers.google.com/workspace/calendar/api/v3/reference/events),
[Org timestamps](https://orgmode.org/manual/Timestamps.html).

## Run offline tests

```sh
emacs -Q --batch -L . -l org-gog-test.el -f ert-run-tests-batch-and-exit
```
