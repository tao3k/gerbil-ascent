;;; -*- Gerbil -*-
;;; SPDX-FileCopyrightText: 2026 tao3k team and Contributors
;;; SPDX-License-Identifier: Apache-2.0 AND LGPL-2.1-or-later


;;; Checked retained updates and transaction admission. The native Session owns rollback.
(import (only-in "scheme-snapshot.ss" relational-snapshot-program)
        (only-in "scheme-query.ss" relational-export
                 make-relational-solution make-relational-program-solution)
        (only-in "scheme-checked.ss" relational-copy-row relational-copy-rows)
        (only-in "session.ss" gerbil-ascent-open-session gerbil-ascent-open-session/choice
                 gerbil-ascent-session-append-source! gerbil-ascent-session-replace-source!
                 gerbil-ascent-session-replace-sources! gerbil-ascent-session-run)
        (only-in "types.ss" GerbilAscentFragmentContract)
        (only-in "result.ss" gerbil-ascent-result-complete?)
        (only-in :clan/poo/object .ref)
        (only-in :clan/poo/type validate)
        (only-in :std/list/list find))
(export relational-session relational-program-session relational-open-session relational-open-program-session
        relational-open-program-session/choice
        relational-session-append-source! relational-session-replace-source!
        relational-session-replace-sources! relational-session-transaction!
        relational-session-prepare-transaction relational-session-prepare-replacements
        relational-session-run
        relational-program-append-source! relational-program-replace-source!
        relational-program-transaction! relational-program-session-run)

