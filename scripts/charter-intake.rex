#!/usr/bin/env rexx
/*--------------------------------------------------------------------*/
/* charter-intake.rex — RalphClip wiki-driven project intake.         */
/*                                                                    */
/* THE FRONT DOOR: a human authors a project charter as a Fossil wiki */
/* page (Intake/<code>), attaches relevant files to it, sets clear    */
/* goals, declares the project type — and this agent turns it into a  */
/* fully provisioned, staffed, ticketed RalphClip project.            */
/*                                                                    */
/* DETERMINISTIC + TRUSTED + host-side: like batch-loader.rex it      */
/* writes company.fossil and the workspace, so it runs as a 'rexx'    */
/* agent (or standalone/cron) and is NEVER sandboxed. No LLM reads    */
/* the charter; the format is rigid and this parser is the contract.  */
/*                                                                    */
/* LIFECYCLE (the status: line on the charter page):                  */
/*   draft             — human is still writing; ignored              */
/*   ready             — human done: VALIDATE, write plan to the      */
/*                       page, -> awaiting-approval                   */
/*   awaiting-approval — parked for a human; ignored until changed    */
/*   approved          — human authorized: PROVISION everything,      */
/*                       -> active                                    */
/*   active | done     — steady state; listed on the dashboard        */
/*   error             — validation/provisioning failed; details in   */
/*                       the '== intake report ==' section. Fix the   */
/*                       page, set ready again.                       */
/*                                                                    */
/* APPROVAL GATE: nothing is created, spent, or written outside the   */
/* charter page itself until a human edits 'status: awaiting-approval'*/
/* to 'status: approved'. The Intake/Dashboard wiki page (regenerated */
/* every run) is the approval dashboard.                              */
/*                                                                    */
/* PROVISIONING (on approved):                                        */
/*   1. working_dir auto-created at <projects_root>/<code> + git init */
/*   2. every live wiki attachment exported to working_dir/docs/ and  */
/*      committed to the project git repo (=> visible at /work to     */
/*      sandboxed agents; see docs/PROJECT-GUIDE.md channel 1)        */
/*   3. Projects/<code>/Context and Goals/<CODE>-Gn wiki pages        */
/*   4. [projects.<code>] appended to company.toml                    */
/*   5. fresh per-project team from templates/teams/<type>/ (agents,  */
/*      skills, script stubs; budget split via {{BUDGET:frac}})       */
/*   6. seed tickets: one epic per goal -> <code>-planner (types      */
/*      coding/content/data); type external seeds one task per goal   */
/*      as awaiting-approval -> <code>-operator (no LLM planner)      */
/*   7. workspace changes fossil-committed (auditable intake)         */
/*                                                                    */
/* Usage: rexx charter-intake.rex [--dry-run]                         */
/*   Run from inside the company workspace (Fossil checkout).         */
/*   --dry-run: parse + validate + print; touch nothing (incl. wiki). */
/* Exit: 0 ok/nothing to do; 1 one or more charters failed; 2 setup.  */
/*                                                                    */
/* VERIFIED (fossil 2.23, live): wiki list/export/commit round-trips; */
/* attachment add; enumeration via the attachment table               */
/* (isLatest=1 AND src!='' = current live files); binary-safe export  */
/* via `fossil artifact <hash> <outfile>`.                            */
/* NOT runtime-verified: this ooRexx itself (no interpreter in the    */
/* build env) — smoke-test with --dry-run on a throwaway company.     */
/*--------------------------------------------------------------------*/

VALID_TYPES = 'coding content data external'

dryRun = 0
PARSE ARG argline
DO WHILE argline \= ''
  PARSE VAR argline tok argline
  SELECT
    WHEN tok = '--dry-run' THEN dryRun = 1
    OTHERWISE DO
      SAY 'charter-intake: unknown argument' tok
      EXIT 2
    END
  END
END

/* ---- must be inside the company checkout ---- */
IF \fileExists('.fslckout') & \fileExists('_FOSSIL_') THEN DO
  SAY 'charter-intake: not inside a Fossil checkout.'
  EXIT 2
