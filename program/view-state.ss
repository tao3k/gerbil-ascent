;;; -*- Gerbil -*-
;;; SPDX-FileCopyrightText: 2026 tao3k team and Contributors
;;; SPDX-License-Identifier: Apache-2.0 AND LGPL-2.1-or-later
;;; Publication over one relation owner's staged representation. The frozen
;;; total/delta and their counts move together; no concrete UF membership map.
(import :gerbil-ascent/core/relation-view
        (only-in "view-replay.ss" gerbil-ascent-small-journal-export)
        (only-in :clan/poo/object .ref)
        (only-in :gerbil-ascent/table/storage gerbil-ascent-canonical-view-storage-provider?
                 gerbil-ascent-storage-view-extension! gerbil-ascent-storage-freeze-view
                 gerbil-ascent-storage-publish-view! gerbil-ascent-storage-eqrel-state?)
        (only-in :gerbil-ascent/table/eqrel gerbil-ascent-eqrel-state gerbil-ascent-eqrel-replay-insert!)
        (only-in :gerbil-ascent/table/trrel-uf gerbil-ascent-trrel-uf-state gerbil-ascent-trrel-uf-replay-insert!)
        (only-in :gerbil-ascent/table/provider gerbil-ascent-canonical-hash-index-provider?))
(export view-routing-state view-event gerbil-ascent-view-journal-event gerbil-ascent-view-export-cut
        gerbil-ascent-view-relation? gerbil-ascent-stage-view!
        gerbil-ascent-commit-view! gerbil-ascent-empty-view gerbil-ascent-add-frontier
        gerbil-ascent-frontier-count
        make-view-routing-state gerbil-ascent-initialize-view-cuts! gerbil-ascent-route-view-sources!)
