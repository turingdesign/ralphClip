#!/usr/bin/env rexx
/*--------------------------------------------------------------------*/
/* actuation.rex — Idempotency ledger for irreversible side-effects    */
/*                                                                     */
/* R1: Every irreversible external action (start-print, send-email)    */
/* is keyed by a LOGICAL key — ticketId + step — NOT by attempt        */
/* number. Before acting, the actuator checks the ledger; after        */
/* acting, it marks it. A retry, a requeue, or a crash-restart that    */
/* re-runs the same step therefore cannot fire the side-effect twice.  */
/*                                                                     */
/* Storage: a committed marker file per key under the ledger dir.      */
/*   - On-disk => survives orchestrator crash on the same machine.     */
/*   - Inside the Fossil checkout => committed by the orchestrator's    */
/*     existing addremove/commit, so it is durable across machines.    */
/*   - Identical semantics in REXX (this file) and bash                */
/*     (scripts/lib/actuation-guard.sh) so script actuators agree.     */
/*                                                                     */
/* The ledger directory is the absolute path in $RALPHCLIP_LEDGER       */
/* (exported by orchestrate.rex), falling back to 'actuations'.        */
/*                                                                     */
/* Usage (REXX):                                                       */
/*   IF .ActuationLedger~isActuated(key) THEN ... skip ...             */
/*   CALL .ActuationLedger~markActuated key, 'print-start sent'        */
/*--------------------------------------------------------------------*/

::CLASS ActuationLedger PUBLIC

/*--------------------------------------------------------------------*/
/* isActuated — has this logical action already been performed?         */
/* Returns 1 if a marker exists, 0 otherwise.                          */
/*--------------------------------------------------------------------*/
::METHOD isActuated CLASS
   USE ARG key
   RETURN SysFileExists(.ActuationLedger~markerPath(key))

/*--------------------------------------------------------------------*/
/* markActuated — record that this logical action has been performed.   */
/* Idempotent: re-marking the same key just refreshes the marker.       */
/*--------------------------------------------------------------------*/
::METHOD markActuated CLASS
   USE ARG key, detail
   IF ARG(2, 'O') THEN detail = ''

   ledgerDir = .ActuationLedger~ledgerDir()
   ADDRESS SYSTEM 'mkdir -p "' || ledgerDir || '"'

   path = .ActuationLedger~markerPath(key)
   ts = .FossilHelper~isoTimestamp()

   record = 'actuated:' key            || '0a'x
   record = record || 'at:' ts         || '0a'x
   record = record || 'detail:' detail || '0a'x

   IF SysFileExists(path) THEN CALL SysFileDelete path
   CALL CHAROUT path, record
   CALL STREAM path, 'C', 'CLOSE'
   RETURN

/*--------------------------------------------------------------------*/
/* ledgerDir — resolve the ledger directory (absolute via env)          */
/*--------------------------------------------------------------------*/
::METHOD ledgerDir CLASS
   d = VALUE('RALPHCLIP_LEDGER',, 'ENVIRONMENT')
   IF d = '' THEN d = 'actuations'
   RETURN d

/*--------------------------------------------------------------------*/
/* markerPath — filesystem path for a key's marker                      */
/* Key chars ':' and '/' are mapped to '_' for a safe filename.         */
/*--------------------------------------------------------------------*/
::METHOD markerPath CLASS
   USE ARG key
   safeKey = TRANSLATE(key, '__', ':/')
   RETURN .ActuationLedger~ledgerDir()'/'safeKey'.done'