END

/* ---- locate RalphClip home (for team templates) ---- */
rcHome = VALUE('RALPHCLIP_HOME',,'ENVIRONMENT')
IF rcHome = '' THEN DO
  PARSE SOURCE . . srcFile
  rcHome = LEFT(srcFile, LASTPOS('/', srcFile) - 1)     /* .../scripts   */
  rcHome = LEFT(rcHome,  LASTPOS('/', rcHome)  - 1)     /* repo root     */
END
templRoot = rcHome'/templates/teams'
IF SysIsFileDirectory(templRoot) \= 1 THEN DO
  SAY 'charter-intake: team templates not found at' templRoot
  SAY '                set RALPHCLIP_HOME to your ralphClip directory.'
  EXIT 2
END

/* ---- projects root: [intake] projects_root, else ~/projects ---- */
projectsRoot = readTomlKey('company.toml', 'projects_root', '')
IF projectsRoot = '' THEN
  projectsRoot = VALUE('HOME',,'ENVIRONMENT')'/projects'
IF LEFT(projectsRoot, 1) = '~' THEN
  projectsRoot = VALUE('HOME',,'ENVIRONMENT') || SUBSTR(projectsRoot, 2)

/* ---- governance list (seed tickets must respect it) ---- */
requireList = 'deploy client-facing delete'
IF fileExists('company.toml') THEN
  requireList = readRequireApproval('company.toml', requireList)

/* ---- enumerate charter pages ---- */
charters. = '' ; charters.0 = 0
ADDRESS SYSTEM 'fossil wiki list' WITH OUTPUT STEM wl.
IF RC \= 0 THEN DO
  SAY 'charter-intake: fossil wiki list failed.'
  EXIT 2
END
DO i = 1 TO wl.0
  pg = STRIP(wl.i)
  IF LEFT(pg, 7) = 'Intake/' & pg \= 'Intake/Dashboard' THEN DO
    n = charters.0 + 1 ; charters.n = pg ; charters.0 = n
  END
END
SAY 'charter-intake: found' charters.0 'charter page(s); dry-run='dryRun

totalOk = 0 ; totalFail = 0
dash. = '' ; dash.0 = 0        /* dashboard rows collected as we go */

