;;; -*- Gerbil -*-
;;; SPDX-FileCopyrightText: 2026 tao3k team and Contributors
;;; SPDX-License-Identifier: Apache-2.0 AND LGPL-2.1-or-later

;;; Publish persistent ordered rows. A retained engine owns the optional cache;
;;; every publication owns its vector. Promises close only persistent row roots;
;;; unchanged roots share a promise without retaining membership or index state.
;;; Slot zero carries the invocation deadline and is never captured by results.
(import :gerbil-ascent/core/relation-view
        (only-in :gerbil-ascent/core/view-value gerbil-ascent-ordered-binary-row-parts?
                 gerbil-ascent-ordered-binary-copy! gerbil-ascent-ordered-binary-pages)
        (only-in :std/iter for for/fold in-range)
        (only-in :std/list/list-builder with-list-builder)
        (only-in :gerbil-ascent/core/execution-control ascent-execution-checkpoint!)
        (only-in :clan/poo/object .o .ref))
(export owned-publication ordered-row-cut gerbil-ascent-publication-cache gerbil-ascent-publish-rows
        gerbil-ascent-snapshot-rows gerbil-ascent-snapshot-sizes
        gerbil-ascent-result-observation gerbil-ascent-public-snapshot-rows
        gerbil-ascent-visit-snapshot! gerbil-ascent-make-published-result)
