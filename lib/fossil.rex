#!/usr/bin/env rexx
/*--------------------------------------------------------------------*/
/* fossil.rex — Fossil SCM helper routines for RalphClip               */
/*--------------------------------------------------------------------*/

/* Register globally so sibling packages (trace, mutex, worker, ...) can */
/* resolve .FossilHelper without a ::REQUIRES path dependency.           */
.environment~put(.FossilHelper, 'FOSSILHELPER')

::CLASS FossilHelper PUBLIC

/*--------------------------------------------------------------------*/
/* preflight — verify Fossil is installed and CWD is inside a checkout */
/* Returns 1 if ok, 0 if not. Prints diagnostic to SAY.               */
/*--------------------------------------------------------------------*/
::METHOD preflight CLASS
   /* Check fossil binary exists */
   ADDRESS SYSTEM 'fossil version 2>/dev/null' WITH OUTPUT STEM ver.
   IF ver.0 = 0 THEN DO
      SAY '[FATAL] fossil binary not found. Install from https://fossil-scm.org/'
      RETURN 0
   END

   /* Check we're inside a checkout */
   ADDRESS SYSTEM 'fossil status 2>&1' WITH OUTPUT STEM stat.
   IF stat.0 = 0 THEN DO
      SAY '[FATAL] Not inside a Fossil checkout. Run from your workspace directory.'
      RETURN 0
   END
   /* fossil status returns "NOT_A_CHECKOUT" if not in a checkout */
   firstLine = ''
   IF stat.0 > 0 THEN firstLine = TRANSLATE(stat.1)
   IF POS('NOT_A_CHECKOUT', firstLine) > 0 | POS('NOT A CHECKOUT', firstLine) > 0 THEN DO
      SAY '[FATAL] Not inside a Fossil checkout. Run from your workspace directory.'
      RETURN 0
   END

   RETURN 1

/*--------------------------------------------------------------------*/
/* shellSafe — strip shell metacharacters from a string                */
/* Prevents command injection when interpolating into shell commands.  */
/* Allows: alphanumeric, space, underscore, hyphen, dot, colon,       */
/*         slash, comma, equals, at-sign, parentheses, plus, hash     */
/* Strips: backtick, semicolon, pipe, ampersand, dollar, quotes,      */
/*         angle brackets, newlines, backslash, exclamation            */
/*--------------------------------------------------------------------*/
::METHOD shellSafe CLASS
   USE ARG input
   safe = ''
   allowed = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _-.:,/=@()+#'
   DO i = 1 TO LENGTH(input)
      c = SUBSTR(input, i, 1)
      IF POS(c, allowed) > 0 THEN safe = safe || c
   END
   RETURN safe

/*--------------------------------------------------------------------*/
/* shellSafeStrict — restrictive sanitisation for general use          */
/* Only allows: alphanumeric, space, underscore, hyphen, dot          */
/* Use this for user-sourced content outside Fossil CLI context.      */
/*--------------------------------------------------------------------*/
::METHOD shellSafeStrict CLASS
   USE ARG input
   safe = ''
   allowed = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _-.'
   DO i = 1 TO LENGTH(input)
      c = SUBSTR(input, i, 1)
      IF POS(c, allowed) > 0 THEN safe = safe || c
   END
   RETURN safe

/*--------------------------------------------------------------------*/
/* safeTmpFile — generate a collision-resistant temp file path          */
/* Requires mktemp (POSIX). Fails fast if unavailable.                */
/*--------------------------------------------------------------------*/
::METHOD safeTmpFile CLASS
   USE ARG prefix
   IF prefix = '' THEN prefix = 'ralphclip'
   ADDRESS SYSTEM 'mktemp /tmp/'prefix'_XXXXXXXX.md 2>/dev/null' WITH OUTPUT STEM mk.
   IF mk.0 > 0 & STRIP(mk.1) \= '' THEN RETURN STRIP(mk.1)
   /* mktemp unavailable — fatal error rather than unsafe fallback */
   SAY '[FATAL] mktemp is required but not available. Install coreutils.'
   RAISE SYNTAX 40.900 ARRAY('mktemp not available — cannot create safe temp files')

/*--------------------------------------------------------------------*/
/* wikiExport — read a wiki page and return its content as a string     */
/*--------------------------------------------------------------------*/
::METHOD wikiExport CLASS
   USE ARG pageName
   pageName = .FossilHelper~shellSafe(pageName)
   ADDRESS SYSTEM 'fossil wiki export "' || pageName || '" 2>/dev/null' ,
      WITH OUTPUT STEM lines.
   content = ''
   DO j = 1 TO lines.0
      content = content || lines.j || '0a'x
   END
   RETURN content