DO c = 1 TO charters.0
  page = charters.c
  SAY '--' page

  body = wikiExport(page)
  IF body = '' THEN DO
    CALL dashRow page, '?', '(unreadable)', '-', 'page export failed'
    totalFail = totalFail + 1 ; ITERATE
  END

  /* strip any prior intake report — everything from the marker down   */
  /* is owned by this agent and regenerated                            */
  userBody = ownSectionStrip(body)

  /* ---- parse ---- */
  /* NOTE: header fields land in dedicated chXxx variables, NOT a stem
     indexed by field name — a compound like hdr.code would substitute
     the live variable CODE as the tail and corrupt itself.            */
  chCode = '' ; chType = '' ; chStatus = '' ; chBudget = '' ; chClient = ''
  goalsT. = '' ; goalsB. = '' ; goalsT.0 = 0 ; ctx = ''
  errs = parseCharter(userBody)

  code    = chCode
  ptype   = TRANSLATE(chType, 'abcdefghijklmnopqrstuvwxyz', -
                              'ABCDEFGHIJKLMNOPQRSTUVWXYZ')
  status  = TRANSLATE(chStatus, 'abcdefghijklmnopqrstuvwxyz', -
                                'ABCDEFGHIJKLMNOPQRSTUVWXYZ')
  budget  = chBudget

  SELECT
    WHEN status = 'draft' | status = '' THEN DO
      CALL dashRow page, code, ptype, 'draft', 'finish the page, set status: ready'
      ITERATE
    END
    WHEN status = 'awaiting-approval' THEN DO
      CALL dashRow page, code, ptype, 'awaiting-approval', -
           '** HUMAN: review page; edit to status: approved (or draft) **'
      ITERATE
    END
    WHEN status = 'active' | status = 'done' THEN DO
      CALL dashRow page, code, ptype, status, '-'
      ITERATE
    END
    WHEN status = 'error' THEN DO
      CALL dashRow page, code, ptype, 'error', 'see intake report on page; fix, set status: ready'
      ITERATE
    END
    WHEN status = 'ready' | status = 'approved' THEN NOP
    OTHERWISE DO
      CALL dashRow page, code, ptype, status, 'unknown status — use draft/ready/approved'
      ITERATE
    END
  END

  /* ---- validation (both ready and approved re-validate) ---- */
  IF code = '' THEN errs = errs';missing "code:"'
  ELSE IF \codeSafe(code) THEN errs = errs';code must be lowercase letters/digits/hyphens'
  IF WORDPOS(ptype, VALID_TYPES) = 0 THEN
    errs = errs';type must be one of:' VALID_TYPES
  IF \DATATYPE(budget, 'N') THEN errs = errs';budget must be numeric (USD)'
  ELSE IF budget <= 0 THEN errs = errs';budget must be > 0'
  IF goalsT.0 = 0 THEN errs = errs';at least one "== goal: <title> ==" section required'
  IF code \= '' & codeSafe(code) THEN DO
    IF page \= 'Intake/'code THEN
      errs = errs';page name must be Intake/'code' (matches "code:")'
    IF tomlHasProject('company.toml', code) THEN
      errs = errs';[projects.'code'] already exists in company.toml'
  END

  IF errs \= '' THEN DO
    SAY '   INVALID:' CHANGESTR(';', STRIP(errs, 'L', ';'), ' | ')
    IF \dryRun THEN DO
      rep = reportHeader('ERROR — fix and set status: ready')
      rep = rep || 'Validation errors:' || nl()
      e2 = STRIP(errs, 'L', ';')
      DO WHILE e2 \= ''
        PARSE VAR e2 one ';' e2
        rep = rep || '  - ' || one || nl()
      END
      CALL writeCharter page, userBody, 'error', rep
    END
    CALL dashRow page, code, ptype, 'error', 'validation failed — see page'
    totalFail = totalFail + 1
    ITERATE
  END

  /* ---- gather attachments (verified query) ---- */
  att. = '' ; att.0 = 0
  CALL listAttachments page

  workDir = projectsRoot'/'code
  planName = code'-planner' ; IF ptype = 'external' THEN planName = code'-operator'

  IF status = 'ready' THEN DO
    /*---------------- READY: publish the plan, park for approval ----*/
    SAY '   VALID ->' 'awaiting-approval'
    rep = reportHeader('AWAITING APPROVAL')
    rep = rep || 'Validated OK. On approval this will be provisioned:' || nl()
    rep = rep || '  working_dir : ' workDir ' (git init)' || nl()
    rep = rep || '  attachments : ' att.0 ' file(s) -> working_dir/docs/' || nl()
    DO a = 1 TO att.0
      PARSE VAR att.a fn '05'x hash
      rep = rep || '      - ' fn || nl()
    END
    rep = rep || '  team        : templates/teams/'ptype' -> fresh '||code||'-* agents' || nl()
    rep = rep || '  budget      : $'FORMAT(budget,,2) ' project cap; per-agent split per template' || nl()
    rep = rep || '  tickets     : one per goal ('goalsT.0') -> ' planName
    IF ptype = 'external' THEN rep = rep || ' (each awaiting-approval)'
    rep = rep || nl() || nl()
    rep = rep || 'TO APPROVE: edit the status line above to  status: approved' || nl()
    rep = rep || 'TO REVISE : edit content, keep/reset        status: ready'   || nl()
    IF dryRun THEN SAY '   [dry-run] would park as awaiting-approval'
    ELSE CALL writeCharter page, userBody, 'awaiting-approval', rep
    CALL dashRow page, code, ptype, 'awaiting-approval', -
         '** HUMAN: review page; edit to status: approved **'
    totalOk = totalOk + 1
    ITERATE
  END

  /*------------------ APPROVED: provision everything ---------------*/
  SAY '   APPROVED -> provisioning' code '('ptype')'
  IF dryRun THEN DO
    SAY '   [dry-run] would provision' workDir', team' ptype',' goalsT.0 'ticket(s)'
    CALL dashRow page, code, ptype, 'approved', '[dry-run] would provision now'
    totalOk = totalOk + 1
    ITERATE
  END

  perr = provision(page, code, ptype, budget, workDir, planName)
  IF perr \= '' THEN DO
    SAY '   PROVISION FAILED:' perr
    rep = reportHeader('ERROR — provisioning failed')
    rep = rep || perr || nl()
    rep = rep || 'Partially created artifacts may exist (see message).' || nl()
    rep = rep || 'Fix the cause, then set status: approved to retry.' || nl()
    CALL writeCharter page, userBody, 'error', rep
    CALL dashRow page, code, ptype, 'error', 'provisioning failed — see page'
    totalFail = totalFail + 1
    ITERATE
  END

  rep = reportHeader('ACTIVE')
  rep = rep || 'Provisioned '  || .FossilTs~ts || ':' || nl()
  rep = rep || '  working_dir : ' workDir || nl()
  rep = rep || '  context page: Projects/'code'/Context' || nl()
  rep = rep || '  goals       : ' goalsT.0 ' (Goals/'code'-G1 ...)' || nl()
  rep = rep || '  agents      : see agents/'code'-*.toml' || nl()
  rep = rep || '  next        : rexx orchestrate.rex --preflight && --dry-run' || nl()
  CALL writeCharter page, userBody, 'active', rep
  CALL dashRow page, code, ptype, 'active', '-'
  totalOk = totalOk + 1
