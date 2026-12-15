#!/usr/bin/env rexx
/*--------------------------------------------------------------------*/
/* orchestrate.rex — RalphClip main orchestration loop                 */
/*                                                                     */
/* Ralph's simplicity meets Paperclip's organisational structure.       */
/* Reads company.toml, queries Fossil tickets, dispatches agents,      */
/* enforces budgets and governance, logs everything.                    */
/*                                                                     */
/* v2.0 — Error recovery, handoff protocol, observability.            */
/*                                                                     */
/* Usage: rexx orchestrate.rex [company_toml_path]                     */
/*--------------------------------------------------------------------*/

SIGNAL ON HALT   NAME cleanup
/* Do NOT trap ERROR: nonzero RCs from ADDRESS SYSTEM are normal control */
/* flow here (runtime probes, quality gates, grep). Trapping ERROR makes */
/* the first failing host command kill the entire run.                   */
SIGNAL ON SYNTAX NAME syntaxHandler

RALPHCLIP_VERSION = '2.3.0'

/* Resolve paths */
PARSE SOURCE . . sourceFile
ralphclipHome = LEFT(sourceFile, LASTPOS('/', sourceFile) - 1)

/* Epoch-second arithmetic (expected_by watchdog) needs more than the   */
/* default 9 significant digits.                                        */
NUMERIC DIGITS 18

/* Load libraries */
CALL (ralphclipHome'/lib/toml.rex')
CALL (ralphclipHome'/lib/fossil.rex')
CALL (ralphclipHome'/lib/trace.rex')
CALL (ralphclipHome'/lib/handoff.rex')
CALL (ralphclipHome'/lib/parked.rex')
CALL (ralphclipHome'/lib/actuation.rex')
CALL (ralphclipHome'/lib/escalation.rex')
CALL (ralphclipHome'/lib/mutex.rex')
CALL (ralphclipHome'/lib/worker.rex')
CALL (ralphclipHome'/lib/scheduler.rex')
CALL (ralphclipHome'/adapters.rex')
CALL (ralphclipHome'/lib/safety.rex')

/*--------------------------------------------------------------------*/
/* Preflight checks                                                    */
/*--------------------------------------------------------------------*/
IF \(.FossilHelper~preflight()) THEN EXIT 1

/*--------------------------------------------------------------------*/
/* Configuration                                                       */
/*--------------------------------------------------------------------*/
companyToml = 'company.toml'
dryRun = 0
preflightMode = 0

/* The rexx command passes the whole command line as ONE argument     */
/* string, so split it into words (flags may be combined with a path). */
cmdLine = ''
DO i = 1 TO ARG()
   cmdLine = cmdLine ARG(i)
END
DO i = 1 TO WORDS(cmdLine)
   a = WORD(cmdLine, i)
   IF a = '--dry-run' THEN dryRun = 1
   ELSE IF a = '--preflight' THEN preflightMode = 1
   ELSE companyToml = a
END

IF \SysFileExists(companyToml) THEN DO
   SAY '[FATAL] Cannot find' companyToml
   EXIT 1
END

config = .TomlParser~parse(companyToml)
companyName   = .TomlParser~get(config, 'company.name', 'Unnamed')
companyCap    = .TomlParser~get(config, 'company.monthly_budget_usd', 0)
maxIterations = .TomlParser~get(config, 'orchestrator.max_iterations', 5)
logDir        = .TomlParser~get(config, 'orchestrator.log_dir', 'runs')

/* Governance config */
requireApproval = .TomlParser~get(config, 'governance.require_approval', '')
maxFailures     = .TomlParser~get(config, 'governance.escalation.max_consecutive_failures', 3)
maxGateFailures = .TomlParser~get(config, 'governance.escalation.max_gate_failures', 3)
IF \DATATYPE(maxGateFailures, 'W') THEN maxGateFailures = 3
notifyFile      = .TomlParser~get(config, 'governance.escalation.notification_file', -
                  '/tmp/ralphclip-escalation.txt')

/* Reject path traversal in notifyFile */
IF POS('..', notifyFile) > 0 THEN DO
   SAY '[SECURITY] notification_file contains "..". Using default.'
   notifyFile = '/tmp/ralphclip-escalation.txt'
END

/* Run ID — ISO 8601 compact format for tracing */
isoTs = .FossilHelper~isoTimestampCompact()
runId = 'run-'isoTs
logDir = .FossilHelper~shellSafeStrict(logDir)
runDir = logDir'/'runId
ADDRESS SYSTEM 'mkdir -p "' || runDir || '"'

SAY '================================================================'
SAY ' RalphClip v'RALPHCLIP_VERSION '—' companyName
SAY ' Run:' runId
IF dryRun THEN SAY ' Mode: DRY RUN (no agents will be dispatched)'
SAY '================================================================'

/*--------------------------------------------------------------------*/
/* Initialise cost table and tracer                                    */
/*--------------------------------------------------------------------*/
costTable = .TraceWriter~buildCostTable(config)
/* The same table prices budget accounting in the adapters. */
.environment~put(costTable, 'RALPHCLIP.COSTTABLE')
tracer = .TraceWriter~new(runId, 'traces', costTable, RALPHCLIP_VERSION)
tracer~start()
tracer~span('orchestrator.init', '', .FossilHelper~isoTimestamp(), -
            0, 0, 0, 'ok', '', '', 'Loaded config, initialised tracer')

/* Register crash handler globals */
CALL safetyInit runDir, tracer

/* Fossil mutex for concurrent access */
mutex = .FossilMutex~new()
.environment~put(mutex, 'RALPHCLIP.MUTEX')

/*--------------------------------------------------------------------*/
/* Extended preflight: verify all agent runtimes and working dirs      */
/*--------------------------------------------------------------------*/
IF preflightMode THEN DO
   SAY ''
   SAY '--- Extended Preflight ---'
   SAY ''
   errors = 0

   /* Check agent configs */
   ADDRESS SYSTEM 'ls agents/*.toml 2>/dev/null' WITH OUTPUT STEM pfAgents.
   IF pfAgents.0 = 0 THEN DO
      SAY '[preflight] WARNING: No agent TOML files found in agents/'
      errors = errors + 1
   END
   ELSE DO a = 1 TO pfAgents.0
      af = STRIP(pfAgents.a)
      IF af = '' THEN ITERATE
      ac = .TomlParser~parse(af)
      aName = FILESPEC('N', af)
      aName = LEFT(aName, LASTPOS('.', aName) - 1)
      aRuntime = .TomlParser~get(ac, 'runtime', 'claude')
      aScript  = .TomlParser~get(ac, 'script', '')
      aWorkDir = .TomlParser~get(ac, 'working_dir', '')

      /* Check runtime availability.                                    */
      /* LLM runtimes dispatch through the Podman sandbox, so the check */
      /* is: podman present + runtime image built + a key reachable     */
      /* (per-agent secret file or the provider env var fallback).      */
      SELECT
         WHEN aRuntime = 'claude' | aRuntime = 'claude-code' THEN DO
            aImg = .TomlParser~get(ac, 'sandbox.image', '')
            aProf = .TomlParser~get(ac, 'sandbox.profile', '')
            errors = errors + preflightSandboxed(aName, 'claude', 'ANTHROPIC_API_KEY', aImg, aProf)
         END
         WHEN aRuntime = 'mistral' | aRuntime = 'mistral-vibe' THEN DO
            aImg = .TomlParser~get(ac, 'sandbox.image', '')
            aProf = .TomlParser~get(ac, 'sandbox.profile', '')
            errors = errors + preflightSandboxed(aName, 'mistral', 'MISTRAL_API_KEY', aImg, aProf)
         END
         WHEN aRuntime = 'gemini' | aRuntime = 'gemini-cli' THEN DO
            aImg = .TomlParser~get(ac, 'sandbox.image', '')
            aProf = .TomlParser~get(ac, 'sandbox.profile', '')
            errors = errors + preflightSandboxed(aName, 'gemini', 'GEMINI_API_KEY', aImg, aProf)
         END
         WHEN aRuntime = 'trinity' THEN DO
            aImg = .TomlParser~get(ac, 'sandbox.image', '')
            aProf = .TomlParser~get(ac, 'sandbox.profile', '')
            errors = errors + preflightSandboxed(aName, 'trinity', 'OPENROUTER_API_KEY', aImg, aProf)
         END
         WHEN aRuntime = 'grok' | aRuntime = 'grok-build' THEN DO
            aImg = .TomlParser~get(ac, 'sandbox.image', '')
            aProf = .TomlParser~get(ac, 'sandbox.profile', '')
            errors = errors + preflightSandboxed(aName, 'grok', 'XAI_API_KEY', aImg, aProf)
         END
         WHEN aRuntime = 'grok-api' THEN DO
            aImg = .TomlParser~get(ac, 'sandbox.image', '')
            aProf = .TomlParser~get(ac, 'sandbox.profile', '')
            errors = errors + preflightSandboxed(aName, 'grok-api', 'XAI_API_KEY', aImg, aProf)
         END
         WHEN aRuntime = 'fugu' | aRuntime = 'sakana' THEN DO
            aImg = .TomlParser~get(ac, 'sandbox.image', '')
            aProf = .TomlParser~get(ac, 'sandbox.profile', '')
            errors = errors + preflightSandboxed(aName, 'fugu', 'SAKANA_API_KEY', aImg, aProf)
         END
         WHEN aRuntime = 'zerostack' THEN DO
            aImg = .TomlParser~get(ac, 'sandbox.image', '')
            aProf = .TomlParser~get(ac, 'sandbox.profile', '')
            errors = errors + preflightSandboxed(aName, 'zerostack', 'OPENROUTER_API_KEY', aImg, aProf)
         END
         WHEN aRuntime = 'zerostack-local' THEN DO
            /* local lane: no key at all; needs the image + rc-ollama up */
            aImg = .TomlParser~get(ac, 'sandbox.image', '')
            IF aImg = '' THEN aImg = 'ralphclip-agent:zerostack'
            ADDRESS SYSTEM 'command -v podman >/dev/null 2>&1'
            IF RC \= 0 THEN DO
               SAY '[preflight] FAIL:' aName '— podman not found'
               errors = errors + 1
            END
            ELSE DO
               ADDRESS SYSTEM 'podman image exists "' || aImg || '" 2>/dev/null'
               IF RC \= 0 THEN DO
                  SAY '[preflight] FAIL:' aName '— image' aImg 'not built (sandbox/setup-sandbox.sh)'
                  errors = errors + 1
               END
               ELSE DO
                  IF \containerRunning('rc-ollama') THEN DO
                     SAY '[preflight] FAIL:' aName '— rc-ollama not running (sandbox/setup-local-llm.sh)'
                     errors = errors + 1
                  END
                  ELSE SAY '[preflight] OK:' aName '— local lane ready (image + rc-ollama)'
               END
            END
         END
         WHEN aRuntime = 'script' | aRuntime = 'bash' THEN DO
            IF aScript \= '' & \SysFileExists(aScript) THEN DO
               SAY '[preflight] FAIL:' aName '— script not found:' aScript
               errors = errors + 1
            END
            ELSE SAY '[preflight] OK:' aName '— script runtime'
         END
         WHEN aRuntime = 'rexx' | aRuntime = 'oorexx' THEN DO
            IF aScript \= '' & \SysFileExists(aScript) THEN DO
               SAY '[preflight] FAIL:' aName '— rexx script not found:' aScript
               errors = errors + 1
            END
            ELSE SAY '[preflight] OK:' aName '— rexx runtime'
         END
         OTHERWISE SAY '[preflight] WARN:' aName '— unknown runtime:' aRuntime
      END

      /* Budgets only work if spend can be priced. Claude and Mistral     */
      /* report their own cost; every other paid LLM runtime needs a rate. */
      IF WORDPOS(aRuntime, 'gemini gemini-cli trinity grok grok-build grok-api fugu sakana zerostack') > 0 THEN DO
         aModel = .TomlParser~get(ac, 'model', '')
         aRates = .TraceWriter~ratesFor(costTable, aRuntime, aModel)
         priced = 0
         IF aRates \= .nil THEN DO
            IF aRates~hasIndex('input') THEN IF aRates['input'] > 0 THEN priced = 1
            IF aRates~hasIndex('output') THEN IF aRates['output'] > 0 THEN priced = 1
         END
         IF \priced THEN
            SAY '[preflight] WARN:' aName '— no rate for runtime' aRuntime -
               '(model "' || aModel || '"): spend will record as $0 and budgets will not' -
               'trip. Set [cost_per_million_tokens.<model or runtime>] in company.toml.'
      END

      /* Check working directory */
      IF aWorkDir \= '' THEN DO
         IF LEFT(aWorkDir, 1) = '~' THEN
            aWorkDir = VALUE('HOME',, 'ENVIRONMENT') || SUBSTR(aWorkDir, 2)
         ADDRESS SYSTEM 'test -d "' || aWorkDir || '"'
         IF RC \= 0 THEN DO
            SAY '[preflight] FAIL:' aName '— working_dir does not exist:' aWorkDir
            errors = errors + 1
         END
      END
   END

   /* Check project working dirs */
   projectSections = .TomlParser~sections(config, 'projects')
   DO p = 1 TO projectSections~items
      projKey = projectSections[p]
      projDir = .TomlParser~get(config, projKey'.working_dir', '.')
      IF LEFT(projDir, 1) = '~' THEN
         projDir = VALUE('HOME',, 'ENVIRONMENT') || SUBSTR(projDir, 2)
      ADDRESS SYSTEM 'test -d "' || projDir || '"'
      IF RC \= 0 THEN DO
         SAY '[preflight] FAIL: project' projKey '— working_dir does not exist:' projDir
         errors = errors + 1
      END
      ELSE SAY '[preflight] OK: project' projKey '— working_dir exists'
   END

   SAY ''
   IF errors = 0 THEN
      SAY '[preflight] All checks passed.'
   ELSE
      SAY '[preflight]' errors 'check(s) failed.'
   EXIT errors
