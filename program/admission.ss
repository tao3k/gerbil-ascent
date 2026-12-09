;;; -*- Gerbil -*-
;;; SPDX-FileCopyrightText: 2026 tao3k team and Contributors
;;; SPDX-License-Identifier: Apache-2.0 AND LGPL-2.1-or-later

;;; Initialization mutates only buffers owned by the constructing engine.
;;; Source multiplicity and row identity are preserved, including duplicates.
(import (only-in :std/list/list-builder with-list-builder))

(export gerbil-ascent-initialize-source-row! gerbil-ascent-admit-source-row!
        gerbil-ascent-check-replacement-rows! gerbil-ascent-prepare-storage-batch)

;; gerbil-ascent-check-replacement-rows!
;;   | doc m%
;;       Validate prospective source rows before any replacement state changes.
;;       Atomic and retained updates expose the same diagnostic boundary.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-check-replacement-rows! 'edge '((0 1)) 2 #f)
;;       ;; => validates the prospective source without publishing it
;;       ```
;;     %
(def (gerbil-ascent-check-replacement-rows! (name : :symbol) rows (width : :fixnum) check)
  (unless (list? rows)
    (error "invalid ASCENT replacement source rows" name rows))
  (using (rows :- :list)
    (for-each
     (lambda (row)
       (unless (and (list? row) (= (length row) width))
         (error "invalid ASCENT replacement source row" name row))
       (when check (check row))) rows)))

;; gerbil-ascent-initialize-source-row!
;;   | doc m%
;;       Validate and materialize one source expansion row in engine-owned
;;       buffers, returning its updated materialized count. Every source row
;;       consumes budget even when the membership table already contains it.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-initialize-source-row!
;;         '(1) 1 #f (make-hash-table) (vector []) 0 0 8)
;;       ;; => 1
;;       ```
;;     %
(def (gerbil-ascent-initialize-source-row! stored (width : :fixnum) check
                                          (present :~ hash-table?) (all : :vector)
                                          (index : :fixnum) (count : :fixnum) (output-limit : :real))
  (unless (and (list? stored) (= (length stored) width))
    (error "invalid ASCENT storage provider row" stored))
  (when check (check stored))
  (gerbil-ascent-admit-source-row! stored present all index count output-limit))

;; gerbil-ascent-admit-source-row!
;;   | doc m%
;;       Materialize a source row after its caller's validation boundary.
;;       Checked initialization retains its shape/checker order. Direct
;;       admission requires validation with no intervening callback or extension.
;;       Duplicates retain their row identity and consume materialized budget.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-admit-source-row!
;;         '(1) (make-hash-table) (vector []) 0 0 8)
;;       ;; => 1, after the caller has validated the row
;;       ```
;;     %
(def (gerbil-ascent-admit-source-row! (stored : :list) (present :~ hash-table?)
                                      (all : :vector) (index : :fixnum)
                                      (count : :fixnum) (output-limit : :real))
  (hash-put! present stored #t)
  (let (next-count (+ count 1))
    (when (> next-count output-limit)
      (error "ASCENT source fact budget exceeded"))
    (vector-set! all index (cons stored (vector-ref all index)))
    next-count))

;; gerbil-ascent-prepare-storage-batch
;;   | doc m%
;;       Validate the complete provider expansion in order, retaining the first
;;       new row for each value. Only private list headers are mutated. Existing
;;       membership and provider list headers remain unchanged, even on failure.
;;       Budget rejection follows all row checks, before publication.
;;
;;       # Examples
;;
;;       ```scheme
;;       (gerbil-ascent-prepare-storage-batch '((1) (1)) 1 #f (make-hash-table) 0 8)
;;       ;; => values '((1)) 1
;;       ```
;;     %
(def (gerbil-ascent-prepare-storage-batch expanded (width : :fixnum) check
                                          (present :~ hash-table?) (count : :fixnum)
                                          (output-limit : :real))
  (unless (list? expanded)
    (error "ASCENT storage provider returned non-list rows"))
  (using (expanded :- :list)
    (let* ((batch-seen (and (pair? expanded) (pair? (cdr expanded))
                            (make-hash-table)))
           (accepted
            (with-list-builder (put!)
              (for-each
               (lambda (stored)
                 (unless (and (list? stored) (= (length stored) width))
                   (error "invalid ASCENT storage provider row" stored))
                 (when check (check stored))
                 (unless (or (hash-get present stored)
                             (and batch-seen (hash-get batch-seen stored)))
                   (when batch-seen (hash-put! batch-seen stored #t))
                   (put! stored)))
               expanded)))
           ;; The private table contains exactly the accepted new rows. Empty
           ;; and singleton expansions do not need a second membership table.
           (added-count (if batch-seen (hash-length batch-seen)
                           (if (pair? accepted) 1 0))))
      (when (> (+ count added-count) output-limit)
        (error "ASCENT session output fact budget exceeded"))
      (values accepted added-count))))