END

/* ---- regenerate the approval dashboard ---- */
IF \dryRun THEN CALL writeDashboard
SAY 'charter-intake: processed='totalOk' failed='totalFail' (dry-run='dryRun')'
IF totalFail > 0 THEN EXIT 1
EXIT 0

/*====================================================================*/
/* provision — everything that happens on approval. Returns '' or an  */
/* error message. Order chosen so the cheapest/most reversible steps  */
/* fail first.                                                        */
/*====================================================================*/
provision:
  PARSE ARG pPage, pCode, pType, pBudget, pWork, pPlan

  /* 1. working_dir + git init */
  ADDRESS SYSTEM 'mkdir -p' shq(pWork'/docs')
  IF RC \= 0 THEN RETURN 'mkdir failed for' pWork
  IF SysIsFileDirectory(pWork'/.git') \= 1 THEN DO
    ADDRESS SYSTEM 'git -C' shq(pWork) 'init -q'
    IF RC \= 0 THEN RETURN 'git init failed in' pWork
  END

  /* 2. export attachments -> docs/ (verified: fossil artifact H FILE) */
  DO a = 1 TO att.0
    PARSE VAR att.a fn '05'x hash
    safe = FILESPEC('name', fn)                    /* no path tricks   */
    ADDRESS SYSTEM 'fossil artifact' shq(hash) shq(pWork'/docs/'safe)
    IF RC \= 0 THEN RETURN 'attachment export failed:' fn
  END
  IF att.0 > 0 THEN DO
    ADDRESS SYSTEM 'git -C' shq(pWork) 'add docs && git -C' shq(pWork) ,
      'commit -q -m' shq('charter-intake: import' att.0 'attachment(s) from' pPage)
    IF RC \= 0 THEN RETURN 'git commit of attachments failed (git user configured?)'
  END

  /* 3. wiki: project context + goal pages */
  ctxOut = '# ' pCode ' — project context' || nl() || nl()
  ctxOut = ctxOut || 'Type: ' pType || nl()
  IF ctx \= '' THEN ctxOut = ctxOut || nl() || ctx || nl()
  IF att.0 > 0 THEN DO
    ctxOut = ctxOut || nl() || 'Reference files (in working_dir):' || nl()
    DO a = 1 TO att.0
      PARSE VAR att.a fn '05'x .
      ctxOut = ctxOut || '  - docs/' || FILESPEC('name', fn) || nl()
    END
  END
  IF wikiCommit('Projects/'pCode'/Context', ctxOut) \= 0 THEN
    RETURN 'wiki commit failed: Projects/'pCode'/Context'

  goalIds = ''
  DO g = 1 TO goalsT.0
    gid = pCode'-G'g
    gBody = '# ' gid ': ' goalsT.g || nl() || nl() || goalsB.g || nl()
    IF wikiCommit('Goals/'gid, gBody) \= 0 THEN
      RETURN 'wiki commit failed: Goals/'gid
    IF goalIds = '' THEN goalIds = '"'gid'"'
    ELSE goalIds = goalIds', "'gid'"'
  END

  /* 4. company.toml project block (existence re-checked in validate) */
  blk = nl() || '[projects.'pCode']' || nl()
  IF chClient \= '' THEN blk = blk || 'client = "'chClient'"' || nl()
  blk = blk || 'budget_usd = 'FORMAT(pBudget,,2) || nl()
  blk = blk || 'working_dir = "'pWork'"' || nl()
  blk = blk || 'context_wiki = "Projects/'pCode'/Context"' || nl()
  blk = blk || 'goals = ['goalIds']' || nl()
  IF appendFile('company.toml', blk) \= 0 THEN
    RETURN 'could not append to company.toml'

  /* 5. team from template */
  tDir = templRoot'/'pType
  CALL SysFileTree tDir'/agents/*.toml', 'tt.', 'FO'
  IF tt.0 = 0 THEN RETURN 'no agent templates under' tDir'/agents'
  DO t = 1 TO tt.0
    src = tt.t
    base = FILESPEC('name', src)                  /* planner.toml ... */
    dst = 'agents/'pCode'-'base
    txt = readWhole(src)
    IF txt = '' THEN RETURN 'unreadable template' src
    txt = instantiate(txt, pCode, pBudget)
    IF writeWhole(dst, txt) \= 0 THEN RETURN 'could not write' dst
    SAY '     agent  ' dst
  END
  /* skills: copy template skills into workspace only if absent */
  CALL SysFileTree tDir'/skills/*.md', 'ts.', 'FO'
  DO t = 1 TO ts.0
    base = FILESPEC('name', ts.t)
    IF SysIsFile('skills/'base) = 1 THEN ITERATE
    ADDRESS SYSTEM 'mkdir -p skills && cp' shq(ts.t) shq('skills/'base)
    IF RC \= 0 THEN RETURN 'could not copy skill' base
    SAY '     skill  ' 'skills/'base
  END
  /* script stubs: per-project copies (user replaces the TODO bodies) */
  CALL SysFileTree tDir'/scripts/*', 'tc.', 'FO'
  DO t = 1 TO tc.0
    base = FILESPEC('name', tc.t)
    dst = 'scripts/'pCode'-'base
    txt = instantiate(readWhole(tc.t), pCode, pBudget)
    IF writeWhole(dst, txt) \= 0 THEN RETURN 'could not write' dst
    SAY '     script ' dst
  END

  /* 6. seed tickets — one per goal; governance-aware like batch-loader */
  DO g = 1 TO goalsT.0
    gid = pCode'-G'g
    IF pType = 'external' THEN DO
      tType = 'external' ; tStatus = 'awaiting-approval'  /* ALWAYS */
    END
    ELSE DO
      tType = 'epic'
      IF WORDPOS('epic', TRANSLATE(requireList, -
           'abcdefghijklmnopqrstuvwxyz','ABCDEFGHIJKLMNOPQRSTUVWXYZ')) > 0 THEN
        tStatus = 'awaiting-approval'
      ELSE tStatus = 'open'
    END
    ADDRESS SYSTEM 'fossil ticket add' ,
      'title'    shq(goalsT.g) ,
      'status'   shq(tStatus)  ,
      'type'     shq(tType)    ,
      'project'  shq(pCode)    ,
      'assignee' shq(pPlan)    ,
      'goal_id'  shq(gid)      ,
      'comment'  shq(goalsB.g)
    IF RC \= 0 THEN RETURN 'fossil ticket add failed for goal' gid
    SAY '     ticket ' '"'goalsT.g'" ->' pPlan '('tStatus')'
  END

  /* 7. commit workspace changes (auditable intake) */
  ADDRESS SYSTEM 'fossil addremove >/dev/null 2>&1'
  ADDRESS SYSTEM 'fossil commit -m' shq('charter-intake: provision project' pCode ,
                 '('pType') from' pPage) '--no-warnings >/dev/null 2>&1'
  /* commit RC not fatal: nothing-to-commit returns non-zero on some   */
  /* setups; artifacts above are already in place either way.          */
  RETURN ''