END

/*--------------------------------------------------------------------*/
/* Create required directories                                         */
/*--------------------------------------------------------------------*/
ADDRESS SYSTEM 'mkdir -p parked_tasks handoffs traces escalations debug/mcp_dry_run actuations'

/*--------------------------------------------------------------------*/
/* R1: anchor the actuation ledger at an ABSOLUTE path and export it so */
/* child actuator scripts (bash/rexx) write to the same ledger as the  */
/* orchestrator. The dir lives inside the Fossil checkout so the        */
/* existing addremove/commit calls make the markers durable.           */
/*--------------------------------------------------------------------*/
ADDRESS SYSTEM 'pwd' WITH OUTPUT STEM pwd.
workspaceDir = ''
IF pwd.0 > 0 THEN workspaceDir = STRIP(pwd.1)
IF workspaceDir = '' THEN workspaceDir = '.'
ledgerDir = workspaceDir'/actuations'
CALL VALUE 'RALPHCLIP_LEDGER', ledgerDir, 'ENVIRONMENT'
CALL VALUE 'RALPHCLIP_HOME', ralphclipHome, 'ENVIRONMENT'

/*--------------------------------------------------------------------*/
/* Process pending human escalation responses                          */
/*--------------------------------------------------------------------*/
escalResponses = .EscalationReader~scanPending('escalations')
IF escalResponses~items > 0 THEN DO
   SAY '[escalation] Processing' escalResponses~items 'human response(s)...'
   DO er = 1 TO escalResponses~items
      resp = escalResponses[er]
      SAY '[escalation]' resp['action'] '→' resp['task'] -
         '(ticket:' resp['ticket_id']')'
      .EscalationReader~applyResponse(resp)
   END
   SAY '[escalation] Done.'
   SAY ''
END

/*--------------------------------------------------------------------*/
/* R4: Startup sweep for stale in-progress tickets.                     */
/* At startup no run is active (we hold the flock from ralphclip-run),  */
/* so any in-progress ticket is an orphan from a previous run that      */
/* died. Use the actuation ledger to recover it SAFELY:                 */
/*   - already actuated (side-effect fired) -> move to in-flight so the */
/*     reconcile phase confirms against external reality (never re-fire)*/
/*   - not actuated -> safe to reopen for a fresh attempt.              */
/*--------------------------------------------------------------------*/
IF \dryRun THEN CALL runStartupSweep

/*--------------------------------------------------------------------*/
/* R3: Reconcile phase. Advance every in-flight ticket by asking its    */
/* dispatching agent's reconcile_script what the external system        */
/* ACTUALLY reports now (level-triggered, not edge), and apply the      */
/* watchdog (expected_by) so a lost signal escalates instead of         */
/* stalling silently. Recovers both the crash-mid-print and the         */
/* dropped-channel cases.                                               */
/*--------------------------------------------------------------------*/
IF \dryRun THEN CALL runReconcilePhase runId, notifyFile

/*--------------------------------------------------------------------*/
/* Company budget gate                                                 */
/*--------------------------------------------------------------------*/
companySpent = mutex~readBudgetSpent()
CALL logGov 'RUN START', 'all', 'orchestrate.rex triggered'

IF companyCap > 0 & companySpent >= companyCap THEN DO
   CALL logGov 'BUDGET HALT', 'all', -
      'Company ceiling reached:' companySpent '/' companyCap
   SAY '[BUDGET] Company budget exhausted:' companySpent '/' companyCap
   tracer~finish()
   EXIT 0
END
SAY '[BUDGET]' FORMAT(companySpent,,2) '/' FORMAT(companyCap,,2) 'USD'

/*--------------------------------------------------------------------*/
/* Load projects                                                       */
/*--------------------------------------------------------------------*/
projectSections = .TomlParser~sections(config, 'projects')
completedAgents = ''  /* track which agents completed work this run */
totalCompleted = 0
totalFailed = 0
totalParked = 0
totalDispatched = 0
lastCompletedTask = ''   /* for handoff chain tracking */
lastCompletedAdapter = ''
lastCompletedFossilRef = ''