/*--------------------------------------------------------------------*/
/* wikiCommit — write content to a wiki page                           */
/*--------------------------------------------------------------------*/
::METHOD wikiCommit CLASS
   USE ARG pageName, content
   pageName = .FossilHelper~shellSafe(pageName)
   tmpFile = .FossilHelper~safeTmpFile('wiki')
   CALL CHAROUT tmpFile, content
   CALL STREAM tmpFile, 'C', 'CLOSE'
   /* "wiki commit" only UPDATES: on a page that does not exist yet it   */
   /* fails ("no such wiki page"), so fall back to "wiki create".        */
   ADDRESS SYSTEM 'fossil wiki commit "' || pageName || '" <' tmpFile '2>/dev/null'
   IF RC \= 0 THEN
      ADDRESS SYSTEM 'fossil wiki create "' || pageName || '" <' tmpFile '2>/dev/null'
   CALL SysFileDelete tmpFile
   RETURN

/*--------------------------------------------------------------------*/
/* wikiAppend — append a line to a wiki page                           */
/*--------------------------------------------------------------------*/
::METHOD wikiAppend CLASS
   USE ARG pageName, line
   existing = .FossilHelper~wikiExport(pageName)
   .FossilHelper~wikiCommit(pageName, existing || line || '0a'x)
   RETURN

/*--------------------------------------------------------------------*/
/* ticketList — query tickets with filters, return stem of results      */
/* Returns a stem: result.0 = count, result.N = pipe-delimited row     */
/*--------------------------------------------------------------------*/
::METHOD ticketList CLASS
   USE ARG filters, format
   IF ARG(2, 'O') THEN format = '%u|%t|%x(assignee)|%x(goal_chain)'

   /* Stock Fossil has no "ticket list <filters> --format" command.       */
   /* Queries therefore go through the sqlite shell (fossil sql), which   */
   /* reads the same materialised TICKET table the ticket commands use.   */
   /* The filter string ('key=value key="v with spaces" --limit N') and   */
   /* the %u/%t/%x(field) format string keep their original contract so   */
   /* no caller changes.                                                  */
   sel = .FossilHelper~formatToSelect(format)
   where = ''
   limit = ''
   remaining = STRIP(filters)
   DO WHILE remaining \= ''
      IF WORD(remaining, 1) = '--limit' THEN DO
         n = WORD(remaining, 2)
         IF DATATYPE(n, 'W') THEN limit = ' LIMIT' n
         remaining = STRIP(SUBWORD(remaining, 3))
         ITERATE
      END
      IF POS('=', remaining) = 0 THEN LEAVE
      PARSE VAR remaining key '=' rest
      key = .FossilHelper~sqlIdent(key)
      IF LEFT(rest, 1) = '"' THEN
         PARSE VAR rest '"' value '"' remaining
      ELSE
         PARSE VAR rest value remaining
      value = .FossilHelper~valueSafe(value)
      IF key \= '' THEN DO
         IF where \= '' THEN where = where 'AND'
         where = where key"='"value"'"
      END
      remaining = STRIP(remaining)
   END

   sql = 'SELECT' sel 'FROM ticket'
   IF STRIP(where) \= '' THEN sql = sql 'WHERE' STRIP(where)
   sql = sql 'ORDER BY tkt_ctime' || limit || ';'

   cmd = 'fossil sql ".mode list" "' || sql || '" 2>/dev/null'
   ADDRESS SYSTEM cmd WITH OUTPUT STEM results.
   RETURN results.

/*--------------------------------------------------------------------*/
/* formatToSelect — translate a %u|%t|%x(field) format string into a   */
/* single pipe-joined SQL select expression                            */
/*--------------------------------------------------------------------*/
::METHOD formatToSelect CLASS
   USE ARG format
   sel = ''
   remaining = format
   DO WHILE remaining \= ''
      PARSE VAR remaining piece '|' remaining
      piece = STRIP(piece)
      SELECT
         WHEN piece = '%u' THEN col = 'tkt_uuid'
         WHEN piece = '%t' THEN col = 'title'
         WHEN LEFT(piece, 3) = '%x(' THEN DO
            PARSE VAR piece '%x(' col ')' .
            col = .FossilHelper~sqlIdent(col)
         END
         OTHERWISE col = ''
      END
      IF col = '' THEN ITERATE
      expr = "COALESCE(CAST("col" AS TEXT),'')"
      IF sel = '' THEN sel = expr
      ELSE sel = sel || " || '|' || " || expr
   END
   IF sel = '' THEN sel = "COALESCE(tkt_uuid,'')"
   RETURN sel

