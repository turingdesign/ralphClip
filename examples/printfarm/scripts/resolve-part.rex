#!/usr/bin/env rexx
/*--------------------------------------------------------------------*/
/* resolve-part.rex — deterministic order -> part_revision + profile   */
/* (R6). No model call: the same order always resolves to the same     */
/* concrete values, so the step that feeds the printer is reproducible */
/* and free. Emits provenance for the orchestrator to stamp on the     */
/* ticket, plus the COMPLETE promise.                                  */
/*--------------------------------------------------------------------*/
ticketId = VALUE('RALPHCLIP_TICKET_ID',, 'ENVIRONMENT')

/* In a real system: look the order up in your DB / sheet and choose   */
/* the revision + slicer profile by rule. Here we use a fixed mapping  */
/* so the example is fully reproducible.                               */
partRevision = 'bracket-v7'
profile      = '0.20mm_PLA_standard'

SAY 'Resolved order ticket' ticketId '->' partRevision '/' profile
SAY 'RALPHCLIP_PROVENANCE: part_revision='partRevision
SAY 'RALPHCLIP_PROVENANCE: profile='profile
SAY '<promise>COMPLETE</promise>'
EXIT 0
