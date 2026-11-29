;;; org-activity-goals.el --- Agenda TODOs credited from app activity -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Khalid Rafi

;; Author: GLM 5.3 <glm-5.3@z.ai>
;;         Khalid Rafi <khaalidrafi@gmail.com>
;; Keywords: org, calendar, time
;; URL: https://github.com/khaalidrafi/org-activity
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Declare on any agenda TODO which app activities count towards it;
;; this module credits today's matched usage to the entry as Org
;; clock time and marks the TODO DONE once the goal is met:
;;
;;   * TODO Read a book
;;     :PROPERTIES:
;;     :ACTIVITY_REGEX: ReadEra|Moon\+Reader
;;     :ACTIVITY_GOAL:  15
;;     :END:
;;
;; Every sync (M-x org-activity-goals-sync, the entry-at-point check,
;; or `org-activity-goals-mode''s timer) sums the minutes the matched
;; apps were in use today, clocks the delta onto the entry's
;; :LOGBOOK: (so agenda clock tables and org-clock-sum behave), names
;; the matched apps in a note line, and -- when the total reaches
;; :ACTIVITY_GOAL: minutes -- flips the TODO to DONE through
;; `org-todo', so repeating habits (".+1d") re-file themselves for the
;; next day like any hand-completed task.
;;
;; Usage minutes come from the org-activity-android Usage Access
;; journal by default; plug any other source into
;; `org-activity-goals-rows-function' (Linux window sampling, CSV
;; exports, ...).  Crediting is idempotent per day: the entry's
;; :ACTIVITY_CREDIT: property ("YYYY-MM-DD MINUTES") records what is
;; already clocked, and a new day starts from zero.

;;; Code:

(require 'org)
(require 'org-duration)
(require 'cl-lib)

;; Soft seam into the Android module (journal rows).  Everything is
;; guarded so a standalone copy of this file still loads and tests
;; green without org-activity-android on the load-path.
(declare-function org-activity-android--day-rows "org-activity-android"
                  (day))
(declare-function org-activity-android-refresh "org-activity-android" ())
;; org-agenda-files lives in org-agenda.el, not org.el.
(declare-function org-agenda-files "org-agenda" (&optional unrestricted tmpfile))

(defgroup org-activity-goals nil
  "Credit app usage to agenda TODOs and DONE them at the goal."
  :prefix "org-activity-goals-"
  :group 'org
  :link '(url-link :tag "Repository"
                   "https://github.com/khaalidrafi/org-activity"))

(defcustom org-activity-goals-regex-property "ACTIVITY_REGEX"
  "Entry property naming the activity-match regexp.
Matched, case-insensitively, against both the app label and the
package name of every usage row."
  :type '(string :tag "Property name")
  :group 'org-activity-goals)

(defcustom org-activity-goals-goal-property "ACTIVITY_GOAL"
  "Entry property holding the daily goal, in minutes."
  :type '(string :tag "Property name")
  :group 'org-activity-goals)

(defcustom org-activity-goals-credit-property "ACTIVITY_CREDIT"
  "Entry property recording credited usage, \"YYYY-MM-DD MINUTES\".

Written by `org-activity-goals-sync'; never by hand.  Drives the
per-day idempotency: a day different from today resets the credit
to zero before crediting."
  :type '(string :tag "Property name")
  :group 'org-activity-goals)

(defcustom org-activity-goals-rows-function #'org-activity-goals--android-rows
  "Function returning today's usage rows for matching.

Called with no arguments; must return a list of
  (LABEL PACKAGE SECONDS)
triples.  The default reads today's table from the
org-activity-android Usage Access journal; bind it to something
else (a stub in tests, a Linux window sampler, a CSV reader) to
change the data source."
  :type 'function
  :group 'org-activity-goals)

(defcustom org-activity-goals-refresh-on-sync t
  "Pull fresh usage data before every sync.

Non-nil means sync calls `org-activity-android-refresh' first (when
the Android module is loaded), so the journal reflects the last
minutes of use.  Bind nil when the journal is refreshed elsewhere
or a sync must be instant."
  :type 'boolean
  :group 'org-activity-goals)

(defcustom org-activity-goals-auto-done t
  "Flip a TODO to DONE when its goal is reached.
When nil, usage is only clocked; the state change stays yours."
  :type 'boolean
  :group 'org-activity-goals)

(defcustom org-activity-goals-interval 300
  "Seconds between automatic syncs in `org-activity-goals-mode'."
  :type 'natnum
  :group 'org-activity-goals)

(defcustom org-activity-goals-files nil
  "Files whose TODO entries are synced.

nil (the default) means `org-agenda-files'; a string is one file; a
list of strings is used literally."
  :type '(choice (const :tag "org-agenda-files" nil)
                 (string :tag "File")
                 (repeat :tag "Files" string))
  :group 'org-activity-goals)


;;; Row matching

(defun org-activity-goals--valid-regexp-p (regexp)
  "Non-nil when REGEXP compiles."
  (and (stringp regexp)
       (condition-case nil
           (progn (string-match-p regexp "") t)
         (invalid-regexp nil))))

(defun org-activity-goals--string-match-p (regexp string)
  "STRING matched against REGEXP; nil for a non-string."
  (and string (stringp string) (string-match-p regexp string)))

(defun org-activity-goals--match-rows (regexp rows)
  "Sum the ROWS whose label or package matches REGEXP.
Returns (MINUTES . ((LABEL . MINUTES)...)) -- whole minutes of
matched use and the per-app breakdown for the clock note.  An
invalid regexp matches nothing: a typo must never clock phantom
time.  Matching is case-insensitive on purpose (\"readera\" is how
people type an app they use)."
  (if (not (org-activity-goals--valid-regexp-p regexp))
      (cons 0 nil)
    (let ((case-fold-search t)
          (secs 0)
          (per nil))
      (dolist (row rows)
        (let ((label (nth 0 row))
              (package (nth 1 row))
              (s (nth 2 row)))
          (when (and (numberp s) (> s 0)
                     (or (org-activity-goals--string-match-p regexp label)
                         (org-activity-goals--string-match-p regexp package)))
            (setq secs (+ secs s))
            (let ((cell (assoc label per)))
              (if cell
                  (setcdr cell (+ (cdr cell) s))
                (push (cons label s) per))))))
      (cons (floor secs 60)
            (mapcar (lambda (c) (cons (car c) (floor (cdr c) 60)))
                    (nreverse per))))))


;;; Credit bookkeeping

(defun org-activity-goals--parse-credit (value)
  "Parse a :ACTIVITY_CREDIT: VALUE into (DAY . MINUTES).
Anything unreadable (nil, garbage) is a fresh start: (nil . 0)."
  (if (and (stringp value)
           (string-match "\\`\\(20[0-9][0-9]-[01][0-9]-[0-3][0-9]\\) \
\\([0-9]+\\)\\'" value))
      (cons (match-string 1 value)
            (string-to-number (match-string 2 value)))
    (cons nil 0)))

(defun org-activity-goals--open-todo-p ()
  "Non-nil when point is on an unfinished TODO entry."
  (let ((state (org-get-todo-state)))
    (and state (not (member state org-done-keywords)))))


;;; Clocking

(defun org-activity-goals--clock-into-entry (minutes breakdown)
  "Insert a closed clock of MINUTES into the entry at point.
BREAKDOWN ((LABEL . MINUTES)...) names the matched apps in a note
line under the clock, so the :LOGBOOK: reads what was clocked."
  (org-back-to-heading t)
  ;; `org-time-stamp-format' already includes the brackets.
  (let ((start (format-time-string (org-time-stamp-format 'long 'inactive)
                                   (time-subtract nil (* 60 minutes))))
        (end (format-time-string (org-time-stamp-format 'long 'inactive)))
        (limit (save-excursion (org-end-of-subtree t))))
    (if (re-search-forward "^[ \t]*:LOGBOOK:" limit t)
        ;; Existing drawer: append the new clock before its :END:
        ;; (chronological order, like `org-clock-out').
        (progn
          (re-search-forward "^[ \t]*:END:" limit t)
          (beginning-of-line)
          (insert (format "CLOCK: %s--%s => %s\n"
                          start end (org-duration-from-minutes minutes)))
          (when breakdown
            (insert (format "- Clocked apps: %s\n"
                            (mapconcat (lambda (c)
                                         (format "%s %dm" (car c) (cdr c)))
                                       breakdown ", ")))))
      ;; No drawer yet: open one right after the headline metadata
      ;; (planning line + property drawer).
      (forward-line 1)
      (when (looking-at-p "[ \t]*\\(?:SCHEDULED\\|DEADLINE\\|CLOSED\\):")
        (forward-line 1))
      (when (looking-at-p "[ \t]*:PROPERTIES:")
        (re-search-forward "^[ \t]*:END:" nil t)
        (forward-line 1))
      (insert ":LOGBOOK:\n")
      (insert (format "CLOCK: %s--%s => %s\n"
                      start end (org-duration-from-minutes minutes)))
      (when breakdown
        (insert (format "- Clocked apps: %s\n"
                        (mapconcat (lambda (c)
                                     (format "%s %dm" (car c) (cdr c)))
                                   breakdown ", "))))
      (insert ":END:\n"))))