/*====================================================================*/
/* parseCharter — fill chXxx vars, goalsT./goalsB., ctx from body.    */
/* Header: key: value lines until the first '== ' section marker.     */
/* Sections: '== goal: <title> ==' (repeatable) and '== context =='.  */
/* Returns ';'-separated parse errors ('' if none).                   */
/*====================================================================*/
parseCharter: PROCEDURE EXPOSE chCode chType chStatus chBudget chClient goalsT. goalsB. ctx
  PARSE ARG raw
  perrs = ''
  ctx = ''
  mode = 'header' ; curTitle = '' ; curBody = ''
  work = raw
  DO WHILE work \= ''
    PARSE VAR work line '0a'x work
    line2 = STRIP(line)
    IF LEFT(line2, 3) = '== ' THEN DO
      /* close any open section */
      IF mode = 'goal' THEN CALL closeGoal
      IF mode = 'context' THEN ctx = STRIP(curBody, 'T', '0a'x)
      curBody = ''
      inner = STRIP(STRIP(line2, 'L', '='), 'T', '=')
      inner = STRIP(inner)
      IF TRANSLATE(LEFT(inner, 5)) = 'GOAL:' THEN DO
        mode = 'goal' ; curTitle = STRIP(SUBSTR(inner, 6))
        IF curTitle = '' THEN perrs = perrs';goal section without a title'
      END
      ELSE IF TRANSLATE(inner) = 'CONTEXT' THEN mode = 'context'
      ELSE DO
        mode = 'skip'
        perrs = perrs';unknown section "'inner'" (use goal:/context)'
      END
    END
    ELSE DO
      SELECT
        WHEN mode = 'header' THEN DO
          IF line2 = '' | LEFT(line2, 1) = '#' THEN NOP
          ELSE IF POS(':', line2) > 0 THEN DO
            PARSE VAR line2 k ':' v
            k = TRANSLATE(STRIP(k), 'abcdefghijklmnopqrstuvwxyz', -
                                    'ABCDEFGHIJKLMNOPQRSTUVWXYZ')
            v = STRIP(v)
            SELECT
              WHEN k = 'code'   THEN chCode   = v
              WHEN k = 'type'   THEN chType   = v
              WHEN k = 'status' THEN chStatus = v
              WHEN k = 'budget' THEN chBudget = v
              WHEN k = 'client' THEN chClient = v
              WHEN k = 'title'  THEN NOP        /* tolerated, unused */
              OTHERWISE perrs = perrs';unknown header key "'k'"'
            END
          END
          ELSE perrs = perrs';unparseable header line "'LEFT(line2,40)'"'
        END
        WHEN mode = 'goal' | mode = 'context' THEN
          curBody = curBody || line || '0a'x
        OTHERWISE NOP
      END
    END
  END
  IF mode = 'goal' THEN CALL closeGoal
  IF mode = 'context' THEN ctx = STRIP(curBody, 'T', '0a'x)
  RETURN perrs

