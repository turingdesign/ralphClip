#!/usr/bin/env rexx
/*--------------------------------------------------------------------*/
/* mutex.rex — Thread-safe Fossil access for concurrent dispatch       */
/*                                                                     */
/* All Fossil operations must go through a single FossilMutex instance */
/* when running agents concurrently. The GUARDED keyword ensures only  */
/* one activity (ooRexx thread) executes any guarded method at a time. */
/*                                                                     */
/* Usage:                                                              */
/*   mutex = .FossilMutex~new()                                       */
/*   mutex~claimTicket(agentName, projCode)  -- atomic query + claim  */
/*   mutex~commitWithTag(msg, tag)           -- serialised commit     */
/*--------------------------------------------------------------------*/

::CLASS FossilMutex PUBLIC

/*--------------------------------------------------------------------*/
/* claimTicket — atomic ticket query + status change                   */
/* Prevents two concurrent workers from grabbing the same ticket.      */
/* Returns pipe-delimited ticket string or '' if nothing available.    */
/*--------------------------------------------------------------------*/
::METHOD claimTicket GUARDED
   USE ARG agentName, projCode, resource
   IF ARG(3, 'O') THEN resource = ''

   ticket = .FossilHelper~ticketNext(agentName, projCode)
   IF ticket = '' THEN RETURN ''
   PARSE VAR ticket ticketId '|' .
   ticketId = STRIP(ticketId)

   /* R2: exclusive-resource serialisation. If this agent's work needs a   */
   /* scarce physical resource (e.g. the single printer), refuse to claim  */
   /* while another ticket is actively holding it (in-progress or          */
   /* in-flight). The check+claim happens inside this GUARDED method so it  */
   /* is atomic against the other worker threads in THIS run; cross-run     */
   /* serialisation is provided by bin/ralphclip-run.sh (flock).            */
   IF resource \= '' THEN DO
      holder = .FossilHelper~resourceHeldBy(resource)
      IF holder \= '' THEN RETURN ''   /* busy — leave ticket open */
      .FossilHelper~ticketChange(ticketId, 'status=in-progress resource='resource)
   END
   ELSE
      .FossilHelper~ticketChange(ticketId, 'status=in-progress')

   RETURN ticket

/*--------------------------------------------------------------------*/
/* Serialised wrappers for all Fossil write operations                 */
/*--------------------------------------------------------------------*/

::METHOD commitWithTag GUARDED
   USE ARG message, tagName
   .FossilHelper~commitWithTag(message, tagName)
   RETURN

::METHOD commitAll GUARDED
   USE ARG message
   .FossilHelper~commitAll(message)
   RETURN

::METHOD ticketChange GUARDED
   USE ARG ticketId, fields
   .FossilHelper~ticketChange(ticketId, fields)
   RETURN

::METHOD ticketClose GUARDED
   USE ARG ticketId
   .FossilHelper~ticketClose(ticketId)
   RETURN

::METHOD ticketAdd GUARDED
   USE ARG title, fields
   .FossilHelper~ticketAdd(title, fields)
   RETURN

::METHOD wikiAppend GUARDED
   USE ARG pageName, line
   .FossilHelper~wikiAppend(pageName, line)
   RETURN

::METHOD wikiCommit GUARDED
   USE ARG pageName, content
   .FossilHelper~wikiCommit(pageName, content)
   RETURN

/*--------------------------------------------------------------------*/
/* Read operations — also guarded to prevent read-during-write issues  */
/*--------------------------------------------------------------------*/

::METHOD wikiExport GUARDED
   USE ARG pageName
   RETURN .FossilHelper~wikiExport(pageName)

::METHOD ticketField GUARDED
   USE ARG ticketId, fieldName
   RETURN .FossilHelper~ticketField(ticketId, fieldName)

::METHOD allDepsClosed GUARDED
   USE ARG deps
   RETURN .FossilHelper~allDepsClosed(deps)

/*--------------------------------------------------------------------*/
/* Budget operations — read-modify-write must be atomic                */
/*--------------------------------------------------------------------*/