;; Checked eqrel injections retain only a private quota witness until publication.
;; Their concrete delta comes from the owner's component cut, not a tuple cache.
(defstruct staged-frontier-count (count) final: #t)
(def (gerbil-ascent-frontier-count frontier)
  (if (staged-frontier-count? frontier) (staged-frontier-count-count frontier)
      (gerbil-ascent-row-count frontier)))
(def gerbil-ascent-empty-view (gerbil-ascent-explicit-view [] 0))

;; Evaluation-local buffers are shared only with their engine. Frozen cuts and
;; their source generation retain no mutable routing state after publication.
(defstruct view-routing-state (storage all delta versions names generation journals routing) final: #t)
(def (initial-delta (view :~ relation-view?) (name : :symbol) generation (revision : :fixnum))
  (gerbil-ascent-view-with-export
    (gerbil-ascent-view-bind view name generation revision 'delta)
    (lambda () (reverse (gerbil-ascent-view-rows view)))))
;;; Both source publication paths bind one journal-backed cut to the same
;;; generation/revision. The delta shares its exporter, never live routing state.
(def (publish-source-cut! (state :- view-routing-state) (index : :fixnum) (view :~ relation-view?) (revision : :fixnum))
  (let* ((name (vector-ref (view-routing-state-names state) index))
         (generation (view-routing-state-generation state))
         (frozen (gerbil-ascent-view-export-cut view
                   (vector-ref (view-routing-state-journals state) index)
                   (gerbil-ascent-storage-eqrel-state?
                     (vector-ref (view-routing-state-storage state) index))))
         (total (gerbil-ascent-view-bind frozen name generation revision 'total)))
    (vector-set! (view-routing-state-all state) index total)
    (vector-set! (view-routing-state-delta state) index
      (initial-delta frozen name generation revision))))
(def (gerbil-ascent-initialize-view-cuts! (relations : :list) (eligible? : :procedure) (state :- view-routing-state))
  (let ((all (view-routing-state-all state))
        (journals (view-routing-state-journals state)))
    ;; The admitted schema and declaration list have matching dense positions.
    ;; Traverse them together; do not rescan the list for each eligible owner.
    (for-each (lambda (relation index)
      (when (eligible? index)
        (vector-set! journals index
          (list (gerbil-ascent-view-journal-event 'source (.ref relation 'rows))))
        (publish-source-cut! state index
          (if (relation-view? (vector-ref all index)) (vector-ref all index) gerbil-ascent-empty-view) 0)))
      relations
      (iota (vector-length all)))))
(def (gerbil-ascent-route-view-sources! (rule-plans : :list) (eligible? : :procedure) (state :- view-routing-state))
  (let ((all (view-routing-state-all state)) (routing (view-routing-state-routing state))
        (storage (view-routing-state-storage state)) (versions (view-routing-state-versions state)))
    ;; Fixed literal keys need one filter; bound variables can request many
    ;; keys. The caller admits sources and validates plans before inspection.
    (for-each (lambda (rule)
      (for-each (lambda (clause)
        (when (eq? (vector-ref clause 0) 'atom)
          (let* ((atom (vector-ref clause 1)) (index (vector-ref atom 0)))
            (when (and (eligible? index)
                       ;; indexed-atom already owns the exact ordered key terms.
                       ;; Consume that projection instead of rediscovering it.
                       (ormap (lambda (term) (not (eq? (car term) 'literal)))
                              (vector-ref atom 4)))
              (vector-set! routing index #t))))) (vector-ref rule 1))) rule-plans)
    (for-each (lambda (index)
      (when (vector-ref routing index)
        (publish-source-cut! state index
          (gerbil-ascent-storage-freeze-view (vector-ref storage index) #t)
          (vector-ref versions index))))
      (iota (vector-length all)))))
(def (gerbil-ascent-view-relation? storage index) => :boolean
  (if (and (gerbil-ascent-canonical-view-storage-provider? storage)
           (gerbil-ascent-canonical-hash-index-provider? index))
    #t #f))
;; : (-> StagedFrontier StagedFrontier StagedFrontier)
(def (gerbil-ascent-add-frontier old frontier)
  (cond ((= (gerbil-ascent-frontier-count frontier) 0) old)
        ((= (gerbil-ascent-frontier-count old) 0) frontier)
        ((or (staged-frontier-count? old) (staged-frontier-count? frontier))
         (make-staged-frontier-count (+ (gerbil-ascent-frontier-count old) (gerbil-ascent-frontier-count frontier))))
        (else (gerbil-ascent-view-union old frontier))))
(def (gerbil-ascent-stage-view! state (row : :list) (budget : :real) check)
  (let (frontier (gerbil-ascent-storage-view-extension! state row budget))
    (when check (gerbil-ascent-for-each-row check frontier))
    (if (gerbil-ascent-storage-eqrel-state? state)
      (make-staged-frontier-count (gerbil-ascent-row-count frontier)) frontier)))
(def (gerbil-ascent-commit-view! (index : :fixnum) state frontier (all : :vector) (delta : :vector)
                                 (all-size : :vector) (delta-size : :vector)
                                 (all-version : :vector) (delta-version : :vector)
                                 (name : :symbol) generation (events : :list) (indexed? #f))
  (call-with-values
    (lambda () (gerbil-ascent-storage-publish-view! state frontier (gerbil-ascent-frontier-count frontier) indexed?))
    (lambda (carrier change-carrier)
      (let* ((revision (+ 1 (vector-ref all-version index)))
             (eqrel? (gerbil-ascent-storage-eqrel-state? state))
             (total (gerbil-ascent-view-export-cut
                      (gerbil-ascent-view-bind carrier name generation revision 'total) events eqrel?))
             (change (gerbil-ascent-view-with-export
                      (gerbil-ascent-view-bind change-carrier name generation revision 'delta)
                      (lambda () (reverse! (export-events events (relation-view-count total)
                        (- (relation-view-count total) (relation-view-count change-carrier)) #t eqrel?))))))
        (vector-set! all index total)
        (vector-set! delta index change)
        (vector-set! all-size index (relation-view-count total))
        (vector-set! delta-size index (relation-view-count change))
        (vector-set! all-version index revision)
        (vector-set! delta-version index (+ 1 (vector-ref delta-version index)))))))

(defstruct view-event (kind rows eqrel?) final: #t)
;; Injection spines are detached; source recovery uses its separate source log.
(def (gerbil-ascent-view-journal-event (kind : :symbol) (rows : :list) (eqrel? #f)) => view-event
  (make-view-event kind (map (lambda (row) (map values row)) rows) eqrel?))
(def (gerbil-ascent-view-export-cut (view :~ relation-view?) (events : :list) (eqrel? #f))
  (gerbil-ascent-view-with-export view
    (lambda () (export-events events (relation-view-count view) 0 #f
                 (or eqrel? (and (pair? events) (view-event-eqrel? (car events))))))))
;; Source frontiers stream directly into output. Only derived rounds need their
;; legacy batch reversal. Delta cuts replay old injections without expanding
;; their pairs, then export precisely the contiguous admitted suffix.
(def (export-events (events : :list) (budget : :real) (skip : :fixnum) (delta? #f) (eqrel? #f))
  (or (and (not eqrel?) (gerbil-ascent-small-journal-export events view-event-kind view-event-rows budget skip delta?))
      (replay-events events budget skip delta? eqrel?)))
(def (replay-events (events : :list) (budget : :real) (skip : :fixnum) delta? eqrel?)
      (let ((state (if eqrel? (gerbil-ascent-eqrel-state) (gerbil-ascent-trrel-uf-state))) (output []) (admitted 0) (previous #f))
        (def insert! (if eqrel? gerbil-ascent-eqrel-replay-insert! gerbil-ascent-trrel-uf-replay-insert!))
        (def injections (and (not eqrel?) (make-hash-table)))
        (for-each (lambda (event)
          (let ((batch []) (derived? (and (not delta?) (eq? (view-event-kind event) 'derived))))
            (def emit
              (if derived? (lambda (stored) (set! batch (cons stored batch)))
                           (lambda (stored) (set! output (cons stored output)))))
            ;; The writer is synchronous and invocation-owned. Whole injection
            ;; admission precedes emission; skipped deltas still update replay state.
            (def (writer needed)
              (let (next (+ admitted needed))
                (begin0
                  (and (> next skip)
                    (begin
                      (when (> skip admitted) (error "ASCENT ordered delta splits an injection frontier"))
                      emit))
                  (set! admitted next))))
            ;; Successful UF injections remain admitted throughout this
            ;; monotone invocation. Bound the witness independently of journal
            ;; length; every occurrence still visits the count transition.
            (for-each (lambda (row)
              (if (or (equal? previous row) (and injections (hash-get injections row)))
                (writer 0)
                (begin (insert! state row budget writer)
                       (when (and injections (< (hash-length injections) 256))
                         (hash-put! injections row #t))))
              (set! previous row))
              (view-event-rows event))
            ;; The legacy round walks reversed pending rows then prepends them;
            ;; source/append instead prepend each arrival directly.
            (when derived? (set! output (append! (reverse! batch) output)))))
          (reverse events))
        ;; Only fresh collector spines are reversed; journal/member spines and
        ;; immutable held cuts are never passed to destructive list operations.
        (reverse! output)))