/*--------------------------------------------------------------------*/
/* valueSafe — sanitise a field VALUE for use inside a single-quoted   */
/* shell argument. Unlike shellSafe it keeps angle brackets (used as   */
/* goal_chain separators); quotes, backslash, backtick, dollar, pipe,  */
/* semicolon and ampersand are still stripped.                         */
/*--------------------------------------------------------------------*/
::METHOD valueSafe CLASS
   USE ARG input
   safe = ''
   allowed = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _-.:,/=@()+#<>'
   DO i = 1 TO LENGTH(input)
      c = SUBSTR(input, i, 1)
      IF POS(c, allowed) > 0 THEN safe = safe || c
   END
   RETURN safe

/*--------------------------------------------------------------------*/
/* sqlIdent — sanitise a column/field identifier (alnum + underscore)  */
/*--------------------------------------------------------------------*/
::METHOD sqlIdent CLASS
   USE ARG input
   safe = ''
   allowed = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_'
   DO i = 1 TO LENGTH(input)
      c = SUBSTR(input, i, 1)
      IF POS(c, allowed) > 0 THEN safe = safe || c
   END
   RETURN safe

/*--------------------------------------------------------------------*/
/* fieldArgs — parse 'k=v k2="v with spaces"' into the FIELD 'VALUE'   */
/* pair list that fossil ticket add/change actually accepts            */
/*--------------------------------------------------------------------*/
::METHOD fieldArgs CLASS
   USE ARG fields
   args = ''
   remaining = STRIP(fields)
   DO WHILE remaining \= ''
      IF POS('=', remaining) = 0 THEN LEAVE
      PARSE VAR remaining key '=' rest
      key = .FossilHelper~sqlIdent(key)
      IF LEFT(rest, 1) = '"' THEN
         PARSE VAR rest '"' value '"' remaining
      ELSE
         PARSE VAR rest value remaining
      value = .FossilHelper~valueSafe(value)
      IF key \= '' THEN args = args key "'" || value || "'"
      remaining = STRIP(remaining)
   END
   RETURN STRIP(args)

/*--------------------------------------------------------------------*/
/* ticketNext — get next open ticket for an agent, optionally filtered  */
/*              by project. Returns pipe-delimited string or ''        */
/*--------------------------------------------------------------------*/
::METHOD ticketNext CLASS
   USE ARG agentName, projectCode
   agentName = .FossilHelper~shellSafe(agentName)
   projectCode = .FossilHelper~shellSafe(projectCode)
   filters = 'assignee="'agentName'" status=open'
   IF projectCode \= '' THEN filters = filters 'project="'projectCode'"'
   filters = filters '--limit 1'

   format = '%u|%t|%x(goal_chain)|%x(depends)|%x(gate_type)'
   results. = .FossilHelper~ticketList(filters, format)

   IF results.0 = 0 THEN RETURN ''
   IF STRIP(results.1) = '' THEN RETURN ''
   RETURN STRIP(results.1)

/*--------------------------------------------------------------------*/
/* ticketPeek — read-only peek at an agent's next ticket               */
/* Same as ticketNext but clearly read-only — does NOT change status.  */
/* Returns pipe-delimited string or ''. Used by scheduler to get deps. */
/*--------------------------------------------------------------------*/
::METHOD ticketPeek CLASS
   USE ARG agentName, projectCode
   RETURN .FossilHelper~ticketNext(agentName, projectCode)

/*--------------------------------------------------------------------*/
/* latestTicketId — UUID of the most recently created ticket with this  */
/* title in this project, or ''. The title is sanitised exactly as      */
/* ticketAdd stores it, so a title that came from agent output can be   */
/* looked up without ever reaching a shell unsanitised.                 */
/*--------------------------------------------------------------------*/
::METHOD latestTicketId CLASS
   USE ARG title, projectCode
   title = .FossilHelper~valueSafe(.FossilHelper~shellSafe(title))
   projectCode = .FossilHelper~valueSafe(projectCode)
   IF title = '' THEN RETURN ''
   sql = "SELECT tkt_uuid FROM ticket WHERE title='"title"'" -
         "AND project='"projectCode"' ORDER BY tkt_id DESC LIMIT 1;"
   cmd = 'fossil sql ".mode list" "' || sql || '" 2>/dev/null'
   ADDRESS SYSTEM cmd WITH OUTPUT STEM ids.
   IF ids.0 = 0 THEN RETURN ''
   RETURN STRIP(ids.1)