closeGoal:
  IF curTitle \= '' THEN DO
    n = goalsT.0 + 1
    goalsT.n = curTitle
    goalsB.n = STRIP(curBody, 'T', '0a'x)
    goalsT.0 = n
  END
  curTitle = '' ; curBody = ''
  RETURN

/*====================================================================*/
/* helpers                                                            */
/*====================================================================*/

listAttachments:
  /* fills att. as 'filename<x05>hash' — query verified on fossil 2.23 */
  q = "SELECT filename || char(5) || src FROM attachment" ,
      "WHERE target=" sq(page) "AND isLatest=1 AND src!='' ORDER BY filename;"
  ADDRESS SYSTEM 'fossil sql' shq(q) WITH OUTPUT STEM aq.
  IF RC \= 0 THEN RETURN
  DO i = 1 TO aq.0
    r = STRIP(aq.i)
    r = STRIP(r, 'B', "'")
    IF r = '' THEN ITERATE
    n = att.0 + 1 ; att.n = r ; att.0 = n
  END
  RETURN

dashRow:
  PARSE ARG dPage, dCode, dType, dStatus, dNext
  n = dash.0 + 1
  dash.n = '| ['dPage']('dPage') | 'dCode' | 'dType' | **'dStatus'** | 'dNext' |'
  dash.0 = n
  RETURN