(defstruct relational-session (engine source-arities) final: #t)
(defstruct relational-program-session (engine source-arities) final: #t)

;;; Retained sessions accept replacements only through exported source
;;; handles. The old session owns rollback after an update or solve fails.
(def (relational-source-arities snapshot)
  (let (sources (.ref snapshot 'source-handles))
    (map (lambda (name)
           (let (relation
                 (find (lambda (candidate)
                         (eq? (.ref candidate 'name) name))
                       (.ref snapshot 'relations)))
             (unless relation
               (error "relational source has no declaration" name))
             (cons name (.ref relation 'arity))))
         sources)))

(def (relational-open-session program) => relational-session
  (let* ((snapshot (relational-snapshot-program program))
         (arities (relational-source-arities snapshot)))
    (make-relational-session
     (gerbil-ascent-open-session snapshot)
     arities)))

(def (relational-open-program-session program) => relational-program-session
  (open-program-session program #f #f))

(def (relational-open-program-session/choice program receive (defer-result? #f)) => relational-program-session
  (open-program-session program receive defer-result?))

(def (open-program-session program receive-choice-operations defer-result?) => relational-program-session
  (let* ((snapshot (relational-snapshot-program program))
         (arities (relational-source-arities snapshot)))
    ;; Compiled programs may contain derived relations. Their query handles
    ;; are not update authority: every checked mutation uses this immutable
    ;; source-only arity list, shared with fragment Sessions below.
    (make-relational-program-session
     (if receive-choice-operations
       (gerbil-ascent-open-session/choice snapshot receive-choice-operations defer-result?)
       (gerbil-ascent-open-session snapshot))
     arities)))

(def (relational-replace-source/checked! engine (arities : :list) name rows)
  (let (arity (and (symbol? name) (assq name arities)))
    (unless arity
      (error "relation is not a source in this session" name))
    (let (copied (relational-copy-rows rows (cdr arity)))
      ;; The checked copy already validates every row and owns its list spine.
      (gerbil-ascent-session-replace-source! engine name copied)
      (void))))

;;; Insert one checked source row into the retained positive session. The
;;; underlying session decides whether its admitted plan can reuse deltas;
;;; a caller still observes results only after a completed run.
(def (relational-append-source/checked! engine (arities : :list) name row)
  (let (arity (and (symbol? name) (assq name arities)))
    (unless arity
      (error "relation is not a source in this session" name))
    (let (copied (relational-copy-row row (cdr arity)))
      (gerbil-ascent-session-append-source! engine name copied)
      (void))))

(def (relational-session-append-source! session fragment label row)
  (unless (relational-session? session)
    (error "relational source append requires a session" session))
  (validate GerbilAscentFragmentContract fragment)
  (let* ((name (relational-export fragment label))
         (arity (assq name (relational-session-source-arities session))))
    (unless (and (memq name (.ref fragment 'source-handles)) arity)
      (error "relational export is not a source in this session" label))
    (relational-append-source/checked!
     (relational-session-engine session)
     (relational-session-source-arities session) name row)))

(def (relational-session-replace-source! session fragment label rows)
  (unless (relational-session? session)
    (error "relational source replacement requires a session" session))
  (validate GerbilAscentFragmentContract fragment)
  (let* ((name (relational-export fragment label))
         (arity (assq name (relational-session-source-arities session))))
    (unless (and (memq name (.ref fragment 'source-handles)) arity)
      (error "relational export is not a source in this session" label))
    (relational-replace-source/checked!
     (relational-session-engine session)
     (relational-session-source-arities session) name rows)))

;;; Both named programs and composed fragments share one checked source
;;; replacement boundary. Nothing enters the Session before all rows have
;;; been copied and every source name has passed arity and uniqueness checks.
(def (relational-checked-replacements (arities : :list) entries)
  (unless (and (list? entries) (pair? entries))
    (error "relational transaction requires source updates" entries))
  (let (seen (make-hash-table-eq))
    (map
     (lambda (entry)
       (unless (and (pair? entry) (symbol? (car entry)))
         (error "invalid relational source update" entry))
       (let* ((name (car entry))
              (arity (assq name arities)))
         (unless arity
           (error "relation is not a source in this session" name))
         (when (hash-get seen name)
           (error "duplicate relational transaction source" name))
         (hash-put! seen name #t)
         (let (rows (relational-copy-rows (cdr entry) (cdr arity)))
           (cons name rows))))
     entries)))

;;; Resolve exported source authority before reading any proposed rows.
(def (relational-session-source-name (session :- relational-session) fragment label)
  (let (name (relational-export fragment label))
    (unless (and (memq name (.ref fragment 'source-handles))
                 (assq name (relational-session-source-arities session)))
      (error "relational export is not a source in this session" label))
    name))

;;; Updates are (fragment label rows) triples. The returned solution is
;;; complete, or the previous completed snapshot remains current.
(def (relational-session-transaction! session updates)
  (unless (relational-session? session)
    (error "relational transaction requires a session" session))
  (unless (and (list? updates) (pair? updates))
    (error "relational transaction requires source updates" updates))
  (let (entries
        (map
         (lambda (update)
           (unless (and (list? update) (= (length update) 3)
                        (symbol? (cadr update)))
             (error "invalid relational transaction update" update))
           (cons (relational-session-source-name
                  session (car update) (cadr update))
                 (caddr update)))
         updates))
    (relational-session-commit-entries! session entries)))

;;; Both dynamic and prepared transactions use the same complete admission
;;; and native commit boundary. Selection never authorizes unchecked rows.
(def (relational-session-commit-entries! (session :- relational-session) (entries : :list))
  (make-relational-solution
   (gerbil-ascent-session-replace-sources!
    (relational-session-engine session)
    (relational-checked-replacements
     (relational-session-source-arities session) entries))))

;; relational-session-prepare-transaction
;;   | doc m%
;;       Fix an ordered nonempty source checklist for one retained Session.
;;       Preparation resolves authority without changing rows or running the
;;       engine. The returned function accepts one row batch per source and
;;       commits all updates through the ordinary checked transaction owner.
;;       Duplicate sources are errors, including aliases across fragments.
;;
;;       # Examples
;;       ```scheme
;;       (def replace-input
;;         (relational-session-prepare-transaction session
;;           (list (list fragment 'edge))))
;;       (replace-input (list '((0 1) (1 2))))
;;       ```
;;     %
(def (relational-session-prepare-transaction session sources) => :procedure
  (unless (relational-session? session)
    (error "relational transaction requires a session" session))
  (unless (and (list? sources) (pair? sources))
    (error "prepared transaction requires source selections" sources))
  (let* ((seen (make-hash-table-eq))
         (names
          (map
           (lambda (source)
             (unless (and (list? source) (= (length source) 2)
                          (symbol? (cadr source)))
               (error "invalid prepared transaction source" source))
             (let (name (relational-session-source-name
                         session (car source) (cadr source)))
               (when (hash-get seen name)
                 (error "duplicate relational transaction source" name))
               (hash-put! seen name #t)
               name))
           sources))
         (count (length names)))
    (lambda (batches)
      (unless (and (list? batches) (= (length batches) count))
        (error "prepared transaction requires one row batch per source" batches))
      (relational-session-commit-entries!
       session (map cons names batches)))))

;; relational-session-prepare-replacements
;;   | doc m%
;;       Retain one fragment's batch writer in a fixed Session. Repeated
;;       ordered source checklists reuse their checked transaction selection.
;;       Only the latest successful selection is retained, never caller rows
;;       or results. A new checklist is fully resolved before replacing it.
;;
;;       # Examples
;;       ```scheme
;;       (def replace-sources
;;         (relational-session-prepare-replacements session fragment))
;;       (replace-sources (list (cons 'edge '((0 1)))))
;;       (replace-sources (list (cons 'edge '((1 2)))))
;;       ```
;;     %
(def (relational-session-prepare-replacements session fragment) => :procedure
  (unless (relational-session? session)
    (error "relational transaction requires a session" session))
  (validate GerbilAscentFragmentContract fragment)
  (let (last-preparation #f)
    (lambda (replacements)
      (unless (and (list? replacements) (pair? replacements))
        (error "relational transaction requires source updates" replacements))
      (let* ((labels
              (map (lambda (replacement)
                     (unless (and (pair? replacement)
                                  (symbol? (car replacement)))
                       (error "invalid relational source replacement" replacement))
                     (car replacement))
                   replacements))
             (previous last-preparation)
             (transaction
              (if (and previous (equal? labels (car previous)))
                (cdr previous)
                (let (prepared
                      (relational-session-prepare-transaction
                       session (map (lambda (label) (list fragment label)) labels)))
                  ;; Selection failure leaves the previous valid entry intact.
                  ;; Publish key and factory together as one owned cache entry.
                  (set! last-preparation (cons labels prepared))
                  prepared))))
        ;; A cached selection never skips current row admission or publication.
        (transaction (map cdr replacements))))))

;;; Single-fragment batches use the same cross-fragment transaction owner.
(def (relational-session-replace-sources! session fragment replacements)
  (unless (list? replacements)
    (error "relational batch replacements must be a list" replacements))
  (relational-session-transaction!
   session
   (map
    (lambda (replacement)
      (unless (and (pair? replacement) (symbol? (car replacement)))
        (error "invalid relational source replacement" replacement))
      (list fragment (car replacement) (cdr replacement)))
    replacements)))

(def (relational-program-replace-source! session name rows)
  (unless (relational-program-session? session)
    (error "named source replacement requires a program session" session))
  (relational-replace-source/checked!
   (relational-program-session-engine session)
   (relational-program-session-source-arities session) name rows))

(def (relational-program-append-source! session name row)
  (unless (relational-program-session? session)
    (error "named source append requires a program session" session))
  (relational-append-source/checked!
   (relational-program-session-engine session)
   (relational-program-session-source-arities session) name row))

;;; The direct named program uses the same atomic Session transaction and
;;; row checks. Its result retains the distinct named-solution query type.
(def (relational-program-transaction! session replacements)
  (unless (relational-program-session? session)
    (error "named transaction requires a program session" session))
  (make-relational-program-solution
   (gerbil-ascent-session-replace-sources!
    (relational-program-session-engine session)
    (relational-checked-replacements
     (relational-program-session-source-arities session)
     replacements))))

(def (relational-session-result engine)
  (let (result (gerbil-ascent-session-run engine))
    (unless (gerbil-ascent-result-complete? result)
      (error "relational session did not complete"))
    result))

(def (relational-session-run session)
  (unless (relational-session? session)
    (error "relational run requires a session" session))
  (make-relational-solution
   (relational-session-result (relational-session-engine session))))

(def (relational-program-session-run session)
  (unless (relational-program-session? session)
    (error "named run requires a program session" session))
  (make-relational-program-solution
   (relational-session-result
    (relational-program-session-engine session))))