DO p = 1 TO projectSections~items
   projKey  = projectSections[p]
   projCode = SUBSTR(projKey, LASTPOS('.', projKey) + 1)
   projDir  = .TomlParser~get(config, projKey'.working_dir', '.')
   projCap  = .TomlParser~get(config, projKey'.budget_usd', 0)
   projCtxPage = .TomlParser~get(config, projKey'.context_wiki', '')

   /* Expand ~ in path */
   IF LEFT(projDir, 1) = '~' THEN
      projDir = VALUE('HOME',, 'ENVIRONMENT') || SUBSTR(projDir, 2)

   /* Project budget gate */
   projSpent = mutex~readProjectSpend(projCode)
   IF projSpent >= projCap & projCap > 0 THEN DO
      CALL logGov 'BUDGET HOLD', projCode, -
         'Project budget reached:' projSpent '/' projCap
      SAY '[' || projCode || '] Project budget exhausted. Skipping.'
      ITERATE
   END

   SAY ''
   SAY '==== Project:' projCode '===='

   /* Load project context from wiki */
   projCtx = ''
   IF projCtxPage \= '' THEN projCtx = .FossilHelper~wikiExport(projCtxPage)

   /*-----------------------------------------------------------------*/
   /* CANDIDATE DISCOVERY: Find eligible agents (no claims yet)        */
   /*-----------------------------------------------------------------*/
   agentFiles. = ''
   ADDRESS SYSTEM 'ls agents/*.toml 2>/dev/null' WITH OUTPUT STEM agentFiles.
   scheduler = .WaveScheduler~new()

   DO a = 1 TO agentFiles.0
      agentFile = STRIP(agentFiles.a)
      IF agentFile = '' THEN ITERATE

      ac = .TomlParser~parse(agentFile)
      agentName     = FILESPEC('N', agentFile)
      agentName     = LEFT(agentName, LASTPOS('.', agentName) - 1)
      agentRuntime  = .TomlParser~get(ac, 'runtime', 'claude')
      agentModel    = .TomlParser~get(ac, 'model', '')
      agentBudget   = .TomlParser~get(ac, 'budget_usd', 0)
      agentProjects = .TomlParser~get(ac, 'projects', '')
      agentTrigger  = .TomlParser~get(ac, 'trigger', 'ticket')
      agentOwnDir   = .TomlParser~get(ac, 'working_dir', '')

      fallbackAdapters = .TomlParser~get(ac, 'fallback_adapters', '')
      IF fallbackAdapters = '' THEN DO
         legacyFb = .TomlParser~get(ac, 'fallback_runtime', '')
         IF legacyFb \= '' THEN fallbackAdapters = legacyFb
      END

      taskMaxRetries  = .TomlParser~get(ac, 'max_retries', 1)
      taskBackoff     = .TomlParser~get(ac, 'backoff', 'fixed')
      taskBackoffBase = .TomlParser~get(ac, 'backoff_base_seconds', 0)
      taskFailAction  = .TomlParser~get(ac, 'fail_action', 'park')
      IF \DATATYPE(taskMaxRetries, 'W') THEN taskMaxRetries = 1
      IF \DATATYPE(taskBackoffBase, 'N') THEN taskBackoffBase = 0

      agentProjectCount = WORDS(agentProjects)
      IF agentOwnDir \= '' & agentProjectCount <= 1 THEN
         agentWorkDir = agentOwnDir
      ELSE
         agentWorkDir = projDir
      IF LEFT(agentWorkDir, 1) = '~' THEN
         agentWorkDir = VALUE('HOME',, 'ENVIRONMENT') || SUBSTR(agentWorkDir, 2)

      /* Input validation: reject path traversal and unknown runtimes */
      IF POS('..', agentWorkDir) > 0 THEN DO
         SAY '[SECURITY] Agent' agentName 'has ".." in working_dir. Skipping.'
         ITERATE
      END
      agentScript = .TomlParser~get(ac, 'script', '')
      IF agentScript \= '' & POS('..', agentScript) > 0 THEN DO
         SAY '[SECURITY] Agent' agentName 'has ".." in script path. Skipping.'
         ITERATE
      END
      knownRuntimes = 'claude claude-code mistral mistral-vibe gemini gemini-cli trinity grok grok-build grok-api fugu sakana zerostack zerostack-local script bash rexx oorexx mcp-bridge'
      IF WORDPOS(agentRuntime, knownRuntimes) = 0 THEN DO
         SAY '[SECURITY] Agent' agentName 'has unknown runtime "'agentRuntime'". Skipping.'
         ITERATE
      END

      /* Static eligibility checks */
      IF agentProjects \= '' & WORDPOS(projCode, agentProjects) = 0 THEN ITERATE
      agentSpent = mutex~readAgentSpend(agentName)
      IF agentSpent >= agentBudget & agentBudget > 0 THEN DO
         CALL logGov 'BUDGET HOLD', projCode, -
            agentName 'budget reached:' agentSpent '/' agentBudget
         ITERATE
      END
      IF agentTrigger = 'manual' THEN ITERATE
      /* cron:<5-field expr> — eligible only in runs whose start time    */
      /* matches. The scheduler assumes this was decided at plan time.   */
      IF LEFT(agentTrigger, 5) = 'cron:' THEN
         IF \matchesCron(STRIP(SUBSTR(agentTrigger, 6))) THEN ITERATE

      adapterRuntimes = agentRuntime
      IF fallbackAdapters \= '' THEN
         adapterRuntimes = adapterRuntimes fallbackAdapters

      /* Peek at the agent's next ticket to get dependency info.
         Read-only — no status change. If no ticket, skip. */
      peekTicket = .FossilHelper~ticketPeek(agentName, projCode)
      IF peekTicket = '' THEN ITERATE
      PARSE VAR peekTicket . '|' . '|' . '|' peekDeps '|' .
      peekDeps = STRIP(peekDeps)

      /* Register scheduling candidate — carry all config through */
      candidate = .Directory~new
      candidate['agentName']       = agentName
      candidate['trigger']         = agentTrigger
      candidate['deps']            = peekDeps
      candidate['workDir']         = agentWorkDir
      candidate['agentRole']       = .TomlParser~get(ac, 'role', agentName)
      candidate['agentRuntime']    = agentRuntime
      candidate['agentModel']      = agentModel
      candidate['agentScript']     = .TomlParser~get(ac, 'script', '')
      candidate['agentSkill']      = .TomlParser~get(ac, 'skill', '')
      candidate['agentAllowed']    = .TomlParser~get(ac, 'allowed_paths', '')
      candidate['agentForbid']     = .TomlParser~get(ac, 'forbidden_paths', '')
      candidate['agentCtx']        = .TomlParser~get(ac, 'context', '')
      candidate['agentConfig']     = ac
      candidate['taskMaxRetries']  = taskMaxRetries
      candidate['taskBackoff']     = taskBackoff
      candidate['taskBackoffBase'] = taskBackoffBase
      candidate['taskFailAction']  = taskFailAction
      candidate['adapterRuntimes'] = adapterRuntimes
      candidate['fallbackModel']   = .TomlParser~get(ac, 'fallback_model', '')
      candidate['skipPermissions'] = .TomlParser~get(ac, 'skip_permissions', 0)
      candidate['sandboxProfile']  = .TomlParser~get(ac, 'sandbox.profile', '')
      candidate['sandboxImage']    = .TomlParser~get(ac, 'sandbox.image', '')
      candidate['resource']        = .TomlParser~get(ac, 'resource', '')
      candidate['maxRuntimeSecs']  = .TomlParser~get(ac, 'max_runtime_seconds', 3600)

      scheduler~addCandidate(candidate)
   END /* candidate discovery */

   /*-----------------------------------------------------------------*/
   /* WAVE SCHEDULING: dependency-aware concurrency tiers               */
   /*-----------------------------------------------------------------*/
   waves = scheduler~buildWaves(completedAgents)

   IF waves~items > 0 THEN
      .WaveScheduler~describeWaves(waves)

   /*-----------------------------------------------------------------*/
   /* WAVE EXECUTION LOOP                                              */
   /*-----------------------------------------------------------------*/
   DO w = 1 TO waves~items
      wave = waves[w]
      SAY '---- Wave' w 'of' waves~items '('wave~items 'agents) ----'

      /* -- WAVE PLAN: claim tickets, build prompts -- */
      dispatchQueue = .Array~new

      DO wc = 1 TO wave~items
         c = wave[wc]
         agentName = c['agentName']

         ticket = mutex~claimTicket(agentName, projCode, c['resource'])
         IF ticket = '' THEN ITERATE

         PARSE VAR ticket ticketId '|' ticketTitle '|' goalChain '|' deps '|' gateType
         ticketId = STRIP(ticketId); ticketTitle = STRIP(ticketTitle)
         goalChain = STRIP(goalChain); deps = STRIP(deps); gateType = STRIP(gateType)

         IF deps \= '' & \(mutex~allDepsClosed(deps)) THEN DO
            SAY '['agentName'] "'ticketTitle'" has unmet deps. Releasing.'
            mutex~ticketChange(ticketId, 'status=open')
            ITERATE
         END

         ticketType = mutex~ticketField(ticketId, 'type')
         IF requiresApproval(ticketType, requireApproval) THEN DO
            mutex~ticketChange(ticketId, 'status=awaiting-approval')
            CALL logGov 'APPROVAL REQUIRED', projCode, -
               'Ticket "'ticketTitle'" needs human approval'
            totalParked = totalParked + 1
            ITERATE
         END

         CALL logGov 'DISPATCHED', projCode, -
            agentName '→ "'ticketTitle'" [wave' w']'
         IF c['skipPermissions'] = 1 THEN
            CALL logGov 'SECURITY WARNING', projCode, -
               agentName 'dispatched with skip_permissions=true'
         SAY '['agentName'] Queued:' ticketTitle
         totalDispatched = totalDispatched + 1
         tracer~countTask('ok')

         /* Build prompt */
         prompt = ''
         agentSkill = c['agentSkill']
         IF agentSkill \= '' & SysFileExists('skills/'agentSkill'.md') THEN
            prompt = readFile('skills/'agentSkill'.md')
         prompt = prompt || '0a'x
         prompt = prompt || 'Role:' c['agentRole'] || '0a'x
         IF goalChain \= '' THEN
            prompt = prompt || 'Goal ancestry: <goal>' || goalChain || '</goal>' || '0a'x
         prompt = prompt || 'Task: <task>' || ticketTitle || '</task>' || '0a'x
         IF c['agentCtx'] \= '' THEN
            prompt = prompt || '0a'x || c['agentCtx'] || '0a'x
         IF projCtx \= '' THEN
            prompt = prompt || '0a'x || 'Project context:' || '0a'x || projCtx || '0a'x
         learnings = .FossilHelper~wikiExport('AgentLearnings/'agentName)
         IF learnings \= '' & learnings \= 'No learnings yet.' THEN
            prompt = prompt || '0a'x || 'Learnings:' || '0a'x || learnings || '0a'x
         prompt = injectHandoffContext(ticketId, deps, prompt)
         IF c['agentAllowed'] \= '' THEN DO
            prompt = prompt || '0a'x || 'SCOPE: Only modify:' c['agentAllowed'] || '0a'x
            IF c['agentForbid'] \= '' THEN
               prompt = prompt || 'Do NOT touch:' c['agentForbid'] || '0a'x
         END
         prompt = prompt || '0a'x || 'When done, output <promise>COMPLETE</promise>.' || '0a'x

         taskSpec = .Directory~new
         taskSpec['agentName']       = agentName
         taskSpec['agentRuntime']    = c['agentRuntime']
         taskSpec['agentModel']      = c['agentModel']
         taskSpec['agentScript']     = c['agentScript']
         taskSpec['agentWorkDir']    = c['workDir']
         taskSpec['ticketId']        = ticketId
         taskSpec['ticketTitle']     = ticketTitle
         taskSpec['ticketType']      = ticketType
         taskSpec['goalChain']       = goalChain
         taskSpec['gateType']        = gateType
         taskSpec['projCode']        = projCode
         taskSpec['prompt']          = prompt
         taskSpec['taskMaxRetries']  = c['taskMaxRetries']
         taskSpec['taskBackoff']     = c['taskBackoff']
         taskSpec['taskBackoffBase'] = c['taskBackoffBase']
         taskSpec['taskFailAction']  = c['taskFailAction']
         taskSpec['adapterRuntimes'] = c['adapterRuntimes']
         taskSpec['fallbackModel']   = c['fallbackModel']
         taskSpec['skipPermissions'] = c['skipPermissions']
         taskSpec['sandboxProfile']  = c['sandboxProfile']
         taskSpec['sandboxImage']    = c['sandboxImage']
         taskSpec['maxIterations']   = maxIterations
         taskSpec['runDir']          = runDir
         taskSpec['agentConfig']     = c['agentConfig']
         taskSpec['maxRuntimeSecs']  = c['maxRuntimeSecs']
         taskSpec['resource']        = c['resource']

         dispatchQueue~append(taskSpec)
      END /* wave plan */

      /* -- DRY RUN: print plan and release tickets, skip dispatch -- */
      IF dryRun THEN DO
         IF dispatchQueue~items > 0 THEN DO
            SAY '[dry-run] Wave' w 'would dispatch' dispatchQueue~items 'agent(s):'
            DO i = 1 TO dispatchQueue~items
               ts = dispatchQueue[i]
               SAY '[dry-run]   'ts['agentName'] '→ "'ts['ticketTitle']'"' -
                  '(runtime:' ts['agentRuntime']', gate:' ts['gateType']')'
               /* Release the claimed ticket back to open */
               mutex~ticketChange(ts['ticketId'], 'status=open')
            END
         END
         ITERATE  /* skip to next wave */
      END

      /* -- WAVE EXECUTE: parallel dispatch -- */
      asyncMessages = .Array~new
      IF dispatchQueue~items > 0 THEN DO
         SAY '[parallel] Wave' w':' dispatchQueue~items 'agent(s)'
         DO i = 1 TO dispatchQueue~items
            worker = .TaskWorker~new(dispatchQueue[i], mutex, tracer, runId)
            msg = worker~start('execute')
            asyncMessages~append(msg)
         END
      END

      /* -- WAVE COMMIT: serial results processing -- */
      DO i = 1 TO asyncMessages~items
         outcome = asyncMessages[i]~result
         taskSpec = dispatchQueue[i]

         agentName    = taskSpec['agentName']
         ticketId     = taskSpec['ticketId']
         ticketTitle  = taskSpec['ticketTitle']
         ticketType   = taskSpec['ticketType']
         goalChain    = taskSpec['goalChain']
         gateType     = taskSpec['gateType']
         agentWorkDir = taskSpec['agentWorkDir']
         failAction   = taskSpec['taskFailAction']
         ac           = taskSpec['agentConfig']
         taskMaxRetries = taskSpec['taskMaxRetries']

         completed    = outcome['completed']
         lastResult   = outcome['lastResult']
         attemptLog   = outcome['attemptLog']
         taskSafeName = outcome['taskSafeName']
         adapterUsed  = outcome['adapterUsed']
         inflight     = outcome['inflight']
         IF inflight = .nil THEN inflight = .false
         maxRuntimeSecs = taskSpec['maxRuntimeSecs']
         companySpent = companySpent + outcome['totalCost']

         /* R3: DISPATCHED & AWAITING — park in durable in-flight state.    */
         /* Do NOT run gates, do NOT close, KEEP the resource held; set a   */
         /* watchdog deadline. The reconcile phase will resolve it.         */
         IF inflight = .true THEN DO
            nowEpoch = .FossilHelper~epochNow()
            IF \DATATYPE(maxRuntimeSecs, 'W') THEN maxRuntimeSecs = 3600
            expectedBy = nowEpoch + maxRuntimeSecs
            CALL applyProvenance ticketId, lastResult['output']
            mutex~ticketChange(ticketId, 'status=in-flight expected_by='expectedBy)
            mutex~commitWithTag('[in-flight] task:'ticketTitle 'run:'runId, -
               'inflight:'taskSafeName)
            CALL logGov 'IN-FLIGHT', projCode, -
               agentName '→ "'ticketTitle'" (awaiting; expected_by='expectedBy')'
            SAY '['agentName'] In-flight; reconcile phase will confirm completion.'
            ITERATE
         END

         IF completed THEN DO
            CALL applyProvenance ticketId, lastResult['output']
            IF ticketType = 'epic' THEN DO
               sc = createStoriesFromOutput(lastResult['output'], projCode, goalChain)
               IF sc > 0 THEN SAY '['agentName'] Created' sc 'stories'
            END
            gatesPassed = runQualityGates(gateType, projCode, agentWorkDir, config)
            IF gatesPassed THEN DO
               mutex~ticketClose(ticketId)
               CALL resetGateFailures ticketId
               CALL logGov 'COMPLETED', projCode, agentName '→' ticketId
               CALL updateLearnings agentName, lastResult['output']
               CALL resetEscalation agentName
               completedAgents = completedAgents agentName
               totalCompleted = totalCompleted + 1
               CALL writeHandoff ticketTitle, ticketId, agentName, adapterUsed, -
                  'post-success:'taskSafeName, runId, projCode
            END
            ELSE DO
               /* Reopen for rework, but only so many times: every       */
               /* rework costs a full agent run and may file new fix     */
               /* tickets, so an unpassable gate must reach a human.     */
               gateFails = bumpGateFailures(ticketId)
               IF maxGateFailures > 0 & gateFails >= maxGateFailures THEN DO
                  ef = .EscalationWriter~write(ticketTitle, ticketId, -
                     agentName, projCode, gateFails, attemptLog, -
                     lastResult, taskSpec['prompt'], runId, -
                     'Quality gate "'gateType'" failed' gateFails 'times', -
                     'escalations')
                  mutex~ticketChange(ticketId, 'status=escalated')
                  CALL resetGateFailures ticketId
                  CALL logGov 'GATE ESCALATED', projCode, -
                     agentName '→ "'ticketTitle'" after' gateFails 'gate failures (' || ef || ')'
                  SAY '['agentName'] Gate failed' gateFails 'times — escalated to a human.'
                  mutex~commitAll('[escalated] task:'ticketTitle 'reason:gate run:'runId)
                  totalParked = totalParked + 1
               END
               ELSE DO
                  mutex~ticketChange(ticketId, 'status=open')
                  CALL logGov 'GATE FAILED', projCode, -
                     agentName '→ "'ticketTitle'" (' || gateFails || '/' || maxGateFailures || ')'
                  totalFailed = totalFailed + 1
               END
            END
         END
         ELSE DO
            /* Handle missing result first — worker crashed without output */
            IF lastResult = .nil THEN DO
               SAY '['agentName'] No result returned — worker may have crashed'
               CALL logGov 'WORKER CRASH', projCode, agentName '→ "'ticketTitle'" (nil result)'
               mutex~ticketChange(ticketId, 'status=open')
               totalFailed = totalFailed + 1
            END
            /* Fatal errors are always parked immediately */
            ELSE IF lastResult['error_class'] = 'fatal' THEN DO
               CALL parkTask ticketTitle, attemptLog~items, adapterUsed, -
                  lastResult, attemptLog, ac, agentName
               /* A parked ticket must leave in-progress, or the next   */
               /* run's startup sweep reopens and re-dispatches it.     */
               mutex~ticketChange(ticketId, 'status=parked')
               mutex~commitWithTag('[parked] task:'ticketTitle -
                  'reason:fatal run:'runId, 'parked:'taskSafeName)
               totalParked = totalParked + 1
            END
            /* Non-fatal failures: honour the agent's fail_action */
            ELSE DO
               SELECT
                  WHEN failAction = 'park' THEN DO
                     CALL parkTask ticketTitle, taskMaxRetries, adapterUsed, -
                        lastResult, attemptLog, ac, agentName
                     mutex~ticketChange(ticketId, 'status=parked')
                     mutex~commitWithTag('[parked] task:'ticketTitle -
                        'run:'runId, 'parked:'taskSafeName)
                     totalParked = totalParked + 1
                  END
                  WHEN failAction = 'escalate' THEN DO
                     ef = .EscalationWriter~write(ticketTitle, ticketId, -
                        agentName, projCode, taskMaxRetries, attemptLog, -
                        lastResult, taskSpec['prompt'], runId, -
                        'Retries exhausted', 'escalations')
                     mutex~ticketChange(ticketId, 'status=escalated')
                     CALL logGov 'ESCALATED', projCode, agentName '→' ef
                     mutex~commitAll('[escalated] task:'ticketTitle 'run:'runId)
                     totalParked = totalParked + 1
                  END
                  WHEN failAction = 'skip' THEN DO
                     CALL logGov 'SKIPPED', projCode, agentName '→ "'ticketTitle'"'
                     mutex~ticketChange(ticketId, 'status=skipped')
                     mutex~commitAll('[skipped] task:'ticketTitle 'run:'runId)
                     tracer~countTask('skipped')
                     totalFailed = totalFailed + 1
                  END
                  OTHERWISE DO
                     mutex~ticketChange(ticketId, 'status=open')
                     totalFailed = totalFailed + 1
                  END
               END
               CALL checkEscalation agentName, projCode, ticketTitle
            END
         END
      END /* wave commit */

   END /* wave loop */