writeDashboard:
  d = '# Intake Dashboard' || nl() || nl()
  d = d || 'Regenerated by charter-intake.rex at ' .FossilTs~ts '. Do not edit' || nl()
  d = d || '(edit the charter pages instead). To approve a charter, open its' || nl()
  d = d || 'page and change the status line to  status: approved' || nl() || nl()
  d = d || '| charter | code | type | status | next action |' || nl()
  d = d || '|---------|------|------|--------|-------------|' || nl()
  IF dash.0 = 0 THEN d = d || '| (none — create Intake/<code> pages) | | | | |' || nl()
  DO i = 1 TO dash.0
    d = d || dash.i || nl()
  END
  d = d || nl() || 'New charter format: see docs/CHARTER-INTAKE.md' || nl()
  CALL wikiCommit 'Intake/Dashboard', d
  RETURN

reportHeader:
  PARSE ARG state
  r = nl() || '== intake report ==' || nl()
  r = r || 'state: ' state '   (written by charter-intake.rex ' .FossilTs~ts ')' || nl()
  RETURN r

writeCharter:
  /* rebuild page: user body with status line rewritten + our report   */
  PARSE ARG wPage, wUserBody, wStatus, wReport
  outB = '' ; done = 0
  wk = wUserBody
  DO WHILE wk \= ''
    PARSE VAR wk ln '0a'x wk
    IF \done & TRANSLATE(LEFT(STRIP(ln), 7)) = 'STATUS:' THEN DO
      outB = outB || 'status: ' || wStatus || '0a'x
      done = 1
    END
    ELSE outB = outB || ln || '0a'x
  END
  IF \done THEN outB = 'status: ' || wStatus || '0a'x || outB
  CALL wikiCommit wPage, STRIP(outB, 'T', '0a'x) || nl() || wReport
  RETURN

ownSectionStrip: PROCEDURE
  PARSE ARG b
  p = POS('== intake report ==', b)
  IF p = 0 THEN RETURN b
  RETURN STRIP(LEFT(b, p - 1), 'T', '0a'x) || '0a'x

wikiExport: PROCEDURE
  PARSE ARG wp
  ADDRESS SYSTEM 'fossil wiki export' shq(wp) WITH OUTPUT STEM w.
  IF RC \= 0 THEN RETURN ''
  o = ''
  DO i = 1 TO w.0
    o = o || w.i || '0a'x
  END
  RETURN o

wikiCommit: PROCEDURE
  PARSE ARG wp, content
  tf = '/tmp/rc-charter-'RANDOM(10000,99999)'.tmp'
  IF writeWhole(tf, content) \= 0 THEN RETURN 1
  /* --mimetype verified on fossil 2.23; pages the intake writes render */
  /* as markdown (tables on the dashboard). commit updates an existing  */
  /* page; create is needed the first time.                             */
  mt = '--mimetype text/x-markdown'
  ADDRESS SYSTEM 'fossil wiki commit' shq(wp) mt '<' shq(tf) '2>/dev/null'
  crc = RC
  IF crc \= 0 THEN DO
    ADDRESS SYSTEM 'fossil wiki create' shq(wp) mt '<' shq(tf) '2>/dev/null'
    crc = RC
  END
  CALL SysFileDelete tf
  RETURN crc

