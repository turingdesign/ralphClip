#!/usr/bin/env rexx
/*--------------------------------------------------------------------*/
/* batch-loader.rex — RalphClip batch job intake.                     */
/*                                                                    */
/* Reads job/task definitions from a drop file (or a directory of     */
/* them) and creates ONE Fossil ticket per job, so the orchestrator   */
/* picks them up on its next loop.                                    */
/*                                                                    */
/* TRUSTED + host-side: it writes company.fossil, so it runs as a     */
/* 'rexx' agent and is NEVER sandboxed (sandboxing would cut it off   */
/* from the company repo, which is the whole point).                  */
/*                                                                    */
/* Governance-aware: a job whose type is listed in company.toml       */
/* [governance] require_approval is created as 'awaiting-approval'    */
/* (a human must release it via `fossil ticket change <id>            */
/* status=open`); everything else is created 'open'. Batch intake     */
/* therefore cannot bypass the approval gate.                         */
/*                                                                    */
/* Idempotent: each processed file is moved to <intake>/processed/    */
/* with a timestamp, so re-running never double-creates tickets.      */
/*                                                                    */
/* Usage:  rexx batch-loader.rex [--intake DIR] [--dry-run]           */
/*   --intake DIR : drop file or directory (default: $RALPHCLIP_      */
/*                  INTAKE_DIR, else ./intake)                        */
/*   --dry-run    : parse, validate and print; touch nothing          */
/* Exit: 0 = success / nothing to do;  1 = one or more jobs failed;   */
/*       2 = setup problem (not in a checkout, bad args).             */
/*--------------------------------------------------------------------*/

/* ====== FIELD MAPPING — edit to match your fossil ticket schema ===== */
FIELD_TITLE    = 'title'
FIELD_STATUS   = 'status'
FIELD_TYPE     = 'type'
FIELD_PRIORITY = 'priority'
FIELD_PROJECT  = 'project'      /* real RalphClip custom ticket column             */
FIELD_AGENT    = 'assignee'     /* real RalphClip custom ticket column             */
FIELD_SPEC     = 'comment'      /* task description the agent will act on          */
/* Other real custom columns you may set if you extend the line format:           */
/*   gate_type, depends (ticket IDs or story:Title), goal_id, goal_chain, accept. */
/* ==================================================================== */

/* ---- defaults & args ---- */
intakeDir = VALUE('RALPHCLIP_INTAKE_DIR',,'ENVIRONMENT')
IF intakeDir = '' THEN intakeDir = 'intake'
dryRun = 0

PARSE ARG argline
DO WHILE argline \= ''
  PARSE VAR argline tok argline
  SELECT
    WHEN tok = '--dry-run' THEN dryRun = 1
    WHEN tok = '--intake'  THEN PARSE VAR argline intakeDir argline
    OTHERWISE DO
      SAY 'batch-loader: unknown argument' tok
      EXIT 2
    END
  END
END
intakeDir = STRIP(intakeDir)

/* ---- must be inside the company checkout to add tickets ---- */
IF dryRun = 0 THEN DO
  IF \fileExists('.fslckout') & \fileExists('_FOSSIL_') THEN DO
    SAY 'batch-loader: not inside a Fossil checkout (no .fslckout).'
    SAY '              cd to the company repo, or run with --dry-run.'
    EXIT 2
  END
END

/* ---- governance: which types must wait for human approval ---- */
requireList = 'deploy client-facing delete'        /* fallback default */
IF fileExists('company.toml') THEN
  requireList = readRequireApproval('company.toml', requireList)

/* ---- collect the batch files ---- */
files. = ''
files.0 = 0
IF SysIsFile(intakeDir) = 1 THEN DO
  files.0 = 1 ; files.1 = intakeDir
END
ELSE IF SysIsFileDirectory(intakeDir) = 1 THEN
  CALL SysFileTree intakeDir'/*.txt', 'files.', 'FO'
ELSE DO
  SAY 'batch-loader: no intake at "'intakeDir'" — nothing to do.'
  EXIT 0
END

IF files.0 = 0 THEN DO
  SAY 'batch-loader: no *.txt jobs in "'intakeDir'" — nothing to do.'
  EXIT 0
END

/* ---- process ---- */
totalOk = 0 ; totalFail = 0 ; totalSkip = 0
SAY 'batch-loader: intake='intakeDir' files='files.0' dry-run='dryRun