END /* project loop */

/*--------------------------------------------------------------------*/
/* Run summary                                                         */
/*--------------------------------------------------------------------*/
SAY ''

IF totalDispatched = 0 THEN DO
   SAY '================================================================'
   SAY ' Run idle — no work to dispatch'
   SAY '================================================================'
   CALL logGov 'RUN IDLE', 'all', 'No open tickets matched any agent'
   ADDRESS SYSTEM 'rmdir' runDir '2>/dev/null'
   tracer~finish()
END
ELSE DO
   SAY '================================================================'
   SAY ' Run complete:' totalCompleted 'completed,' -
      totalFailed 'failed,' totalParked 'parked'
   SAY ' Dispatched:' totalDispatched 'tasks'
   SAY '================================================================'

   CALL logGov 'RUN END', 'all', -
      totalDispatched 'dispatched,' totalCompleted 'completed,' -
      totalFailed 'failed,' totalParked 'parked'

   /* Write run summary file */
   summary = 'RalphClip Run Summary' || '0a'x
   summary = summary || 'Version:    ' RALPHCLIP_VERSION || '0a'x
   summary = summary || 'Run:        ' runId || '0a'x
   summary = summary || 'Company:    ' companyName || '0a'x
   summary = summary || 'Dispatched: ' totalDispatched || '0a'x
   summary = summary || 'Completed:  ' totalCompleted || '0a'x
   summary = summary || 'Failed:     ' totalFailed || '0a'x
   summary = summary || 'Parked:     ' totalParked || '0a'x
   summary = summary || 'Spent:      $' FORMAT(companySpent,,4) || '0a'x
   CALL CHAROUT runDir'/summary.log', summary
   CALL STREAM runDir'/summary.log', 'C', 'CLOSE'

   /* Housekeeping: archive old artifacts */
   CALL cleanupOldFiles 'handoffs', 30
   CALL cleanupOldFiles 'parked_tasks', 30
   CALL cleanupOldFiles 'escalations', 30, '.done'

   /* Finalise trace and commit */
   tracer~finish()