instantiate: PROCEDURE
  /* {{CODE}} -> code; {{BUDGET:<frac>}} -> FORMAT(budget*frac,,2)     */
  PARSE ARG t, iCode, iBudget
  t = CHANGESTR('{{CODE}}', t, iCode)
  DO WHILE POS('{{BUDGET:', t) > 0
    p = POS('{{BUDGET:', t)
    e = POS('}}', t, p)
    IF e = 0 THEN LEAVE
    frac = SUBSTR(t, p + 9, e - p - 9)
    IF \DATATYPE(frac, 'N') THEN frac = 0
    t = LEFT(t, p - 1) || FORMAT(iBudget * frac,,2) || SUBSTR(t, e + 2)
  END
  RETURN t

codeSafe: PROCEDURE
  PARSE ARG s
  IF s = '' THEN RETURN 0
  RETURN VERIFY(s, 'abcdefghijklmnopqrstuvwxyz0123456789-') = 0

tomlHasProject: PROCEDURE
  PARSE ARG p, cd
  RETURN POS('[projects.'cd']', readWhole(p)) > 0

readTomlKey: PROCEDURE
  /* flat single-key reader good enough for [intake] projects_root     */
  PARSE ARG p, key, dflt
  t = readWhole(p)
  DO WHILE t \= ''
    PARSE VAR t ln '0a'x t
    ln = STRIP(ln)
    IF LEFT(ln, LENGTH(key)) = key THEN DO
      PARSE VAR ln . '=' v
      v = STRIP(v) ; v = STRIP(v,,'"') ; v = STRIP(v,,"'")
      RETURN STRIP(v)
    END
  END
  RETURN dflt

readRequireApproval: PROCEDURE
  PARSE ARG p, dflt
  t = readWhole(p) ; res = dflt
  DO WHILE t \= ''
    PARSE VAR t ln '0a'x t
    IF POS('require_approval', ln) > 0 & POS('[', ln) > 0 THEN DO
      PARSE VAR ln . '[' inside ']' .
      list = ''
      DO WHILE inside \= ''
        PARSE VAR inside item ',' inside
        item = STRIP(STRIP(STRIP(item),,'"'),,"'")
        IF item \= '' THEN list = list item
      END
      IF list \= '' THEN res = STRIP(list)
      LEAVE
    END
  END
  RETURN res

appendFile: PROCEDURE
  PARSE ARG p, txt
  s = .stream~new(p)
  IF s~open('write append') \= 'READY:' THEN RETURN 1
  s~charout(txt)
  s~close
  RETURN 0

writeWhole: PROCEDURE
  PARSE ARG p, txt
  CALL SysFileDelete p
  s = .stream~new(p)
  IF s~open('write replace') \= 'READY:' THEN RETURN 1
  s~charout(txt)
  s~close
  RETURN 0

readWhole: PROCEDURE
  PARSE ARG p
  s = .stream~new(p)
  IF s~open('read') \= 'READY:' THEN RETURN ''
  txt = s~charin(1, MAX(0, s~chars))
  s~close
  RETURN txt

fileExists: PROCEDURE
  PARSE ARG p
  RETURN (SysIsFile(p) = 1) | (SysIsFileDirectory(p) = 1)

shq: PROCEDURE   /* POSIX single-quote for the shell */
  PARSE ARG s
  RETURN "'" || CHANGESTR("'", s, "'\''") || "'"

sq: PROCEDURE    /* SQL single-quote (for the verified attachment query) */
  PARSE ARG s
  RETURN "'" || CHANGESTR("'", s, "''") || "'"

nl: RETURN '0a'x

/* tiny timestamp helper class (avoids depending on lib/fossil.rex     */
/* so this tool stays standalone like batch-loader.rex)                */
::CLASS FossilTs PUBLIC
::METHOD ts CLASS
  RETURN DATE('S') TIME('N')
