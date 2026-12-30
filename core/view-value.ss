;;; -*- Gerbil -*-
;;; SPDX-FileCopyrightText: 2026 tao3k team and Contributors
;;; SPDX-License-Identifier: Apache-2.0 AND LGPL-2.1-or-later
;;; Frozen view values and invocation-local traversal protocols.
(import (only-in :std/list/list-builder with-list-builder))
(export part-visitors row-stream
  (struct-out relation-view)
  (struct-out part-visitors)
  make-ordered-binary-visitors
  make-packed-binary-visitors make-paged-binary-visitors
  gerbil-ascent-ordered-binary-pages
  gerbil-ascent-ordered-binary-row-parts?
  gerbil-ascent-ordered-binary-copy! gerbil-ascent-binary-destination-end
  (struct-out rectangle-visitors)
  (struct-out row-stream)
  (struct-out rectangle)
  (struct-out rectangle-bucket)
  (struct-out rectangle-route)
  (struct-out rectangle-query)
  (struct-out rectangle-selection)
  gerbil-ascent-view-bind
  gerbil-ascent-view-with-export
  gerbil-ascent-for-each-row
  gerbil-ascent-any-row?
  gerbil-ascent-row-count
  gerbil-ascent-view-select
  gerbil-ascent-row-parts?
  gerbil-ascent-admitted-row-parts?
  gerbil-ascent-for-each-row-parts
  gerbil-ascent-visit-view-parts!
  gerbil-ascent-visit-admitted-view-parts!
  gerbil-ascent-view-contains?
  materialize-rows
  gerbil-ascent-view-rows)