;; Internal handoff only: public Result methods continue to detach row spines.
(export gerbil-ascent-make-owned-result gerbil-ascent-publication-reader gerbil-ascent-publication-size)
(defstruct owned-publication (result snapshots sizes position-of) final: #t)

(export gerbil-ascent-result-complete? gerbil-ascent-materialize-result
        gerbil-ascent-result-row-units)
;; A private choice token identifies one completed cut. Its promise retains
;; detached metadata and persistent row roots, never the live evaluator.
(defstruct deferred-result (sizes materialize) final: #t)

(def (gerbil-ascent-result-complete? result) => :boolean
  (if (or (deferred-result? result) (.ref result 'finished)) #t #f))

(def (gerbil-ascent-materialize-result result)
  (if (deferred-result? result) (force (deferred-result-materialize result)) result))

(def (gerbil-ascent-result-row-units result)
  (if (deferred-result? result)
    (let (sizes (deferred-result-sizes result))
      (for/fold (units 0) (index (in-range (vector-length sizes)))
        (+ units 1 (vector-ref sizes index))))
    (foldl (lambda (entry units) (+ units 1 (cdr entry))) 0
           ((.ref result 'relation-sizes)))))

;; Private cut identity. Only detached row copies leave this module.
(export make-ordered-row-cut ordered-row-cut-delta)
(defstruct ordered-row-cut (root size) final: #t)

;; Return the old size and the new chronological rows, or #f if this
;; publication does not extend the previous one by an exact shared suffix.
(def (ordered-row-cut-delta (current :- ordered-row-cut) (previous #f))
  (let ((before (if previous (ordered-row-cut-size previous) 0))
        (tail (if previous (ordered-row-cut-root previous) [])))
    (let scan ((remaining (- (ordered-row-cut-size current) before))
               (rows (ordered-row-cut-root current)) (added []))
      (cond
       ((zero? remaining) (and (eq? rows tail) (cons before added)))
       ((and (> remaining 0) (pair? rows))
        (ascent-execution-checkpoint!)
        (scan (- remaining 1) (cdr rows) (cons (map identity (car rows)) added)))
       (else #f)))))

(def (gerbil-ascent-publication-size publication completed (name : :symbol))
  (and (owned-publication? publication)
       (using (publication :- owned-publication)
         (and (eq? completed publication.result)
              (vector-ref publication.sizes (publication.position-of name))))))

(def (gerbil-ascent-publication-reader publication completed)
  (and (owned-publication? publication)
       (using (publication :- owned-publication)
         (and (eq? completed publication.result)
              (lambda (name)
                (gerbil-ascent-snapshot-rows
                 (vector-ref publication.snapshots (publication.position-of name))))))))

(def (gerbil-ascent-make-owned-result (names : :vector) (arity : :vector)
                                    (snapshots : :vector) (sizes : :vector)
                                    (representations : :list) (observation : :vector)
                                    (position-of : :procedure) complete? session?
                                    (detach session?) (defer? #f))
  (def (materialize)
    (gerbil-ascent-make-published-result names arity snapshots sizes
      representations observation position-of complete? detach))
  (let (result (if (and defer? session? complete?)
                 (make-deferred-result sizes (delay (materialize)))
                 (materialize)))
    (values result (and session? (make-owned-publication result snapshots sizes position-of)))))

;; gerbil-ascent-publication-cache
;;   | doc m%
;;       Allocate private root and promise vectors for one retained engine. The cache
;;       is never attached to a public result or shared across engines.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-publication-cache 2)
;;       ;; => private roots and ordered rows for two relations
;;       ```
;;     %
(def (gerbil-ascent-publication-cache (count : :fixnum)) => :vector
  (vector #f (make-vector count #f) (make-vector count #f)))

;; gerbil-ascent-publish-rows
;;   | doc m%
;;       Publish a fresh vector of lazy row snapshots and reuse a promise only when
;;       the engine's persistent row root is unchanged. Engine-owned append
;;       prefixes and lattice replacement always change that root.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-publish-rows (vector '((2) (1)))
;;                                  (gerbil-ascent-publication-cache 1))
;;       ;; => a fresh vector whose promise yields '((1) (2))
;;       ```
;;     %
(def (gerbil-ascent-publish-rows (all : :vector) (cache : :vector) (sizes #f))
  (let (snapshots (make-vector (vector-length all) []))
    (publish-index! all (vector-ref cache 1) (vector-ref cache 2) snapshots 0 sizes)
    snapshots))

(def (publish-index! (all : :vector) (roots : :vector) (ordered : :vector)
                     (snapshots : :vector) (index : :fixnum) sizes)
  (when (< index (vector-length all))
    (let (rows (vector-ref all index))
      (unless (eq? rows (vector-ref roots index))
        (vector-set! ordered index (if (relation-view? rows) rows
                                    (gerbil-ascent-lazy-explicit-view (delay (reverse rows))
                                      (if sizes (vector-ref sizes index) (length rows)))))
        (vector-set! roots index rows))
      (vector-set! snapshots index (vector-ref ordered index)))
    (publish-index! all roots ordered snapshots (+ index 1) sizes)))

;; : (forall (a) (-> (U [a] (Promise [a])) [a]))
;; : (-> RowSnapshot Rows)
(def (gerbil-ascent-snapshot-rows rows)
  (cond ((relation-view? rows) (gerbil-ascent-view-rows rows))
        ((promise? rows) (force rows)) (else rows)))

;; Retained engine and Actor source-cut roots are read-only. Public snapshots
;; detach the row and list spines when their ownership requires it.
(def (gerbil-ascent-public-snapshot-rows snapshot detach?)
  (let (stored (gerbil-ascent-snapshot-rows snapshot))
    (if (and detach? (not (relation-view? snapshot)))
      (map (lambda (row) (map identity row)) stored) stored)))

;; gerbil-ascent-snapshot-sizes
;;   | doc m%
;;       Read ordinary counts from the same memoized row views as rows-of.
;;       Name and snapshot vectors belong to this published result.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-snapshot-sizes (vector 'item) (vector '((1) (2))))
;;       ;; => '((item . 2))
;;       ```
;;     %
(def (gerbil-ascent-snapshot-sizes (names : :vector) (snapshots : :vector))
  (map (lambda (name rows)
         (cons name (if (relation-view? rows) (relation-view-count rows)
                                (length (gerbil-ascent-snapshot-rows rows)))))
       (vector->list names) (vector->list snapshots)))

;; gerbil-ascent-result-observation
;;   | doc m%
;;       Freeze execution path, reused names, plan count and observed timings.
;;       Published metadata retains no mutable frames, ticks or prior result.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-result-observation #f '#(edge) '#(()) #f)
;;       ;; => #(stratified-semi-naive () 0 #f)
;;       ```
;;     %
(def (gerbil-ascent-result-observation affected (names : :vector) (active : :vector) rule-ticks) => :vector
  (vector
   (if affected 'stratified-dependency-invalidation 'stratified-semi-naive)
   (if affected
       (filter-map (lambda (index) (and (not (vector-ref affected index))
                                       (vector-ref names index)))
                   (iota (vector-length names))) [])
   (apply + (map length (vector->list active)))
   (and rule-ticks
        (map (lambda (ticks) (quotient (* ticks 1000000000) (jiffies-per-second)))
             (vector->list rule-ticks)))))

;; Traverse one published cut with checked ordinal keys. Invocation-local row
;; spines keep callback mutation separate from retained roots. Frozen Providers
;; retain their indexed selection instead of forcing complete ordered export.
(def (gerbil-ascent-visit-snapshot! snapshot (width : :fixnum) columns key (consume : :procedure)
                                    (fields? #f))
  (unless (and (list? columns) (list? key) (= (length columns) (length key))
               (andmap (lambda (column)
                         (and (exact-integer? column) (<= 0 column) (< column width))) columns))
    (error "ASCENT result selection requires in-range columns and matching keys"))
  (unless (boolean? fields?)
    (error "ASCENT result fields? must be a boolean" fields?))
  (cond
    ((and fields? (= width 2) (gerbil-ascent-admitted-row-parts? snapshot))
     (gerbil-ascent-visit-view-parts! snapshot columns key
       (lambda (prefix left right)
         (if (null? prefix)
           (consume left right)
           (apply consume (append prefix (list left right)))))))
    ((relation-view? snapshot)
     (gerbil-ascent-for-each-row
       (if fields? (lambda (row) (apply consume row)) consume)
       (gerbil-ascent-view-select snapshot columns key)))
    (else
     (for-each (lambda (row)
       (when (andmap (lambda (column value) (equal? (list-ref row column) value)) columns key)
         (if fields? (apply consume row) (consume (map identity row)))))
       (gerbil-ascent-snapshot-rows snapshot)))))

;; Result accessors close over one published cut, never an engine's mutable
;; relation buffers. Name resolution and immutable scalar contracts are supplied
;; by admission; callback row spines are copied by the snapshot visitor.
(def (gerbil-ascent-make-published-result (names : :vector) (arity : :vector)
                                          (snapshots : :vector) (sizes : :vector)
                                          (representations : :list) (observation : :vector)
                                          (position-of : :procedure) complete? detach)
  (.o (relation-names (vector->list names))
      (finished complete?)
      (evaluation-path (vector-ref observation 0))
      (reused-relations (vector-ref observation 1))
      (active-rule-count (vector-ref observation 2))
      (rule-time-nanoseconds (vector-ref observation 3))
      (representation-observation
       (lambda () (map (lambda (row) (map values row)) representations)))
      (relation-sizes
       (lambda ()
         (with-list-builder (collect!)
           (for (index (in-range (vector-length names)))
             (collect! (cons (vector-ref names index) (vector-ref sizes index)))))))
      (visit-rows (lambda (name columns key consume fields?: (fields? #f))
        (let (index (position-of name))
          (gerbil-ascent-visit-snapshot! (vector-ref snapshots index)
            (vector-ref arity index) columns key consume fields?))))
      (with-ordered-binary-fields
       (lambda (name receive (copy? #f))
         (and complete?
              (let* ((index (position-of name)) (view (vector-ref snapshots index)))
                (and (= (vector-ref arity index) 2)
                     (gerbil-ascent-ordered-binary-row-parts? view)
                     (let ((count (relation-view-count view))
                           (visit (lambda (consume)
                                    (gerbil-ascent-visit-admitted-view-parts! view [] []
                                      (lambda (_prefix left right) (consume left right))))))
                       (if copy?
                         (receive count visit (gerbil-ascent-ordered-binary-copy! view))
                         (receive count visit))))))))
      (with-ordered-binary-pages
       (lambda (name receive)
         (and complete?
              (let (index (position-of name))
                (and (= (vector-ref arity index) 2)
                     (gerbil-ascent-ordered-binary-pages (vector-ref snapshots index) receive))))))
      (rows-of (lambda (name)
        (let (index (position-of name))
          (gerbil-ascent-public-snapshot-rows (vector-ref snapshots index)
            (if (vector? detach) (vector-ref detach index) detach)))))))