END

EXIT 0


/*====================================================================*/
/* Helper routines                                                     */
/*====================================================================*/

/*--------------------------------------------------------------------*/
/* readFile — read entire file into a string                           */
/*--------------------------------------------------------------------*/
readFile: PROCEDURE
   PARSE ARG filePath
   IF \SysFileExists(filePath) THEN RETURN ''
   content = CHARIN(filePath, 1, CHARS(filePath))
   CALL STREAM filePath, 'C', 'CLOSE'
   RETURN content

/*--------------------------------------------------------------------*/
/* parkTask — write a parked task file using the ParkedWriter          */
/*--------------------------------------------------------------------*/
parkTask: PROCEDURE
   /* USE ARG, not PARSE ARG: PARSE stringifies object arguments (the
      result Directory would arrive as the text "a Directory"). The local
      is named taskResult because sup~next below drops the special
      variable RESULT. */
   USE ARG taskName, attempts, finalAdapter, taskResult, attemptLog, ac, agentName

   /* Build a TOML config summary string */
   taskConfig = '[task.'agentName']' || '0a'x
   taskConfig = taskConfig || 'runtime = "'taskResult['error_class']'"' || '0a'x
   /* Include key fields from agent config */
   sup = ac~supplier
   DO WHILE sup~available
      taskConfig = taskConfig || sup~index '= "'sup~item'"' || '0a'x
      sup~next
   END

   filePath = .ParkedWriter~write(taskName, attempts, finalAdapter, -
      taskResult['error_class'], taskResult['error_message'], -
      attemptLog, taskConfig, taskResult['output'], 'parked_tasks')

   SAY '['agentName'] Parked task written to:' filePath
   RETURN

/*--------------------------------------------------------------------*/
/* writeHandoff — create a handoff document after successful task      */
/*--------------------------------------------------------------------*/
writeHandoff: PROCEDURE
   PARSE ARG taskName, ticketId, agentName, adapterName, fossilRef, runId, projCode

   filePath = .HandoffWriter~write( -
      taskName, -           /* sourceTask */
      'next',  -            /* targetTask — placeholder */
      adapterName, -        /* adapter */
      fossilRef, -          /* fossil ref */
      runId, -              /* run ID */
      '', -                 /* outputFiles — agent doesn't declare these yet */
      0, -                  /* recordCount */
      '', -                 /* confidence */
      'Task "'taskName'" completed by' agentName, - /* summary */
      '', -                 /* schema */
      '', -                 /* validationRules */
      'park', -             /* onFailure */
      'handoffs', -         /* directory */
      ticketId)             /* sourceTicketId */

   CALL logGov 'HANDOFF', projCode, -
      'Handoff written:' taskName '→ next ('filePath')'

   handoffMsg = '[handoff] task:'taskName 'run:'runId
   gmutex = .environment~at('RALPHCLIP.MUTEX')
   IF gmutex \= .nil THEN
      gmutex~commitAll(handoffMsg)
   ELSE
      .FossilHelper~commitAll(handoffMsg)
   RETURN

/*--------------------------------------------------------------------*/
/* injectHandoffContext — inject handoffs from upstream dependencies   */
/*                                                                     */
/* Matches handoffs by source_ticket_id (primary) or source_task      */
/* title (legacy fallback for handoffs created before this change).   */
/*--------------------------------------------------------------------*/
injectHandoffContext: PROCEDURE
   PARSE ARG ticketId, deps, prompt

   /* No dependencies = no upstream handoffs to inject */
   IF deps = '' THEN RETURN prompt

   /* Build space-delimited list of dependency ticket IDs */
   depIds = ''
   remaining = deps
   DO WHILE remaining \= ''
      PARSE VAR remaining dep ',' remaining
      dep = STRIP(dep)
      IF dep = '' THEN ITERATE
      depIds = depIds dep
   END
   depIds = STRIP(depIds)

   IF depIds = '' THEN RETURN prompt

   /* Scan handoff files, match on source_ticket_id */
   ADDRESS SYSTEM 'ls handoffs/*.md 2>/dev/null' WITH OUTPUT STEM hfiles.
   IF hfiles.0 = 0 THEN RETURN prompt

   injected = 0

   DO h = 1 TO hfiles.0
      hfile = STRIP(hfiles.h)
      IF hfile = '' THEN ITERATE

      ho = .HandoffReader~parse(hfile)
      sourceTicketId = ho['source_ticket_id']

      /* Fall back to title matching if handoff predates this change */
      IF sourceTicketId = '' | sourceTicketId = 'N/A' THEN DO
         sourceTask = ho['source_task']
         /* Legacy path: resolve dep IDs to titles and match */
         matched = 0
         DO d = 1 TO WORDS(depIds)
            depTitle = .FossilHelper~ticketField(WORD(depIds, d), 'title')
            IF depTitle \= '' & POS(sourceTask, depTitle) > 0 THEN DO
               matched = 1
               LEAVE
            END
         END
         IF \matched THEN ITERATE
      END
      ELSE DO
         /* Primary path: match by ticket ID */
         IF WORDPOS(sourceTicketId, depIds) = 0 THEN ITERATE
      END

      /* Validate before injecting */
      valResult = .HandoffReader~validate(ho)

      IF valResult['ok'] THEN DO
         prompt = prompt || '0a'x
         prompt = prompt || '--- HANDOFF FROM: 'ho['source_task']' ---' || '0a'x
         prompt = prompt || 'Summary:' ho['summary'] || '0a'x
         IF ho['output_files'] \= '' & ho['output_files'] \= 'N/A' THEN
            prompt = prompt || 'Output files:' ho['output_files'] || '0a'x
         IF ho['confidence'] \= '' & ho['confidence'] \= 'N/A' THEN
            prompt = prompt || 'Confidence:' ho['confidence'] || '0a'x
         prompt = prompt || '--- END HANDOFF ---' || '0a'x
         injected = injected + 1
      END
      ELSE DO
         errors = valResult['errors']
         DO e = 1 TO errors~items
            SAY '[handoff] Validation warning ('ho['source_task']'):' errors[e]
         END
      END
   END

   IF injected > 0 THEN
      SAY '[handoff] Injected' injected 'upstream handoff(s) into prompt'
   RETURN prompt

/*--------------------------------------------------------------------*/
/* Governance helpers                                                  */
/*--------------------------------------------------------------------*/
logGov: PROCEDURE
   PARSE ARG event, project, details
   entry = DATE('S') TIME() '|' event '|' project '|' details
   gmutex = .environment~at('RALPHCLIP.MUTEX')
   IF gmutex \= .nil THEN
      gmutex~wikiAppend('GovernanceLog', entry)
   ELSE
      .FossilHelper~wikiAppend('GovernanceLog', entry)
   RETURN

requiresApproval: PROCEDURE
   PARSE ARG ticketType, approvalList
   RETURN (WORDPOS(ticketType, approvalList) > 0)

/*--------------------------------------------------------------------*/
/* matchesCron — check if current time matches a 5-field cron expr     */
/*--------------------------------------------------------------------*/
matchesCron: PROCEDURE
   PARSE ARG cronExpr
   curMinute = SUBSTR(TIME(), 1, 2) + 0
   curHour   = SUBSTR(TIME(), 4, 2) + 0
   curDay    = SUBSTR(DATE('S'), 7, 2) + 0
   curMonth  = SUBSTR(DATE('S'), 5, 2) + 0

   dayName = LEFT(DATE('W'), 3)
   SELECT
      WHEN dayName = 'Sun' THEN curDow = 0
      WHEN dayName = 'Mon' THEN curDow = 1
      WHEN dayName = 'Tue' THEN curDow = 2
      WHEN dayName = 'Wed' THEN curDow = 3
      WHEN dayName = 'Thu' THEN curDow = 4
      WHEN dayName = 'Fri' THEN curDow = 5
      WHEN dayName = 'Sat' THEN curDow = 6
      OTHERWISE curDow = 0
   END

   PARSE VAR cronExpr fMinute fHour fDom fMonth fDow .

   IF \cronFieldMatches(fMinute, curMinute) THEN RETURN 0
   IF \cronFieldMatches(fHour, curHour) THEN RETURN 0
   IF \cronFieldMatches(fDom, curDay) THEN RETURN 0
   IF \cronFieldMatches(fMonth, curMonth) THEN RETURN 0
   IF \cronFieldMatches(fDow, curDow) THEN RETURN 0

   RETURN 1