/*--------------------------------------------------------------------*/
/* ticketAdd — create a new ticket with given fields                    */
/*--------------------------------------------------------------------*/
::METHOD ticketAdd CLASS
   USE ARG title, fields
   /* Stock Fossil syntax is space-separated FIELD VALUE pairs, not      */
   /* field=value. Values are parsed from the fields string FIRST, then  */
   /* sanitised individually (sanitising the whole string would strip    */
   /* the quotes that delimit multi-word values).                        */
   title = .FossilHelper~shellSafe(title)
   args = .FossilHelper~fieldArgs(fields)
   cmd = "fossil ticket add title '" || title || "'" args '2>/dev/null'
   ADDRESS SYSTEM cmd
   RETURN

/*--------------------------------------------------------------------*/
/* ticketChange — update a ticket's fields                             */
/*--------------------------------------------------------------------*/
::METHOD ticketChange CLASS
   USE ARG ticketId, fields
   ticketId = .FossilHelper~shellSafe(ticketId)
   args = .FossilHelper~fieldArgs(fields)
   cmd = "fossil ticket change '" || ticketId || "'" args '2>/dev/null'
   ADDRESS SYSTEM cmd
   RETURN

/*--------------------------------------------------------------------*/
/* ticketClose — close a ticket                                        */
/*--------------------------------------------------------------------*/
::METHOD ticketClose CLASS
   USE ARG ticketId
   .FossilHelper~ticketChange(ticketId, 'status=closed')
   RETURN

/*--------------------------------------------------------------------*/
/* ticketField — read a single field from a ticket                     */
/*--------------------------------------------------------------------*/
::METHOD ticketField CLASS
   USE ARG ticketId, fieldName
   ticketId = .FossilHelper~shellSafe(ticketId)
   fieldName = .FossilHelper~sqlIdent(fieldName)
   sql = "SELECT COALESCE(CAST("fieldName" AS TEXT),'') FROM ticket" -
         "WHERE tkt_uuid='"ticketId"' LIMIT 1;"
   cmd = 'fossil sql ".mode list" "' || sql || '" 2>/dev/null'
   ADDRESS SYSTEM cmd WITH OUTPUT STEM val.
   IF val.0 = 0 THEN RETURN ''
   RETURN STRIP(val.1)

/*--------------------------------------------------------------------*/
/* commitAll — add all changes and commit with a message                */
/*--------------------------------------------------------------------*/
::METHOD commitAll CLASS
   USE ARG message
   message = .FossilHelper~shellSafe(message)
   ADDRESS SYSTEM 'fossil addremove 2>/dev/null'
   ADDRESS SYSTEM 'fossil commit -m "' || message || '" 2>/dev/null'
   RETURN

/*--------------------------------------------------------------------*/
/* allDepsClosed — check if all dependencies are closed                 */
/* deps is a comma-separated list of ticket IDs                        */
/*--------------------------------------------------------------------*/
::METHOD allDepsClosed CLASS
   USE ARG deps
   IF deps = '' THEN RETURN 1  /* no deps = all clear */

   DO WHILE deps \= ''
      PARSE VAR deps dep ',' deps
      dep = STRIP(dep)
      IF dep = '' THEN ITERATE

      status = .FossilHelper~ticketField(dep, 'status')
      IF status \= 'closed' THEN RETURN 0
   END
   RETURN 1

/*--------------------------------------------------------------------*/
/* commitWithTag — addremove, commit with message, then tag the commit */
/*--------------------------------------------------------------------*/
::METHOD commitWithTag CLASS
   USE ARG message, tagName
   message = .FossilHelper~shellSafe(message)
   ADDRESS SYSTEM 'fossil addremove 2>/dev/null'
   ADDRESS SYSTEM 'fossil commit -m "' || message || '" --allow-empty 2>/dev/null'
   IF tagName \= '' THEN
      .FossilHelper~tag(tagName)
   RETURN

/*--------------------------------------------------------------------*/
/* tag — apply a tag to the current (tip) checkin                      */
/*--------------------------------------------------------------------*/
::METHOD tag CLASS
   USE ARG tagName
   tagName = .FossilHelper~shellSafe(tagName)
   ADDRESS SYSTEM 'fossil tag add "' || tagName || '" tip 2>/dev/null'
   RETURN

