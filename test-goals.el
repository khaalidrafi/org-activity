;;; test-goals.el --- ERT tests for org-activity-goals.el -*- lexical-binding: t; -*-

(require 'ert)
(require 'org-activity-goals)
;; The default rows seam reads the Android journal; exercise it with a
;; fixture file, so pull the module in (soft-dep in the package itself).
(require 'org-activity-android)

(defconst org-activity-goals-test--today
  (format-time-string "%Y-%m-%d")
  "Today as the goals code sees it (computed at load time).")

(defmacro org-activity-goals-test--with-file (content &rest body)
  "Evaluate BODY with a temp Org file holding CONTENT.
`org-activity-goals-files' is bound to that file and syncing never
tries an Android refresh."
  (declare (indent 1))
  `(let* ((file (make-temp-file "org-activity-goals-test" nil ".org"))
          (org-activity-goals-files (list file))
          (org-activity-goals-refresh-on-sync nil))
     (unwind-protect
         (progn
           (with-temp-file file (insert ,content))
           ,@body)
       (ignore-errors (delete-file file)))))

(defun org-activity-goals-test--entry-content (file title)
  "Return the full entry text of headline TITLE in FILE."
  (with-current-buffer (find-file-noselect file)
    (org-with-wide-buffer
     (goto-char (point-min))
     (re-search-forward
      ;; Headline may carry a TODO keyword before the title.
      (concat "^[*]+ \\(?:[A-Za-z]+ \\)?" (regexp-quote title)))
     (buffer-substring-no-properties
      (line-beginning-position) (org-entry-end-position)))))

(defun org-activity-goals-test--clock-count (content)
  "Number of CLOCK lines in entry CONTENT."
  (let ((n 0) (start 0))
    (while (string-match "^CLOCK: \\[" content start)
      (setq n (1+ n) start (match-end 0)))
    n))

(defun org-activity-goals-test--state (file title)
  "The TODO state word of headline TITLE in FILE (nil when none)."
  (let ((content (org-activity-goals-test--entry-content file title)))
    (if (string-match "\\`\\*+ \\([A-Za-z]+\\)" content)
        (match-string 1 content)
      nil)))

(defconst org-activity-goals-test--goal-entry
  "* TODO Read a book
:PROPERTIES:
:ACTIVITY_REGEX: readera
:ACTIVITY_GOAL:  15
:END:
"
  "One goal TODO: 15 minutes of ReadEra-class apps per day.")


;;; Row matching

(ert-deftest org-activity-goals--match-rows-labels-and-packages ()
  ;; Case-insensitive, matches label OR package, floors to minutes.
  (should (equal (org-activity-goals--match-rows
                  "readera"
                  '(("ReadEra" "com.readera" 720)
                    ("ReadEra Classic" "com.readera.classic" 60)
                    ("WhatsApp" "org.whatsapp" 300)))
                 '(13 . (("ReadEra" . 12) ("ReadEra Classic" . 1)))))
  ;; Package-only match still credits the row.
  (should (equal (org-activity-goals--match-rows
                  "^org\\.readera$"
                  '(("Era" "org.readera" 120)
                    ("Mislabel" "org.other" 999)))
                 '(2 . (("Era" . 2))))))

(ert-deftest org-activity-goals--match-rows-bad-regex-matches-nothing ()
  ;; A broken regex must never clock phantom time.
  (should (equal (org-activity-goals--match-rows
                  "[" '(("ReadEra" "com.readera" 720)))
                 '(0 . nil))))

(ert-deftest org-activity-goals--match-rows-empty ()
  (should (equal (org-activity-goals--match-rows "read" nil)
                 '(0 . nil))))


;;; Credit bookkeeping

(ert-deftest org-activity-goals--parse-credit ()
  (should (equal (org-activity-goals--parse-credit "2026-11-29 12")
                 '("2026-11-29" . 12)))
  (should (equal (org-activity-goals--parse-credit nil) '(nil . 0)))
  (should (equal (org-activity-goals--parse-credit "garbage") '(nil . 0))))


;;; The Android rows seam

(ert-deftest org-activity-goals--android-rows-today ()
  (let ((journal (make-temp-file "org-activity-goals-journal" nil ".org")))
    (unwind-protect
        (progn
          (with-temp-file journal
            (insert (concat "* " org-activity-goals-test--today "\n"
                            "| App | Package | Time | Opens | Notif |\n"
                            "|--|\n"
                            "| ReadEra | com.readera | 0:12 | 3 | 0 |\n")))
          (let ((org-activity-android-org-file journal))
            (should (equal (org-activity-goals--android-rows)
                           '(("ReadEra" "com.readera" 720))))))
      (ignore-errors (delete-file journal)))))

(ert-deftest org-activity-goals--android-rows-absent-day ()
  ;; No journal file at all: nil rows, never an error.
  (let ((org-activity-android-org-file
         (make-temp-name "/nonexistent/goals-journal")))
    (should (null (org-activity-goals--android-rows)))))


;;; Sync: crediting, clocking, DONE

(ert-deftest org-activity-goals-sync-credits-clock-and-property ()
  (org-activity-goals-test--with-file
      org-activity-goals-test--goal-entry
    (let ((org-activity-goals-rows-function
           (lambda () '(("ReadEra" "com.readera" 720)))))
      (should (= (org-activity-goals-sync) 12)))
    (let ((content (org-activity-goals-test--entry-content
                    (car org-activity-goals-files) "Read a book")))
      ;; Still open: 12 of 15 minutes.
      (should (equal (org-activity-goals-test--state
                      (car org-activity-goals-files) "Read a book")
                     "TODO"))
      (should (string-match-p
               (concat ":ACTIVITY_CREDIT: "
                       org-activity-goals-test--today " 12")
               content))
      (should (= (org-activity-goals-test--clock-count content) 1))
      (should (string-match-p
               "CLOCK: \\[[^]]*\\]--\\[[^]]*\\] => 0:12" content))
      (should (string-match-p "- Clocked apps: ReadEra 12m" content)))))

(ert-deftest org-activity-goals-sync-marks-done-at-goal ()
  (org-activity-goals-test--with-file
      org-activity-goals-test--goal-entry
    (let ((org-activity-goals-rows-function
           (lambda () '(("ReadEra" "com.readera" 900)))))
      (org-activity-goals-sync))
    (let ((file (car org-activity-goals-files)))
      (should (equal (org-activity-goals-test--state file "Read a book")
                     "DONE"))
      (should (string-match-p
               (concat ":ACTIVITY_CREDIT: "
                       org-activity-goals-test--today " 15")
               (org-activity-goals-test--entry-content
                file "Read a book"))))))

(ert-deftest org-activity-goals-sync-idempotent ()
  (org-activity-goals-test--with-file
      org-activity-goals-test--goal-entry
    (let ((org-activity-goals-rows-function
           (lambda () '(("ReadEra" "com.readera" 900)))))
      (org-activity-goals-sync)
      (org-activity-goals-sync))
    ;; Same usage twice: one clock, one credit write.
    (should (= (org-activity-goals-test--clock-count
                (org-activity-goals-test--entry-content
                 (car org-activity-goals-files) "Read a book"))
               1))))

(ert-deftest org-activity-goals-sync-delta-appends-second-clock ()
  (org-activity-goals-test--with-file
      org-activity-goals-test--goal-entry
    (let ((org-activity-goals-rows-function
           (lambda () '(("ReadEra" "com.readera" 720)))))
      (org-activity-goals-sync))
    ;; Usage grew to the goal: only the 3-minute delta is clocked.
    (let ((org-activity-goals-rows-function
           (lambda () '(("ReadEra" "com.readera" 900)))))
      (org-activity-goals-sync))
    (let ((file (car org-activity-goals-files))
          (content nil))
      (setq content (org-activity-goals-test--entry-content file "Read a book"))
      (should (= (org-activity-goals-test--clock-count content) 2))
      (should (string-match-p "CLOCK: \\[[^]]*\\]--\\[[^]]*\\] => 0:12"
                              content))
      (should (string-match-p "CLOCK: \\[[^]]*\\]--\\[[^]]*\\] => 0:03"
                              content))
      (should (equal (org-activity-goals-test--state file "Read a book")
                     "DONE")))))

(ert-deftest org-activity-goals-sync-day-rollover-resets-credit ()
  (org-activity-goals-test--with-file
      (concat "* TODO Read a book\n"
              ":PROPERTIES:\n"
              ":ACTIVITY_REGEX: readera\n"
              ":ACTIVITY_GOAL:  15\n"
              (concat ":ACTIVITY_CREDIT: 2026-11-01 15\n")
              ":END:\n")
    ;; Yesterday's credit does not count today: fresh 15 minutes.
    (let ((org-activity-goals-rows-function
           (lambda () '(("ReadEra" "com.readera" 900)))))
      (should (= (org-activity-goals-sync) 15)))
    (let ((file (car org-activity-goals-files)))
      (should (equal (org-activity-goals-test--state file "Read a book")
                     "DONE"))
      (should (string-match-p
               (concat ":ACTIVITY_CREDIT: "
                       org-activity-goals-test--today " 15")
               (org-activity-goals-test--entry-content file "Read a book"))))))

(ert-deftest org-activity-goals-sync-auto-done-disabled ()
  (org-activity-goals-test--with-file
      org-activity-goals-test--goal-entry
    (let ((org-activity-goals-auto-done nil)
          (org-activity-goals-rows-function
           (lambda () '(("ReadEra" "com.readera" 900)))))
      (org-activity-goals-sync))
    ;; Goal reached but the flip is off: clocked, still TODO.
    (should (equal (org-activity-goals-test--state
                    (car org-activity-goals-files) "Read a book")
                   "TODO"))))

(ert-deftest org-activity-goals-sync-skips-non-goal-and-done-entries ()
  (org-activity-goals-test--with-file
      "* TODO No goal property here
* DONE Read a book
:PROPERTIES:
:ACTIVITY_REGEX: readera
:ACTIVITY_GOAL:  15
:END:
"
    (let ((org-activity-goals-rows-function
           (lambda () '(("ReadEra" "com.readera" 900)))))
      (should (= (org-activity-goals-sync) 0)))
    (let ((file (car org-activity-goals-files)))
      (should (null (string-match-p
                     "CLOCK:"
                     (org-activity-goals-test--entry-content
                      file "No goal property here"))))
      (should (null (string-match-p
                     "CLOCK:"
                     (org-activity-goals-test--entry-content
                      file "Read a book")))))))

(ert-deftest org-activity-goals-sync-non-matching-usage-credits-nothing ()
  (org-activity-goals-test--with-file
      org-activity-goals-test--goal-entry
    (let ((org-activity-goals-rows-function
           (lambda () '(("WhatsApp" "org.whatsapp" 3600)))))
      (should (= (org-activity-goals-sync) 0)))
    (should (null (string-match-p
                   "CLOCK:"
                   (org-activity-goals-test--entry-content
                    (car org-activity-goals-files) "Read a book"))))))

(ert-deftest org-activity-goals-sync-repeating-task-resets-todo ()
  ;; The everyday-habit case: DONE on a repeater must re-file itself
  ;; as TODO for the next day while the clock stays behind.
  (org-activity-goals-test--with-file
      (concat "* TODO Read a book\n"
              "SCHEDULED: <2026-11-28 Sat .+1d>\n"
              ":PROPERTIES:\n"
              ":ACTIVITY_REGEX: readera\n"
              ":ACTIVITY_GOAL:  15\n"
              ":END:\n")
    (let ((org-log-repeat nil)
          (org-activity-goals-rows-function
           (lambda () '(("ReadEra" "com.readera" 900)))))
      (org-activity-goals-sync))
    (let ((content (org-activity-goals-test--entry-content
                    (car org-activity-goals-files) "Read a book")))
      ;; org-todo + the repeater: reset to TODO, date shifted forward.
      (should (string-match-p "\\`\\*+ TODO Read a book" content))
      (should (string-match-p "SCHEDULED: <2026-11-3[01]" content))
      ;; The credited clock survives the state change.
      (should (= (org-activity-goals-test--clock-count content) 1))
      (should (string-match-p
               (concat ":ACTIVITY_CREDIT: "
                       org-activity-goals-test--today " 15")
               content)))))

;;; test-goals.el ends here