/*--------------------------------------------------------------------*/
/* cronFieldMatches — check if a value matches a single cron field     */
/*--------------------------------------------------------------------*/
cronFieldMatches: PROCEDURE
   PARSE ARG field, value

   /* Handle step-on-wildcard cron fields (slash-N): every Nth unit */
   IF LEFT(field, 2) = '*/' THEN DO
      step = SUBSTR(field, 3)
      IF DATATYPE(step, 'W') & step > 0 THEN
         RETURN (value // step = 0)
      RETURN 0
   END

   IF field = '*' THEN RETURN 1

   remaining = field
   DO WHILE remaining \= ''
      PARSE VAR remaining part ',' remaining
      part = STRIP(part)
      IF part = '' THEN ITERATE

      /* Handle step on range: 1-10/2 */
      IF POS('/', part) > 0 THEN DO
         PARSE VAR part rangePart '/' step
         IF \DATATYPE(step, 'W') | step <= 0 THEN step = 1
         IF POS('-', rangePart) > 0 THEN DO
            PARSE VAR rangePart rangeStart '-' rangeEnd
            IF DATATYPE(rangeStart, 'W') & DATATYPE(rangeEnd, 'W') THEN DO
               IF value >= rangeStart & value <= rangeEnd THEN
                  IF (value - rangeStart) // step = 0 THEN RETURN 1
            END
         END
      END
      ELSE IF POS('-', part) > 0 THEN DO
         PARSE VAR part rangeStart '-' rangeEnd
         IF DATATYPE(rangeStart, 'W') & DATATYPE(rangeEnd, 'W') THEN DO
            IF value >= rangeStart & value <= rangeEnd THEN RETURN 1
         END
      END
      ELSE DO
         IF DATATYPE(part, 'W') & value = part THEN RETURN 1
      END
   END

   RETURN 0

checkEscalation: PROCEDURE EXPOSE maxFailures notifyFile runDir
   PARSE ARG agentName, projCode, ticketTitle

   failFile = 'runs/.failures-'agentName
   consecutiveFails = 0

   IF SysFileExists(failFile) THEN DO
      prev = CHARIN(failFile, 1, CHARS(failFile))
      CALL STREAM failFile, 'C', 'CLOSE'
      prev = STRIP(prev)
      IF DATATYPE(prev, 'W') THEN consecutiveFails = prev
   END

   consecutiveFails = consecutiveFails + 1

   CALL SysFileDelete failFile
   CALL CHAROUT failFile, consecutiveFails
   CALL STREAM failFile, 'C', 'CLOSE'

   SAY '['agentName'] Consecutive failures:' consecutiveFails '/' maxFailures

   IF consecutiveFails >= maxFailures THEN DO
      SAY '['agentName'] *** ESCALATION: Agent suspended after' consecutiveFails 'failures ***'
      CALL logGov 'ESCALATION', projCode, -
         agentName 'suspended after' consecutiveFails 'consecutive failures. Last task: "'ticketTitle'"'

      entry = DATE('S') TIME() '|' agentName '|' projCode '|' -
         'Suspended after' consecutiveFails 'failures on "' || ticketTitle || '"' || '0a'x
      CALL CHAROUT notifyFile, entry, 1 + CHARS(notifyFile)
      CALL STREAM notifyFile, 'C', 'CLOSE'

      /* Escalate all open tickets for this agent, writing escalation docs */
      safeAgent = .FossilHelper~shellSafe(agentName)
      openTix. = .FossilHelper~ticketList( -
         'assignee="' || safeAgent || '" status=open', '%u|%t')
      emptyLog = .Array~new
      DO t = 1 TO openTix.0
         line = STRIP(openTix.t)
         IF line = '' THEN ITERATE
         PARSE VAR line tid '|' tTitle
         tid = STRIP(tid)
         tTitle = STRIP(tTitle)

         gmutex = .environment~at('RALPHCLIP.MUTEX')
         IF gmutex \= .nil THEN
            gmutex~ticketChange(tid, 'status=escalated')
         ELSE
            .FossilHelper~ticketChange(tid, 'status=escalated')

         /* Write an escalation document for each ticket */
         escalFile = .EscalationWriter~write( -
            tTitle, tid, agentName, projCode, -
            consecutiveFails, emptyLog, .nil, -
            '', '', -
            'Agent' agentName 'suspended after' consecutiveFails -
               'consecutive failures', -
            'escalations')
         SAY '[escalation] Wrote:' escalFile
      END
      SAY '['agentName'] All open tickets moved to escalated status.'

      gmutex = .environment~at('RALPHCLIP.MUTEX')
      IF gmutex \= .nil THEN
         gmutex~commitAll('[escalation] agent:'agentName 'suspended after' consecutiveFails 'failures')
      ELSE
         .FossilHelper~commitAll( -
            '[escalation] agent:'agentName 'suspended after' consecutiveFails 'failures')
   END
   RETURN

/*--------------------------------------------------------------------*/
/* bumpGateFailures / resetGateFailures — per-ticket count of quality  */
/* gate failures, kept beside the per-agent failure counters.          */
/*--------------------------------------------------------------------*/
bumpGateFailures: PROCEDURE
   PARSE ARG ticketId
   f = 'runs/.gatefails-' || .FossilHelper~shellSafeStrict(ticketId)
   n = 0
   IF SysFileExists(f) THEN DO
      prev = STRIP(CHARIN(f, 1, CHARS(f)))
      CALL STREAM f, 'C', 'CLOSE'
      IF DATATYPE(prev, 'W') THEN n = prev
   END
   n = n + 1
   CALL SysFileDelete f
   CALL CHAROUT f, n
   CALL STREAM f, 'C', 'CLOSE'
   RETURN n

resetGateFailures: PROCEDURE
   PARSE ARG ticketId
   f = 'runs/.gatefails-' || .FossilHelper~shellSafeStrict(ticketId)
   IF SysFileExists(f) THEN CALL SysFileDelete f
   RETURN

/*--------------------------------------------------------------------*/
/* resetEscalation — clear failure counter when an agent succeeds      */
/*--------------------------------------------------------------------*/
resetEscalation: PROCEDURE
   PARSE ARG agentName
   failFile = 'runs/.failures-'agentName
   IF SysFileExists(failFile) THEN CALL SysFileDelete failFile
   RETURN

/*--------------------------------------------------------------------*/
/* applyProvenance — stamp provenance fields emitted by an actuator    */
/* (R5). Scans output for lines:  RALPHCLIP_PROVENANCE: key=value      */
/* Whitelisted keys: part_revision, profile, printer_id, outcome.      */
/* Values must be single tokens (no spaces).                           */
/*--------------------------------------------------------------------*/
applyProvenance: PROCEDURE
   PARSE ARG ticketId, output
   IF output = '' THEN RETURN
   allowed = 'part_revision profile printer_id outcome'
   fields = ''
   remaining = output
   DO WHILE remaining \= ''
      PARSE VAR remaining line '0a'x remaining
      p = POS('RALPHCLIP_PROVENANCE:', line)
      IF p = 0 THEN ITERATE
      kv = STRIP(SUBSTR(line, p + LENGTH('RALPHCLIP_PROVENANCE:')))
      PARSE VAR kv key '=' val
      key = STRIP(key); val = STRIP(val)
      IF key = '' | val = '' THEN ITERATE
      IF WORDPOS(key, allowed) = 0 THEN ITERATE
      fields = fields key'="'val'"'
   END
   fields = STRIP(fields)
   IF fields = '' THEN RETURN
   gmutex = .environment~at('RALPHCLIP.MUTEX')
   IF gmutex \= .nil THEN
      gmutex~ticketChange(ticketId, fields)
   ELSE
      .FossilHelper~ticketChange(ticketId, fields)
   RETURN

/*--------------------------------------------------------------------*/
/* runStartupSweep — recover orphaned in-progress tickets (R4)         */
/* Any in-progress ticket at startup is an orphan from a dead run.      */
/* Route SAFELY using the actuation ledger: if the irreversible step    */
/* already fired, move to in-flight (reconcile confirms, never re-run); */
/* otherwise reopen for a fresh attempt.                                */
/*--------------------------------------------------------------------*/
runStartupSweep: PROCEDURE
   NUMERIC DIGITS 18   /* epoch arithmetic */
   rows. = .FossilHelper~ticketsInStatus('in-progress', '%u|%t|%x(assignee)|%x(project)')
   IF rows.0 = 0 THEN RETURN
   gmutex = .environment~at('RALPHCLIP.MUTEX')
   recovered = 0
   DO i = 1 TO rows.0
      line = STRIP(rows.i)
      IF line = '' THEN ITERATE
      PARSE VAR line tid '|' ttitle '|' tassignee '|' tproj
      tid = STRIP(tid); ttitle = STRIP(ttitle); tproj = STRIP(tproj)
      IF tid = '' THEN ITERATE

      IF .ActuationLedger~isActuated(tid':dispatch') THEN DO
         nowEpoch = .FossilHelper~epochNow()
         expectedBy = nowEpoch + 3600
         IF gmutex \= .nil THEN
            gmutex~ticketChange(tid, 'status=in-flight expected_by='expectedBy)
         ELSE
            .FossilHelper~ticketChange(tid, 'status=in-flight expected_by='expectedBy)
         SAY '[sweep] Orphan "'ttitle'" had actuated — moved to in-flight for reconcile.'
      END
      ELSE DO
         IF gmutex \= .nil THEN
            gmutex~ticketChange(tid, 'status=open')
         ELSE
            .FossilHelper~ticketChange(tid, 'status=open')
         SAY '[sweep] Orphan "'ttitle'" had not actuated — reopened.'
      END
      CALL logGov 'STARTUP SWEEP', tproj, 'Recovered orphaned ticket' tid '("'ttitle'")'
      recovered = recovered + 1
   END
   IF recovered > 0 THEN DO
      SAY '[sweep] Recovered' recovered 'orphaned in-progress ticket(s).'
      IF gmutex \= .nil THEN
         gmutex~commitAll('[sweep] recovered' recovered 'orphaned tickets')
      ELSE
         .FossilHelper~commitAll('[sweep] recovered' recovered 'orphaned tickets')
   END
   RETURN

/*--------------------------------------------------------------------*/
/* runReconcilePhase — advance in-flight tickets against external      */
/* reality (R3; fixes D, E and failure modes a & b).                   */
/*                                                                     */
/* For each in-flight ticket, run the dispatching agent's              */
/* reconcile_script (cwd = agent working_dir, RALPHCLIP_TICKET_ID set).*/
/* The script prints exactly one verdict line:                         */
/*   RECONCILE: DONE     -> close (outcome=success), release resource   */
/*   RECONCILE: FAILED   -> close (outcome=failure), release resource   */
/*   RECONCILE: PENDING  -> still running                               */
/* Anything else / error / no output is treated as PENDING.            */
/* PENDING past expected_by -> watchdog escalation (resource stays      */
/* held: we never dispatch onto a printer we've lost contact with).    */
/*--------------------------------------------------------------------*/
runReconcilePhase: PROCEDURE
   NUMERIC DIGITS 18   /* epoch comparison against expected_by */
   PARSE ARG runId, notifyFile

   fmt = '%u|%t|%x(assignee)|%x(project)|%x(expected_by)|%x(gate_type)'
   rows. = .FossilHelper~ticketsInStatus('in-flight', fmt)
   IF rows.0 = 0 THEN RETURN

   SAY ''
   SAY '--- Reconcile phase:' rows.0 'in-flight ticket(s) ---'
   gmutex = .environment~at('RALPHCLIP.MUTEX')
   nowEpoch = .FossilHelper~epochNow()

   DO i = 1 TO rows.0
      line = STRIP(rows.i)
      IF line = '' THEN ITERATE
      PARSE VAR line tid '|' ttitle '|' tassignee '|' tproj '|' texpect '|' tgate
      tid = STRIP(tid); ttitle = STRIP(ttitle); tassignee = STRIP(tassignee)
      tproj = STRIP(tproj); texpect = STRIP(texpect)
      IF tid = '' THEN ITERATE

      agentToml = 'agents/'tassignee'.toml'
      IF \SysFileExists(agentToml) THEN DO
         SAY '[reconcile] No agent config for "'tassignee'" — leaving in-flight.'
         ITERATE
      END
      ac = .TomlParser~parse(agentToml)
      reconcileScript = .TomlParser~get(ac, 'reconcile_script', '')
      workDir = .TomlParser~get(ac, 'working_dir', '.')
      IF LEFT(workDir, 1) = '~' THEN
         workDir = VALUE('HOME',, 'ENVIRONMENT') || SUBSTR(workDir, 2)

      verdict = 'PENDING'
      provenanceOut = ''
      IF reconcileScript = '' THEN
         SAY '[reconcile] Agent "'tassignee'" has no reconcile_script — PENDING.'
      ELSE IF \SysFileExists(reconcileScript) THEN
         SAY '[reconcile] reconcile_script not found ('reconcileScript') — PENDING.'
      ELSE DO
         CALL VALUE 'RALPHCLIP_TICKET_ID', tid, 'ENVIRONMENT'
         rs = reconcileScript
         IF LEFT(rs, 1) \= '/' THEN rs = DIRECTORY() || '/' || rs
         cmd = 'cd "'workDir'" && timeout 60 bash "'rs'" 2>&1'
         ADDRESS SYSTEM cmd WITH OUTPUT STEM rec.
         DO k = 1 TO rec.0
            provenanceOut = provenanceOut || rec.k || '0a'x
            l = rec.k
            IF POS('RECONCILE: DONE', l) > 0 THEN verdict = 'DONE'
            ELSE IF POS('RECONCILE: FAILED', l) > 0 THEN verdict = 'FAILED'
            ELSE IF POS('RECONCILE: PENDING', l) > 0 THEN verdict = 'PENDING'
         END
      END

      SELECT
         WHEN verdict = 'DONE' THEN DO
            CALL applyProvenance tid, provenanceOut
            IF gmutex \= .nil THEN DO
               gmutex~ticketChange(tid, 'outcome=success')
               gmutex~ticketClose(tid)
            END
            ELSE DO
               .FossilHelper~ticketChange(tid, 'outcome=success')
               .FossilHelper~ticketClose(tid)
            END
            CALL logGov 'RECONCILED', tproj, tassignee '→ "'ttitle'" outcome=success'
            CALL writeHandoff ttitle, tid, tassignee, 'reconcile', -
               'post-success:reconcile', runId, tproj
            SAY '[reconcile] "'ttitle'" DONE — closed (resource released).'
         END
         WHEN verdict = 'FAILED' THEN DO
            CALL applyProvenance tid, provenanceOut
            IF gmutex \= .nil THEN DO
               gmutex~ticketChange(tid, 'outcome=failure')
               gmutex~ticketClose(tid)
            END
            ELSE DO
               .FossilHelper~ticketChange(tid, 'outcome=failure')
               .FossilHelper~ticketClose(tid)
            END
            CALL logGov 'RECONCILED', tproj, tassignee '→ "'ttitle'" outcome=failure'
            CALL writeHandoff ttitle, tid, tassignee, 'reconcile', -
               'post-failure:reconcile', runId, tproj
            SAY '[reconcile] "'ttitle'" FAILED — closed (resource released); notify will report failure.'
         END
         OTHERWISE DO
            IF DATATYPE(texpect, 'W') & texpect > 0 & nowEpoch > texpect THEN DO
               emptyLog = .Array~new
               ef = .EscalationWriter~write(ttitle, tid, tassignee, tproj, -
                  0, emptyLog, .nil, '', '', -
                  'Watchdog: in-flight past expected_by ('texpect'); no completion observed', -
                  'escalations')
               IF gmutex \= .nil THEN
                  gmutex~ticketChange(tid, 'status=escalated')
               ELSE
                  .FossilHelper~ticketChange(tid, 'status=escalated')
               CALL logGov 'WATCHDOG ESCALATION', tproj, -
                  tassignee '→ "'ttitle'" exceeded expected_by; escalated'
               entry = DATE('S') TIME() '|' tassignee '|' tproj '|' -
                  'Watchdog escalation: "' || ttitle || '" past expected_by' || '0a'x
               CALL CHAROUT notifyFile, entry, 1 + CHARS(notifyFile)
               CALL STREAM notifyFile, 'C', 'CLOSE'
               SAY '[reconcile] "'ttitle'" exceeded watchdog deadline — ESCALATED (resource held for human).'
            END
            ELSE
               SAY '[reconcile] "'ttitle'" still PENDING — leaving in-flight.'
         END
      END
   END

   IF gmutex \= .nil THEN
      gmutex~commitAll('[reconcile] run:'runId)
   ELSE
      .FossilHelper~commitAll('[reconcile] run:'runId)
   SAY '--- Reconcile phase complete ---'
   SAY ''
   RETURN

/*--------------------------------------------------------------------*/
/* Quality gates                                                       */
/*--------------------------------------------------------------------*/
runQualityGates: PROCEDURE
   USE ARG gateType, projCode, workingDir, config   /* config is an object */

   IF gateType = '' THEN RETURN 1

   gatePipelineKey = 'governance.gates.'gateType'.pipeline'
   pipeline = .TomlParser~get(config, gatePipelineKey, '')
   IF pipeline = '' THEN RETURN 1

   SAY '[gates] Running' gateType 'quality gates:' pipeline

   DO g = 1 TO WORDS(pipeline)
      gateName = WORD(pipeline, g)

      IF gateName = 'human-approval' THEN DO
         SAY '[gates] Human approval required — parking.'
         RETURN 0
      END

      gateToml = 'agents/'gateName'.toml'
      IF \SysFileExists(gateToml) THEN DO
         SAY '[gates] Warning: gate agent' gateName 'not found. Skipping.'
         ITERATE
      END

      gateConfig = .TomlParser~parse(gateToml)
      gateRuntime = .TomlParser~get(gateConfig, 'runtime', 'script')
      gateScript  = .TomlParser~get(gateConfig, 'script', '')

      gateAdapter = .AgentAdapter~new(gateRuntime, '', workingDir)
      gateAdapter~scriptPath = gateScript
      /* If the gate uses an LLM runtime it dispatches sandboxed: the    */
      /* gate name resolves its scoped key file, falling back to the     */
      /* provider env var if no <gateName>.env exists.                   */
      gateAdapter~agentName = gateName

      SAY '[gates] Running:' gateName
      gateResult = gateAdapter~run('')

      IF \gateResult['complete'] THEN DO
         SAY '[gates]' gateName 'FAILED'
         CALL createTicketsFromOutput gateResult['output'], projCode
         RETURN 0
      END
      SAY '[gates]' gateName 'passed'
   END

   SAY '[gates] All gates passed.'
   RETURN 1

/*--------------------------------------------------------------------*/
/* createStoriesFromOutput — parse ## Story: blocks from CTO output    */
/*--------------------------------------------------------------------*/
createStoriesFromOutput: PROCEDURE
   PARSE ARG output, projCode, parentGoalChain
   remaining = output
   created = 0

   /* One stem per attribute. A compound tail such as storyMap.n.title  */
   /* is NOT a field name in Rexx: the tail is the VALUE of the variable */
   /* 'title', so every lookup used whichever title was parsed last and  */
   /* story: dependencies never resolved.                                */
   storyMap. = ''; storyMap.0 = 0
   storyTitle. = ''; storyId. = ''
   symbolicDeps. = ''; symbolicDeps.0 = 0
   depTicket. = ''; depRaw. = ''

   DO WHILE remaining \= ''
      storyPos = POS('## Story:', remaining)
      IF storyPos = 0 THEN LEAVE
      remaining = SUBSTR(remaining, storyPos)

      nextBlock = POS('## ', remaining, 4)
      IF nextBlock > 0 THEN DO
         storyBlock = LEFT(remaining, nextBlock - 1)
         remaining = SUBSTR(remaining, nextBlock)
      END
      ELSE DO
         storyBlock = remaining
         remaining = ''
      END

      PARSE VAR storyBlock '## Story:' title '0a'x .
      title = STRIP(title)
      IF title = '' THEN ITERATE

      assignee   = extractField(storyBlock, 'assignee')
      goalChain  = extractField(storyBlock, 'goal_chain')
      acceptance = extractField(storyBlock, 'acceptance')
      gateType   = extractField(storyBlock, 'gate_type')
      depends    = extractField(storyBlock, 'depends')
      points     = extractField(storyBlock, 'points')

      IF assignee = '' THEN assignee = 'cto'

      IF goalChain = '' & parentGoalChain \= '' THEN
         goalChain = parentGoalChain
      ELSE IF parentGoalChain \= '' & LEFT(goalChain, 1) \= 'G' THEN
         goalChain = parentGoalChain '>' goalChain

      IF gateType = '' THEN gateType = 'code'

      fields = 'type=story' -
               'assignee='assignee -
               'project='projCode -
               'status=open' -
               'gate_type='gateType
      IF goalChain \= '' THEN
         fields = fields 'goal_chain="'goalChain'"'
      IF acceptance \= '' THEN
         fields = fields 'acceptance="'acceptance'"'

      gmutex = .environment~at('RALPHCLIP.MUTEX')
      IF gmutex \= .nil THEN
         gmutex~ticketAdd(title, fields)
      ELSE
         .FossilHelper~ticketAdd(title, fields)
      SAY '[stories] Created:' title '→' assignee
      created = created + 1

      newTicketId = getLatestTicketId(title, projCode)

      n = storyMap.0 + 1; storyMap.0 = n
      storyTitle.n = title
      storyId.n = newTicketId

      IF depends \= '' & newTicketId = '' THEN
         SAY '[stories] WARNING: cannot find new ticket for "' || title || -
            '" — dependencies not recorded'
      ELSE IF depends \= '' THEN DO
         sn = symbolicDeps.0 + 1; symbolicDeps.0 = sn
         depTicket.sn = newTicketId
         depRaw.sn = depends
      END
   END

   /* Second pass: resolve symbolic dependencies */
   DO d = 1 TO symbolicDeps.0
      ticketId = depTicket.d
      rawDeps = depRaw.d
      resolvedDeps = ''

      remaining = rawDeps
      DO WHILE remaining \= ''
         PARSE VAR remaining oneDep ',' remaining
         oneDep = STRIP(oneDep)
         IF oneDep = '' THEN ITERATE

         IF LEFT(oneDep, 6) = 'story:' THEN DO
            depTitle = STRIP(SUBSTR(oneDep, 7))
            resolved = 0
            DO s = 1 TO storyMap.0
               IF TRANSLATE(storyTitle.s) = TRANSLATE(depTitle) THEN DO
                  IF resolvedDeps \= '' THEN resolvedDeps = resolvedDeps','
                  resolvedDeps = resolvedDeps || storyId.s
                  resolved = 1
                  LEAVE
               END
            END
            IF \resolved THEN
               SAY '[stories] WARNING: Cannot resolve dependency "' || depTitle || '"'
         END
         ELSE DO
            IF resolvedDeps \= '' THEN resolvedDeps = resolvedDeps','
            resolvedDeps = resolvedDeps || oneDep
         END
      END

      IF resolvedDeps \= '' THEN DO
         gmutex = .environment~at('RALPHCLIP.MUTEX')
         IF gmutex \= .nil THEN
            gmutex~ticketChange(ticketId, 'depends="'resolvedDeps'"')
         ELSE
            .FossilHelper~ticketChange(ticketId, 'depends="'resolvedDeps'"')
         SAY '[stories] Resolved dependencies for ticket' ticketId
      END
   END

   RETURN created

/*--------------------------------------------------------------------*/
/* getLatestTicketId — find the most recently created ticket by title   */
/*--------------------------------------------------------------------*/
getLatestTicketId: PROCEDURE
   PARSE ARG title, projCode
   /* The title comes from agent output: it must never be interpolated  */
   /* into a shell command. FossilHelper sanitises it and queries the   */
   /* ticket table directly (stock Fossil has no "ticket list" filter). */
   RETURN .FossilHelper~latestTicketId(title, projCode)

/*--------------------------------------------------------------------*/
/* extractField — pull "- key: value" from a markdown block            */
/*--------------------------------------------------------------------*/
extractField: PROCEDURE
   PARSE ARG block, key
   marker = '- 'key':'
   pos = POS(marker, block)
   IF pos = 0 THEN RETURN ''
   chunk = SUBSTR(block, pos + LENGTH(marker))
   PARSE VAR chunk value '0a'x .
   RETURN STRIP(value)

/*--------------------------------------------------------------------*/
/* createTicketsFromOutput — parse Markdown issue blocks into tickets   */
/*--------------------------------------------------------------------*/
createTicketsFromOutput: PROCEDURE
   PARSE ARG output, projCode
   remaining = output

   DO WHILE remaining \= ''
      issuePos = POS('## Issue:', remaining)
      IF issuePos = 0 THEN LEAVE
      remaining = SUBSTR(remaining, issuePos)

      PARSE VAR remaining '## Issue:' title '0a'x rest
      title = STRIP(title)

      assignee = ''; severity = ''
      PARSE VAR rest . '- assignee:' assignee '0a'x .
      PARSE VAR rest . '- severity:' severity '0a'x .
      assignee = STRIP(assignee)
      severity = STRIP(severity)

      IF title \= '' & assignee \= '' THEN DO
         fields = 'assignee='assignee 'project='projCode 'status=open type=fix'
         gmutex = .environment~at('RALPHCLIP.MUTEX')
         IF gmutex \= .nil THEN
            gmutex~ticketAdd(title, fields)
         ELSE
            .FossilHelper~ticketAdd(title, fields)
         SAY '[tickets] Created fix ticket:' title '→' assignee
      END

      nextPos = POS('## Issue:', rest)
      IF nextPos > 0 THEN remaining = SUBSTR(rest, nextPos)
      ELSE remaining = ''
   END
   RETURN

/*--------------------------------------------------------------------*/
/* updateLearnings — extract key points and append to agent wiki       */
/*--------------------------------------------------------------------*/
updateLearnings: PROCEDURE
   PARSE ARG agentName, output
   entry = DATE('S') '- Completed a task successfully.'
   gmutex = .environment~at('RALPHCLIP.MUTEX')
   IF gmutex \= .nil THEN
      gmutex~wikiAppend('AgentLearnings/'agentName, entry)
   ELSE
      .FossilHelper~wikiAppend('AgentLearnings/'agentName, entry)
   RETURN

/*--------------------------------------------------------------------*/
/* cleanupOldFiles — remove files older than N days from a directory   */
/* Prevents unbounded growth of handoffs/, parked_tasks/, escalations/ */
/* If suffix is specified (e.g. '.done'), only removes matching files. */
/*--------------------------------------------------------------------*/
cleanupOldFiles: PROCEDURE
   PARSE ARG dir, maxDays, suffix
   IF \DATATYPE(maxDays, 'W') THEN maxDays = 30
   IF suffix = '' THEN suffix = '.md'

   /* Use find -mtime to locate old files */
   cmd = 'find' dir '-maxdepth 1 -name "*' || suffix || '" -mtime +' || maxDays '-type f 2>/dev/null'
   ADDRESS SYSTEM cmd WITH OUTPUT STEM oldFiles.

   IF oldFiles.0 = 0 THEN RETURN

   removed = 0
   DO i = 1 TO oldFiles.0
      f = STRIP(oldFiles.i)
      IF f = '' THEN ITERATE
      CALL SysFileDelete f
      removed = removed + 1
   END

   IF removed > 0 THEN
      SAY '[cleanup] Removed' removed 'file(s) older than' maxDays 'days from' dir
   RETURN

/*--------------------------------------------------------------------*/
/* preflightSandboxed — check one sandboxed LLM agent's prerequisites: */
/* podman present, runtime image built, and a key reachable (scoped    */
/* per-agent secret file, else the provider env var fallback).         */
/* Returns 0 (ok) or 1 (failed). Mirrors the fail-closed checks in     */
/* sandbox/sandbox-run.sh so problems surface before dispatch.         */
/*--------------------------------------------------------------------*/
preflightSandboxed: PROCEDURE
   PARSE ARG aName, rt, keyVar, imgOverride, profile
   image = imgOverride
   IF image = '' THEN image = 'ralphclip-agent:' || rt

   ADDRESS SYSTEM 'command -v podman >/dev/null 2>&1'
   IF RC \= 0 THEN DO
      SAY '[preflight] FAIL:' aName '— podman not found (LLM runtimes dispatch sandboxed)'
      RETURN 1
   END

   ADDRESS SYSTEM 'podman image exists "' || image || '" 2>/dev/null'
   IF RC \= 0 THEN DO
      SAY '[preflight] FAIL:' aName '— sandbox image' image 'not built (run sandbox/setup-sandbox.sh)'
      RETURN 1
   END

   /* The egress proxy for the agent's profile must be RUNNING (a       */
   /* stopped container still "exists", e.g. after a reboot). Profile   */
   /* defaults mirror AgentAdapter~defaultProfile.                      */
   IF profile = '' THEN SELECT
      WHEN rt = 'gemini' THEN profile = 'research'
      WHEN rt = 'trinity' | rt = 'grok-api' | rt = 'fugu' THEN profile = 'strict'
      OTHERWISE profile = 'standard'
   END
   IF WORDPOS(profile, 'standard strict research') > 0 THEN DO
      IF \containerRunning('egress-proxy-' || profile) THEN DO
         SAY '[preflight] FAIL:' aName '— egress proxy egress-proxy-' || profile -
            'not running (run sandbox/setup-sandbox.sh)'
         RETURN 1
      END
   END

   secretsDir = VALUE('RALPHCLIP_SECRETS',, 'ENVIRONMENT')
   IF secretsDir = '' THEN
      secretsDir = VALUE('HOME',, 'ENVIRONMENT') || '/.ralphclip/secrets'
   secretFile = secretsDir'/'aName'.env'

   IF SysFileExists(secretFile) THEN DO
      SAY '[preflight] OK:' aName '—' image 'built; scoped key file present'
      RETURN 0
   END
   IF VALUE(keyVar,, 'ENVIRONMENT') \= '' THEN DO
      SAY '[preflight] OK:' aName '—' image 'built;' keyVar 'set (no scoped key file)'
      RETURN 0
   END
   SAY '[preflight] FAIL:' aName '— no key:' secretFile 'missing and' keyVar 'not set'
   RETURN 1

/*--------------------------------------------------------------------*/
/* containerRunning — is a podman container actually running? ("exists" */
/* is also true for a stopped one.)                                    */
/*--------------------------------------------------------------------*/
containerRunning: PROCEDURE
   PARSE ARG cname
   cname = .FossilHelper~shellSafeStrict(cname)
   ADDRESS SYSTEM "podman container inspect -f '{{.State.Running}}' " || -
      '"' || cname || '" 2>/dev/null' WITH OUTPUT STEM st.
   IF st.0 = 0 THEN RETURN 0
   RETURN (STRIP(st.1) = 'true')

/*--------------------------------------------------------------------*/
/* Cleanup — handle Ctrl-C gracefully                                  */
/*--------------------------------------------------------------------*/
cleanup:
   SAY ''
   SAY 'Interrupted. Committing partial state...'
   CALL logGov 'INTERRUPTED', 'all', 'Ctrl-C received'
   .FossilHelper~commitAll('interrupted run' DATE('S'))
   EXIT 1

/*--------------------------------------------------------------------*/
/* SIGNAL ON ERROR / SYNTAX handlers                                   */
/*--------------------------------------------------------------------*/
errorHandler:
   CALL safetyHandler 'ERROR', SIGL, CONDITION('O')
   EXIT 2

syntaxHandler:
   CALL safetyHandler 'SYNTAX', SIGL, CONDITION('O')
   EXIT 3