/*--------------------------------------------------------------------*/
/* resourceHeldBy — is a named exclusive resource currently held?       */
/* (R2) Returns the ticket id of the active holder, or '' if free.     */
/* "Held" means a ticket carries resource=<name> AND is in a non-       */
/* terminal active state (in-progress or in-flight).                   */
/*--------------------------------------------------------------------*/
::METHOD resourceHeldBy CLASS
   USE ARG resource
   resource = .FossilHelper~shellSafe(resource)
   IF resource = '' THEN RETURN ''
   rows. = .FossilHelper~ticketList('resource="'resource'"', '%u|%x(status)')
   DO i = 1 TO rows.0
      line = STRIP(rows.i)
      IF line = '' THEN ITERATE
      PARSE VAR line tid '|' st
      st = STRIP(st)
      /* in-progress / in-flight = actively holding. escalated = a       */
      /* watchdog lost contact mid-job; keep the resource LOCKED until a  */
      /* human resolves it — never dispatch onto a printer we can't see.  */
      IF st = 'in-progress' | st = 'in-flight' | st = 'escalated' THEN RETURN STRIP(tid)
   END
   RETURN ''

/*--------------------------------------------------------------------*/
/* ticketsInStatus — list all tickets in a given status, repo-wide      */
/* (R3/R4) Used by the reconcile phase and the startup sweep.          */
/* Returns a stem; row format defaults to id|title|assignee|project.   */
/*--------------------------------------------------------------------*/
::METHOD ticketsInStatus CLASS
   USE ARG status, format
   status = .FossilHelper~shellSafe(status)
   IF ARG(2, 'O') THEN format = '%u|%t|%x(assignee)|%x(project)'
   RETURN .FossilHelper~ticketList('status="'status'"', format)

/*--------------------------------------------------------------------*/
/* epochNow — current UTC epoch seconds (R3 watchdog clock)            */
/*--------------------------------------------------------------------*/
::METHOD epochNow CLASS
   /* Epoch seconds are 10 digits; the ooRexx default NUMERIC DIGITS 9   */
   /* makes DATATYPE(v,'W') report 0 for them. Every routine doing epoch */
   /* arithmetic or comparison must also raise its own precision.        */
   NUMERIC DIGITS 18
   ADDRESS SYSTEM "date -u '+%s' 2>/dev/null" WITH OUTPUT STEM e.
   IF e.0 > 0 THEN DO
      v = STRIP(e.1)
      IF DATATYPE(v, 'W') THEN RETURN v
   END
   RETURN 0

/*--------------------------------------------------------------------*/
/* tagExists — check whether a tag/checkin ref exists                   */
/* Returns 1 if found, 0 otherwise                                     */
/*--------------------------------------------------------------------*/
::METHOD tagExists CLASS
   USE ARG ref
   ref = .FossilHelper~shellSafe(ref)
   ADDRESS SYSTEM 'fossil info "' || ref || '" 2>/dev/null' WITH OUTPUT STEM info.
   /* fossil info returns RC=0 and output lines when ref exists */
   RETURN (info.0 > 0)

/*--------------------------------------------------------------------*/
/* isoTimestamp — return current UTC timestamp in ISO 8601 format      */
/* Returns: 2026-04-09T14:23:00Z                                      */
/*--------------------------------------------------------------------*/
::METHOD isoTimestamp CLASS
   /* Get UTC date+time via date -u (POSIX) */
   ADDRESS SYSTEM "date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null" WITH OUTPUT STEM ts.
   IF ts.0 > 0 THEN RETURN STRIP(ts.1)
   /* Fallback: local time (no TZ conversion) */
   d = DATE('S')
   t = TIME()
   RETURN LEFT(d,4)'-'SUBSTR(d,5,2)'-'SUBSTR(d,7,2)'T't'Z'

/*--------------------------------------------------------------------*/
/* isoTimestampCompact — return compact timestamp for filenames        */
/* Returns: 20260409T142300Z                                           */
/*--------------------------------------------------------------------*/
::METHOD isoTimestampCompact CLASS
   ADDRESS SYSTEM "date -u '+%Y%m%dT%H%M%SZ' 2>/dev/null" WITH OUTPUT STEM ts.
   IF ts.0 > 0 THEN RETURN STRIP(ts.1)
   d = DATE('S')
   t = TRANSLATE(TIME(), '', ':')
   RETURN d'T't'Z'

/*--------------------------------------------------------------------*/
/* elapsedMs — return milliseconds between two TIME('E') calls         */
/* Usage: start = TIME('R'); ...; ms = .FossilHelper~elapsedMs(start) */
/* Actually: pass the elapsed seconds value from TIME('E')             */
/*--------------------------------------------------------------------*/
::METHOD elapsedMs CLASS
   USE ARG elapsedSec
   IF \DATATYPE(elapsedSec, 'N') THEN RETURN 0
   RETURN TRUNC(elapsedSec * 1000)