::METHOD recordCost GUARDED
   USE ARG projCode, agentName, ticketId, cost
   IF cost = 0 THEN RETURN

   /* Update ticket cost field */
   existingCost = .FossilHelper~ticketField(ticketId, 'cost_usd')
   IF \DATATYPE(existingCost, 'N') THEN existingCost = 0
   newCost = existingCost + cost
   .FossilHelper~ticketChange(ticketId, 'cost_usd='newCost)

   /* Update wiki Budget page — read, modify, write back */
   page = .FossilHelper~wikiExport('Budget')
   IF page = '' THEN page = 'cap: 0' || '0a'x || 'spent: 0' || '0a'x

   page = self~updateBudgetLine(page, 'spent:', cost)
   page = self~updateBudgetLine(page, projCode':', cost)

   /* Check for agent line at a line boundary (not a substring match) */
   nlAgent = '0a'x || agentName || ':'
   agentAtStart = (LEFT(page, LENGTH(agentName || ':')) = agentName || ':')
   IF POS(nlAgent, page) = 0 & \agentAtStart THEN
      page = page || agentName':' FORMAT(cost,,4) || '0a'x
   ELSE
      page = self~updateBudgetLine(page, agentName':', cost)

   .FossilHelper~wikiCommit('Budget', page)
   RETURN

/*--------------------------------------------------------------------*/
/* updateBudgetLine — find a "label: N" line and add cost to N         */
/* Anchored to line boundaries: matches marker only at start of a     */
/* line (or start of string) to prevent substring collisions          */
/* e.g., "qa:" must not match inside "qa-lead:".                      */
/*--------------------------------------------------------------------*/
::METHOD updateBudgetLine PRIVATE
   USE ARG page, marker, addCost

   /* Try line-anchored match: newline immediately before marker */
   nlMarker = '0a'x || marker
   pos = POS(nlMarker, page)
   IF pos > 0 THEN
      pos = pos + 1  /* skip the newline, point at marker */
   ELSE DO
      /* Check if marker is at the very start of the page */
      IF LEFT(page, LENGTH(marker)) = marker THEN
         pos = 1
      ELSE
         RETURN page  /* marker not found at a line boundary */
   END

   before = LEFT(page, pos - 1)
   chunk = SUBSTR(page, pos + LENGTH(marker))
   PARSE VAR chunk oldVal '0a'x afterLine
   oldVal = STRIP(oldVal)
   IF \DATATYPE(oldVal, 'N') THEN oldVal = 0

   newVal = FORMAT(oldVal + addCost,, 4)
   RETURN before || marker || ' ' || newVal || '0a'x || afterLine

/*--------------------------------------------------------------------*/
/* Budget read operations — guarded to prevent read-during-write       */
/*--------------------------------------------------------------------*/

::METHOD readBudgetSpent GUARDED
   page = .FossilHelper~wikiExport('Budget')
   IF page = '' THEN RETURN 0
   RETURN self~readLineValue(page, 'spent:')

::METHOD readProjectSpend GUARDED
   USE ARG projCode
   page = .FossilHelper~wikiExport('Budget')
   RETURN self~readLineValue(page, projCode || ':')

::METHOD readAgentSpend GUARDED
   USE ARG agentName
   page = .FossilHelper~wikiExport('Budget')
   RETURN self~readLineValue(page, agentName || ':')

/*--------------------------------------------------------------------*/
/* readLineValue — find a line-anchored "marker N" and return N        */
/* Returns 0 if marker not found at a line boundary.                  */
/*--------------------------------------------------------------------*/
::METHOD readLineValue PRIVATE
   USE ARG page, marker
   IF page = '' THEN RETURN 0

   /* Try newline-anchored match first */
   nlMarker = '0a'x || marker
   pos = POS(nlMarker, page)
   IF pos > 0 THEN
      pos = pos + 1
   ELSE DO
      IF LEFT(page, LENGTH(marker)) = marker THEN
         pos = 1
      ELSE
         RETURN 0
   END

   chunk = SUBSTR(page, pos + LENGTH(marker))
   /* Cut at the end of THIS line first: REXX word parsing splits on
      blanks/tabs only — a linefeed is NOT a blank, so without this the
      parsed token runs across the newline into the next line and the
      numeric check fails (every budget line then reads as 0). */
   PARSE VAR chunk chunk ('0a'x) .
   PARSE VAR chunk spent .
   IF DATATYPE(STRIP(spent), 'N') THEN RETURN STRIP(spent)
   RETURN 0
