/*--------------------------------------------------------------------*/
/* output-recorder.rex — persist each agent run as a structured,      */
/* searchable Fossil artifact. (Library: defines a PUBLIC routine.)   */
/*                                                                    */
/* Wire into orchestrate.rex, right after a dispatch returns:         */
/*                                                                    */
/*   ::REQUIRES 'scripts/output-recorder.rex'                         */
/*   ...                                                              */
/*   path = recordRunOutput(result, ticketId, agentName, project, -   */
/*                          runtime, model, profile, manifest, 0)     */
/*                                                                    */
/* result  : the standard adapter result Directory (output/ok/cost/…) */
/* manifest: the sandbox manifest line (or '')                        */
/* autoCommit (last arg): 0 = let the orchestrator's existing post-   */
/*           gate `fossil commit` sweep the artifact in (recommended  */
/*           — avoids a commit per run); 1 = commit it now (handy for */
/*           standalone/manual use).                                  */
/*                                                                    */
/* Produces:                                                          */
/*   artifacts/<project>/ticket-<id>/<ts>-<agent>.md   (front-matter  */
/*       metadata + the full output body)                            */
/*   artifacts/INDEX.md                                (one greppable */
/*       row per run: recorded | ticket | project | agent | status |  */
/*       cost | path)                                                */
/* and `fossil add`s them so they are versioned AND covered by        */
/* Fossil full-text "Documents" search.                               */
/*--------------------------------------------------------------------*/

::ROUTINE recordRunOutput PUBLIC
USE ARG result, ticketId, agentName, project = 'unfiled', runtime = 'unknown', -
        model = '', profile = '', manifest = '', autoCommit = 0

IF project  = '' THEN project  = 'unfiled'
IF ticketId = '' THEN ticketId = 'none'
IF agentName = '' THEN agentName = 'agent'
IF runtime  = '' THEN runtime  = 'unknown'
IF autoCommit = '' THEN autoCommit = 0

/* ---- pull fields from the standard adapter result Directory ---- */
output = rget(result, 'output', '')
cost   = rget(result, 'cost', '0')
tokIn  = rget(result, 'token_in', '0')
tokOut = rget(result, 'token_out', '0')
durMs  = rget(result, 'duration_ms', '0')
ok     = rget(result, 'ok', 0)
errCls = rget(result, 'error_class', '')
done   = rget(result, 'complete', 0)

SELECT
  WHEN ok = 1            THEN status = 'success'
  WHEN done = 1          THEN status = 'incomplete'
  OTHERWISE                   status = 'failed'
END

nowIso = isoNow()
ts     = tsCompact()

dir  = 'artifacts/'safeName(project)'/ticket-'safeName(ticketId)
file = dir'/'ts'-'safeName(agentName)'.md'
ADDRESS SYSTEM 'mkdir -p' shq(dir)

/* ---- write the artifact: YAML front-matter + body ---- */
a = .stream~new(file)
IF a~open('write replace') \= 'READY:' THEN RETURN ''      /* give up quietly */
a~lineout('---')
a~lineout('ticket: 'ticketId)
a~lineout('project: 'project)
a~lineout('agent: 'agentName)
a~lineout('runtime: 'runtime)
a~lineout('model: 'model)
a~lineout('profile: 'profile)
a~lineout('status: 'status)
IF errCls \= '' THEN a~lineout('error_class: 'errCls)
a~lineout('cost_usd: 'cost)
a~lineout('tokens_in: 'tokIn)
a~lineout('tokens_out: 'tokOut)
a~lineout('duration_ms: 'durMs)
a~lineout('recorded: 'nowIso)
IF manifest \= '' THEN a~lineout('sandbox: "'manifest'"')
a~lineout('---')
a~lineout('')
a~lineout('# 'agentName' on ticket #'ticketId' — 'status)
a~lineout('')
a~charout(output)
a~close

/* ---- maintain artifacts/INDEX.md (header once, then append a row) ---- */
idx = 'artifacts/INDEX.md'
IF SysIsFile(idx) \= 1 THEN DO
  h = .stream~new(idx)
  IF h~open('write replace') = 'READY:' THEN DO
    h~lineout('# Agent run index')
    h~lineout('')
    h~lineout('| recorded | ticket | project | agent | status | cost | path |')
    h~lineout('|---|---|---|---|---|---|---|')
    h~close
  END
END
row = '| 'nowIso' | 'ticketId' | 'project' | 'agentName' | 'status' | 'cost' | 'file' |'
ADDRESS SYSTEM 'printf "%s\n"' shq(row) '>>' shq(idx)

/* ---- make it versioned + full-text searchable ---- */
ADDRESS SYSTEM 'fossil add' shq(file) shq(idx) '2>/dev/null'
IF autoCommit = 1 THEN
  ADDRESS SYSTEM 'fossil commit -m' ,
    shq('record: 'agentName' #'ticketId' 'status) shq(file) shq(idx) '2>&1'

RETURN file

/*====================================================================*/
/* helpers                                                            */
/*====================================================================*/

::ROUTINE rget          /* safe read from a result Directory */
USE ARG d, key, dflt
IF d~hasIndex(key) THEN RETURN d[key]
RETURN dflt

::ROUTINE shq
USE ARG s
RETURN "'" || CHANGESTR("'", s, "'\''") || "'"

::ROUTINE safeName      /* filesystem-safe token */
USE ARG s
bad = '/\ :|*?<>"'''
RETURN TRANSLATE(s, COPIES('-', LENGTH(bad)), bad)

::ROUTINE isoNow        /* local time, ISO-like (labelled 'recorded') */
d = DATE('S')
RETURN LEFT(d,4)'-'SUBSTR(d,5,2)'-'RIGHT(d,2)'T'TIME('N')

::ROUTINE tsCompact     /* sortable filename stamp: yyyymmdd-hhmmss */
RETURN DATE('S')'-'CHANGESTR(':', TIME('N'), '')