;;; Syncing

(defun org-activity-goals--android-rows ()
  "Today's rows from the org-activity-android journal.
((LABEL PACKAGE SECONDS)...) or nil when the module or the journal
is absent."
  (when (fboundp 'org-activity-android--day-rows)
    (mapcar (lambda (r) (list (nth 0 r) (nth 1 r) (nth 2 r)))
            (org-activity-android--day-rows
             (format-time-string "%Y-%m-%d")))))

(defun org-activity-goals--files ()
  "The file list to sync, per `org-activity-goals-files'."
  (cond
   ((stringp org-activity-goals-files)
    (list org-activity-goals-files))
   ((consp org-activity-goals-files)
    org-activity-goals-files)
   ((fboundp 'org-agenda-files)
    (org-agenda-files nil t))
   (t nil)))

(defun org-activity-goals--headline-markers ()
  "Markers at every headline in the current buffer."
  (let ((marks nil))
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward org-heading-regexp nil t)
        (push (point-marker) marks)))
    (nreverse marks)))

(defun org-activity-goals--sync-entry (rows today)
  "Credit matched ROWS to the entry at point for day TODAY.
Returns the minutes newly credited (0 for entries without a goal,
finished entries, or no new usage)."
  (let ((regexp (org-entry-get (point) org-activity-goals-regex-property)))
    (if (not (and regexp (org-activity-goals--open-todo-p)))
        0
      (let* ((goal (string-to-number
                    (or (org-entry-get (point) org-activity-goals-goal-property)
                        "0")))
             (credit (org-activity-goals--parse-credit
                      (org-entry-get (point)
                                     org-activity-goals-credit-property)))
             (credited (if (equal (car credit) today) (cdr credit) 0))
             (matched (car (org-activity-goals--match-rows regexp rows)))
             (delta (- matched credited)))
        (when (>= delta 1)
          (org-activity-goals--clock-into-entry
           delta (cdr (org-activity-goals--match-rows regexp rows)))
          (org-entry-put (point) org-activity-goals-credit-property
                         (format "%s %d" today matched)))
        (when (and org-activity-goals-auto-done
                   (> goal 0) (>= matched goal))
          (org-todo 'done))
        (if (>= delta 1) delta 0)))))

(defun org-activity-goals--maybe-refresh ()
  "Refresh the usage journal when configured to."
  (when (and org-activity-goals-refresh-on-sync
             (fboundp 'org-activity-android-refresh))
    (ignore-errors (org-activity-android-refresh))))

;;;###autoload
(defun org-activity-goals-sync ()
  "Credit today's matched app usage to every goal TODO.

Sums matched usage, clocks the delta onto each entry and flips
reached goals to DONE (see `org-activity-goals-auto-done').
Returns the total minutes credited."
  (interactive)
  (org-activity-goals--maybe-refresh)
  (let* ((rows (and org-activity-goals-rows-function
                    (funcall org-activity-goals-rows-function)))
         (today (format-time-string "%Y-%m-%d"))
         (credited 0))
    (dolist (file (org-activity-goals--files))
      (when (file-exists-p file)
        (with-current-buffer (find-file-noselect file)
          (org-with-wide-buffer
           (dolist (marker (org-activity-goals--headline-markers))
             (org-with-point-at marker
               (setq credited
                     (+ credited
                        (org-activity-goals--sync-entry rows today))))))
          (when (buffer-modified-p) (save-buffer)))))
    (when (called-interactively-p 'any)
      (message "org-activity-goals: credited %d minute(s)" credited))
    credited))

;;;###autoload
(defun org-activity-goals-check-entry ()
  "Sync only the TODO at point."
  (interactive)
  (org-activity-goals--maybe-refresh)
  (let* ((rows (and org-activity-goals-rows-function
                    (funcall org-activity-goals-rows-function)))
         (credited (org-activity-goals--sync-entry
                    rows (format-time-string "%Y-%m-%d"))))
    (message "org-activity-goals: credited %d minute(s)" credited)))

(defvar org-activity-goals--timer nil
  "The `org-activity-goals-mode' periodic sync timer.")

;;;###autoload
(define-minor-mode org-activity-goals-mode
  "Periodically credit app usage to agenda TODOs.

Enabling syncs once immediately and then every
`org-activity-goals-interval' seconds.  The timer is plain wall
time: on Android, where Emacs is routinely suspended, a sync also
runs whenever Emacs wakes and the timer fires late."
  :global t
  :group 'org-activity-goals
  (when org-activity-goals--timer
    (cancel-timer org-activity-goals--timer)
    (setq org-activity-goals--timer nil))
  (when org-activity-goals-mode
    (setq org-activity-goals--timer
          (run-at-time org-activity-goals-interval
                       org-activity-goals-interval
                       #'org-activity-goals-sync))
    (org-activity-goals-sync)))

(provide 'org-activity-goals)

;;; org-activity-goals.el ends here