(defstruct relation-view (identity generation revision lane count units visit contains export parts) final: #t)
(defstruct part-visitors (checked admitted))
;; Only the owner of an exact integer field stream certifies its full export.
(defstruct (ordered-binary-visitors part-visitors) (exporter))
;; The copier reads a frozen view and writes into an exclusively held buffer.
(defstruct (packed-binary-visitors ordered-binary-visitors) (copy))
;; Seed and stage describe the same order as the captured exporter.
(defstruct (paged-binary-visitors packed-binary-visitors) (seed stage) final: #t)
;; Built-in products additionally own a direct selected-result collector.
;; Custom visitors keep their existing callback and ordering protocol.
(defstruct (rectangle-visitors part-visitors) (materialize) final: #t)
(defstruct row-stream (view columns key) final: #t)
(defstruct rectangle (prefix left right) final: #t)
(defstruct rectangle-bucket (members blocks count plain) final: #t)
;; Query-local owner lookup. Each coordinate uses its first fixed constraint;
;; no cache or traversal state escapes into the immutable captured view.
(defstruct rectangle-route (routes))
(defstruct (rectangle-query rectangle-route) (axes bindings scan?) final: #t)
(defstruct rectangle-selection (ordinal block members) final: #t)
(def (gerbil-ascent-view-bind (view : relation-view) identity generation (revision : :integer) (lane : :symbol)) => relation-view
  (make-relation-view identity generation revision lane view.count
    view.units view.visit view.contains view.export view.parts))
;; Private ordered export can replay a frozen injection cut without a tuple cache.
(def (gerbil-ascent-view-with-export (view : relation-view) export) => relation-view
  (make-relation-view view.identity view.generation
    view.revision view.lane view.count
    view.units view.visit view.contains export view.parts))
(def (gerbil-ascent-for-each-row (consume : :procedure) rows)
  (cond ((relation-view? rows)
         (let (visit (using (rows :- relation-view) rows.visit))
           (visit [] [] consume)))
        ((row-stream? rows)
         (using (rows :- row-stream)
           (let (visit (relation-view-visit rows.view))
             (visit rows.columns rows.key consume))))
        (else (for-each consume rows))))
(def (gerbil-ascent-any-row? (predicate : :procedure) rows) => :boolean
  (if (call/cc (lambda (done)
        (gerbil-ascent-for-each-row (lambda (row) (when (predicate row) (done #t))) rows) #f))
    #t #f))
(def (gerbil-ascent-row-count rows)
  (if (relation-view? rows)
    (using (rows :- relation-view) rows.count)
    (using (rows :- :list) (length rows))))
(def (gerbil-ascent-view-select (view : relation-view) columns key)
  (if (and (null? columns) (null? key)) view
    (make-row-stream view columns key)))
;; Compiled consumers bind fields directly; no temporary Cartesian row is built.
(def (gerbil-ascent-row-parts? rows) => :boolean
  (if (cond ((relation-view? rows) (using (rows :- relation-view) rows.parts))
            ((row-stream? rows) (relation-view-parts (using (rows :- row-stream) rows.view)))
            (else #f))
    #t #f))
;; Checked custom visitors do not establish exact canonical key selection.
;; A mixed union retains that distinction through arbitrarily nested cuts.
(def (gerbil-ascent-admitted-row-parts? view) => :boolean
  (if (and (relation-view? view)
           (let (parts (using (view :- relation-view) view.parts))
             (and (part-visitors? parts) (part-visitors-admitted parts))))
    #t #f))
;; Replacing the list exporter can change delivery order independently of
;; the field traversal. Bind the certificate to the original procedure.
(def (gerbil-ascent-ordered-binary-row-parts? view) => :boolean
  (if (and (relation-view? view)
           (using (view :- relation-view)
             (let ((parts view.parts)
                   (export view.export))
               (and (ordered-binary-visitors? parts)
                    (procedure? export)
                    (eq? (ordered-binary-visitors-exporter parts) export)))))
    #t #f))
(def (gerbil-ascent-ordered-binary-pages view (receive : :procedure))
  (and (relation-view? view)
       (using (view :- relation-view)
         (let (parts view.parts)
           (and (paged-binary-visitors? parts)
                (eq? (ordered-binary-visitors-exporter parts) view.export)
                (using (parts :- paged-binary-visitors)
                  (receive view.count parts.seed parts.stage)))))))
;; Only a copier with the current export order may commit to a destination.
(def (gerbil-ascent-ordered-binary-copy! view)
  (and (gerbil-ascent-ordered-binary-row-parts? view)
       (using (view :- relation-view)
         (let (parts view.parts)
           (and (packed-binary-visitors? parts)
                (using (parts :- packed-binary-visitors) parts.copy))))))
(def (gerbil-ascent-binary-destination-end destination start (count : :integer))
  (unless (and (s64vector? destination) (fixnum? start) (fx>= start 0))
    (error "ASCENT invalid integer reply destination" start))
  (using (start :- :fixnum)
    (let (end (+ start (* 2 count)))
      (unless (<= end (s64vector-length destination))
        (error "ASCENT integer reply exceeds buffer capacity"))
      end)))

(def (gerbil-ascent-for-each-row-parts (consume : :procedure) rows)
  (if (relation-view? rows)
    (gerbil-ascent-visit-view-parts! rows [] [] consume)
    (using (rows : row-stream)
      (gerbil-ascent-visit-view-parts! rows.view rows.columns rows.key consume))))
;; Synchronous indexed consumers own traversal. Custom parts retain the
;; checked three-argument protocol; built-in visitors carry admission separately.
(def (gerbil-ascent-visit-view-parts! (view : relation-view) columns key (consume : :procedure))
  (let (parts view.parts)
    ((if (part-visitors? parts) (using (parts :- part-visitors) parts.checked) parts)
     columns key consume)))
;; Only the canonical compiled index owner supplies admitted columns and keys.
(def (gerbil-ascent-visit-admitted-view-parts! view (columns : :list) (key : :list) (consume : :procedure))
  (unless (gerbil-ascent-admitted-row-parts? view)
    (error "ASCENT view lacks admitted parts"))
  (using (view :- relation-view)
    ((part-visitors-admitted view.parts) columns key consume)))
(def (gerbil-ascent-view-contains? (view : relation-view) (row : :list)) => :boolean
  (let (contains view.contains)
    (if (contains row) #t #f)))
(def (materialize-rows (visit : :procedure))
  ;; The invocation owns only this outer spine. Visitors control tuple
  ;; construction; frozen member and journal spines are never reversed.
  (with-list-builder (collect!)
    (visit collect!)))
;; Selected materialization shares the owned collector with fallback exports.
;; Complete export and explicit query have distinct ordering contracts.
(def gerbil-ascent-view-rows
  (case-lambda
    ((view)
     (using (view : relation-view)
       (if view.export
         (let (export view.export) (export))
         (let (visit view.visit)
           (materialize-rows (cut visit [] [] <>))))))
    ((view columns key)
     (using (view : relation-view)
       (let (parts view.parts)
         (if (rectangle-visitors? parts)
           (let (materialize (using (parts :- rectangle-visitors) parts.materialize))
             (materialize columns key))
           (let (visit view.visit)
             (materialize-rows (cut visit columns key <>)))))))))