DO f = 1 TO files.0
  file = files.f
  SAY '--' file
  s = .stream~new(file)
  IF s~open('read') \= 'READY:' THEN DO
    SAY '   FAIL cannot open file' ; totalFail = totalFail + 1 ; ITERATE f
  END

  lineNo = 0
  DO WHILE s~lines > 0
    line = STRIP(s~linein) ; lineNo = lineNo + 1
    IF line = '' THEN ITERATE
    IF LEFT(line, 1) = '#' THEN ITERATE

    PARSE VAR line project '|' agent '|' jtype '|' prio '|' title '|' spec
    project = STRIP(project) ; agent = STRIP(agent) ; jtype = STRIP(jtype)
    prio    = STRIP(prio)    ; title = STRIP(title) ; spec  = STRIP(spec)

    /* validate */
    IF title = '' | agent = '' | project = '' THEN DO
      SAY '   SKIP line' lineNo '- need project, agent and title'
      totalSkip = totalSkip + 1 ; ITERATE
    END
    IF \DATATYPE(prio, 'W') THEN prio = '3'
    IF jtype = '' THEN jtype = 'task'

    /* @file -> load spec body from a file */
    IF LEFT(spec, 1) = '@' THEN DO
      specPath = STRIP(SUBSTR(spec, 2))
      IF SysIsFile(specPath) = 1 THEN spec = readWhole(specPath)
      ELSE DO
        SAY '   SKIP line' lineNo '- spec file not found:' specPath
        totalSkip = totalSkip + 1 ; ITERATE
      END
    END

    /* governance gate: held vs open */
    IF WORDPOS(TRANSLATE(jtype), TRANSLATE(requireList)) > 0 THEN
      status = 'awaiting-approval'
    ELSE
      status = 'open'

    cmd = 'fossil ticket add' ,
          FIELD_TITLE    shq(title)   ,
          FIELD_STATUS   shq(status)  ,
          FIELD_TYPE     shq(jtype)   ,
          FIELD_PRIORITY shq(prio)    ,
          FIELD_PROJECT  shq(project) ,
          FIELD_AGENT    shq(agent)   ,
          FIELD_SPEC     shq(spec)

    IF dryRun THEN DO
      SAY '   [dry-run] '''title''' ->' status '('agent'@'project', type='jtype', pri='prio')'
      totalOk = totalOk + 1
    END
    ELSE DO
      ADDRESS SYSTEM cmd WITH OUTPUT STEM o. ERROR STEM e.
      IF RC = 0 THEN DO
        SAY '   OK   '''title''' ->' status
        totalOk = totalOk + 1
      END
      ELSE DO
        SAY '   FAIL ('RC') '''title''' :' firstLine(e.)
        totalFail = totalFail + 1
      END
    END
  END
  s~close

  /* archive the file so it is never reprocessed (idempotency) */
  IF \dryRun THEN DO
    archDir = intakeDir'/processed'
    ADDRESS SYSTEM 'mkdir -p' shq(archDir)
    ts = DATE('S')'-'CHANGESTR(':', TIME('N'), '')
    ADDRESS SYSTEM 'mv' shq(file) shq(archDir'/'ts'-'filespec('name', file))
  END
END

SAY 'batch-loader: created='totalOk' failed='totalFail' skipped='totalSkip' (dry-run='dryRun')'
IF totalFail > 0 THEN EXIT 1
EXIT 0

/*====================================================================*/
/* helpers                                                            */
/*====================================================================*/

::ROUTINE shq            /* POSIX single-quote a value for the shell  */
USE ARG s
RETURN "'" || CHANGESTR("'", s, "'\''") || "'"

::ROUTINE fileExists
USE ARG p
RETURN (SysIsFile(p) = 1) | (SysIsFileDirectory(p) = 1)

::ROUTINE readWhole
USE ARG p
s = .stream~new(p)
IF s~open('read') \= 'READY:' THEN RETURN ''
txt = s~charin(1, MAX(0, s~chars))
s~close
RETURN txt

::ROUTINE firstLine      /* first non-empty line of an OUTPUT/ERROR stem */
USE ARG st.
DO i = 1 TO st.0
  IF STRIP(st.i) \= '' THEN RETURN STRIP(st.i)
END
RETURN ''

::ROUTINE readRequireApproval
USE ARG p, dflt
s = .stream~new(p)
IF s~open('read') \= 'READY:' THEN RETURN dflt
res = dflt
DO WHILE s~lines > 0
  ln = s~linein
  IF POS('require_approval', ln) > 0 & POS('[', ln) > 0 THEN DO
    PARSE VAR ln . '[' inside ']' .
    list = ''
    DO WHILE inside \= ''
      PARSE VAR inside item ',' inside
      item = STRIP(item)
      item = STRIP(item, , '"')
      item = STRIP(item, , "'")
      item = STRIP(item)
      IF item \= '' THEN list = list item
    END
    IF list \= '' THEN res = STRIP(list)
    LEAVE
  END
END
s~close
RETURN res
