#!/usr/bin/env rexx
/*--------------------------------------------------------------------*/
/* adapters.rex — CLI adapter layer for RalphClip                      */
/*                                                                     */
/* Normalises invocation and output parsing across all supported        */
/* runtimes: Claude Code, Mistral Vibe, Gemini CLI, Trinity,          */
/* Grok Build (grok), Grok HTTP API (grok-api), Sakana Fugu (fugu),   */
/* shell scripts, ooRexx scripts, and MCP bridge (stub).              */
/*                                                                     */
/* SANDBOXING: all LLM runtimes dispatch through sandbox/sandbox-     */
/* run.sh (rootless Podman, per-dispatch container, egress proxy).    */
/* The launcher owns the real per-profile timeout; withTimeout is     */
/* kept as an outer 1800s backstop against a hung podman client.      */
/* Non-LLM runtimes (script/bash/rexx/oorexx) are deterministic and   */
/* run un-sandboxed on the host by design.                            */
/*                                                                     */
/* Every adapter returns a standardised res Directory:              */
/*   res['ok']            — .true / .false                         */
/*   res['error_class']   — "transient"|"semantic"|"fatal"|.nil    */
/*   res['error_message'] — human-readable error string            */
/*   res['output']        — text output from the agent             */
/*   res['duration_ms']   — wall-clock execution time (integer)    */
/*   res['token_in']      — input token count (0 for non-AI)       */
/*   res['token_out']     — output token count (0 for non-AI)      */
/*   res['complete']      — 1 if <promise>COMPLETE</promise> found */
/*   res['cost']          — estimated cost in USD (legacy compat)  */
/*                                                                     */
/* Error classification:                                               */
/*   transient — timeout, rate limit, temporary API error → retry     */
/*   semantic  — malformed output, schema violation → retry + context */
/*   fatal     — auth failure, missing tool, unsupported → park now   */
/*--------------------------------------------------------------------*/

/* Register globally so lib/worker.rex can resolve these classes        */
.environment~put(.AgentAdapter, 'AGENTADAPTER')
.environment~put(.BackoffHelper, 'BACKOFFHELPER')

::CLASS AgentAdapter PUBLIC

::ATTRIBUTE runtime   GET
::ATTRIBUTE model     GET
::ATTRIBUTE workingDir GET
::ATTRIBUTE scriptPath GET
::ATTRIBUTE ticketId  GET
::ATTRIBUTE skipPermissions GET
::ATTRIBUTE agentName GET
::ATTRIBUTE sandboxProfile GET
::ATTRIBUTE sandboxImage GET
::ATTRIBUTE secretName GET

/*--------------------------------------------------------------------*/
/* init — construct an adapter for a specific agent                    */
/*--------------------------------------------------------------------*/
::METHOD init
   EXPOSE runtime model workingDir scriptPath ticketId skipPermissions -
          agentName sandboxProfile sandboxImage knobs errFile secretName -
          costSource
   USE ARG runtime, model, workingDir
   costSource = ''
   secretName = ''
   knobs = .Directory~new
   errFile = ''
   /* Sanitise paths to prevent injection inside double-quoted shell args */
   workingDir = .FossilHelper~shellSafe(workingDir)
   model = .FossilHelper~shellSafe(model)
   scriptPath = ''
   ticketId = ''
   skipPermissions = 0
   agentName = ''
   sandboxProfile = ''
   sandboxImage = ''

::METHOD 'scriptPath='
   EXPOSE scriptPath
   USE ARG scriptPath
   scriptPath = .FossilHelper~shellSafe(scriptPath)

::METHOD 'ticketId='
   EXPOSE ticketId
   USE ARG ticketId

::METHOD 'skipPermissions='
   EXPOSE skipPermissions
   USE ARG skipPermissions

::METHOD 'agentName='
   EXPOSE agentName
   USE ARG agentName
   agentName = .FossilHelper~shellSafe(agentName)

::METHOD 'sandboxProfile='
   EXPOSE sandboxProfile
   USE ARG sandboxProfile
   sandboxProfile = .FossilHelper~shellSafe(sandboxProfile)

/* secretName — scoped key file (without .env) to use instead of the   */
/* agent's own; set by the worker for a fallback runtime.              */
::METHOD 'secretName='
   EXPOSE secretName
   USE ARG secretName
   secretName = .FossilHelper~shellSafeStrict(secretName)

::METHOD 'sandboxImage='
   EXPOSE sandboxImage
   USE ARG sandboxImage
   sandboxImage = .FossilHelper~shellSafe(sandboxImage)

/*--------------------------------------------------------------------*/
/* run — dispatch to the correct runtime, return normalised res     */
/*--------------------------------------------------------------------*/
::METHOD run
   EXPOSE runtime
   USE ARG prompt

   /* Start timing */
   CALL TIME 'R'

   SELECT
      WHEN runtime = 'claude'       THEN res = self~runClaude(prompt)
      WHEN runtime = 'claude-code'  THEN res = self~runClaude(prompt)
      WHEN runtime = 'mistral'      THEN res = self~runMistral(prompt)
      WHEN runtime = 'mistral-vibe' THEN res = self~runMistral(prompt)
      WHEN runtime = 'gemini'       THEN res = self~runGemini(prompt)
      WHEN runtime = 'gemini-cli'   THEN res = self~runGemini(prompt)
      WHEN runtime = 'trinity'      THEN res = self~runTrinity(prompt)
      WHEN runtime = 'grok'         THEN res = self~runGrok(prompt)
      WHEN runtime = 'grok-build'   THEN res = self~runGrok(prompt)
      WHEN runtime = 'grok-api'     THEN res = self~runGrokApi(prompt)
      WHEN runtime = 'fugu'         THEN res = self~runFugu(prompt)
      WHEN runtime = 'sakana'       THEN res = self~runFugu(prompt)
      WHEN runtime = 'zerostack'       THEN res = self~runZerostack(prompt, 0)
      WHEN runtime = 'zerostack-local' THEN res = self~runZerostack(prompt, 1)
      WHEN runtime = 'script'       THEN res = self~runScript(prompt)
      WHEN runtime = 'bash'         THEN res = self~runScript(prompt)
      WHEN runtime = 'rexx'         THEN res = self~runRexx(prompt)
      WHEN runtime = 'oorexx'       THEN res = self~runRexx(prompt)
      WHEN runtime = 'mcp-bridge'   THEN res = self~runMcpBridge(prompt)
      OTHERWISE DO
         res = self~makeResult(.false, 'fatal', -
                     'Unknown runtime:' runtime, '', 0, 0, 0)
         RETURN res
      END
   END

   /* Fill in duration if not already set */
   elapsed = TIME('E')
   IF \res~hasIndex('duration_ms') | res['duration_ms'] = 0 THEN
      res['duration_ms'] = TRUNC(elapsed * 1000)

   /* Universal completion check */
   IF res~hasIndex('output') THEN
      res['complete'] = (POS('<promise>COMPLETE</promise>', res['output']) > 0)
   ELSE
      res['complete'] = 0

   /* R3: in-flight check. An actuator that has dispatched an irreversible,*/
   /* long-running external action (e.g. start-print) and is now awaiting  */
   /* completion via an external event emits <promise>IN_FLIGHT</promise>  */
   /* instead of COMPLETE. The orchestrator parks the ticket in the        */
   /* durable 'in-flight' state and the reconcile phase resolves it later. */
   IF res~hasIndex('output') THEN
      res['inflight'] = (POS('<promise>IN_FLIGHT</promise>', res['output']) > 0)
   ELSE
      res['inflight'] = 0

   /* Legacy compat: populate 'success' from 'ok' */
   IF res['ok'] THEN res['success'] = 1
   ELSE res['success'] = 0

   RETURN res


/*--------------------------------------------------------------------*/
/* makeResult — construct a standardised res Directory              */
/*--------------------------------------------------------------------*/
::METHOD makeResult PRIVATE
   USE ARG ok, errorClass, errorMessage, output, durationMs, tokenIn, tokenOut
   res = .Directory~new
   res['ok']            = ok
   res['error_class']   = errorClass
   res['error_message'] = errorMessage
   res['output']        = output
   res['duration_ms']   = durationMs
   res['token_in']      = tokenIn
   res['token_out']     = tokenOut
   res['complete']      = 0
   res['inflight']      = 0
   res['cost']          = 0
   res['cost_source']   = ''
   res['diagnostics']   = ''
   RETURN res


/*--------------------------------------------------------------------*/
/* classifyShellError — determine error class from shell return code   */
/* and output content                                                  */
/*--------------------------------------------------------------------*/
::METHOD classifyShellError PRIVATE
   USE ARG rc, output

   /* Timeout (from the timeout command) */
   IF rc = 124 THEN RETURN 'transient'

   /* Check output for known transient patterns */
   upper = TRANSLATE(output)
   IF POS('RATE LIMIT', upper) > 0       THEN RETURN 'transient'
   IF POS('429', output) > 0             THEN RETURN 'transient'
   IF POS('503', output) > 0             THEN RETURN 'transient'
   IF POS('502', output) > 0             THEN RETURN 'transient'
   IF POS('TIMEOUT', upper) > 0          THEN RETURN 'transient'
   IF POS('ECONNRESET', upper) > 0       THEN RETURN 'transient'
   IF POS('TEMPORARY', upper) > 0        THEN RETURN 'transient'

   /* Fatal patterns */
   IF POS('AUTH', upper) > 0 & POS('FAIL', upper) > 0 THEN RETURN 'fatal'
   IF POS('401', output) > 0             THEN RETURN 'fatal'
   IF POS('403', output) > 0             THEN RETURN 'fatal'
   IF POS('PERMISSION DENIED', upper) > 0 THEN RETURN 'fatal'
   IF POS('NOT FOUND', upper) > 0 & POS('COMMAND', upper) > 0 THEN RETURN 'fatal'
   IF POS('NO SUCH FILE', upper) > 0     THEN RETURN 'fatal'

   /* Default: treat unknown errors as transient (allow retry) */
   RETURN 'transient'


/*--------------------------------------------------------------------*/
/* classifyOutputQuality — check for semantic issues in output         */
/* Returns 'semantic' if output looks malformed, '' otherwise          */
/*--------------------------------------------------------------------*/
::METHOD classifyOutputQuality PRIVATE
   USE ARG output
   IF STRIP(output) = '' THEN RETURN 'semantic'
   /* An agentic runtime does its work in /work and may print nothing   */
   /* but the promise (27 characters). That is a valid result.          */
   IF POS('<promise>COMPLETE</promise>', output) > 0 THEN RETURN ''
   IF POS('<promise>IN_FLIGHT</promise>', output) > 0 THEN RETURN ''
   IF LENGTH(output) < 30 THEN RETURN 'semantic'
   RETURN ''


/*--------------------------------------------------------------------*/
/* Claude Code adapter  (SANDBOXED)                                    */
/* Inside the container, agent-entry runs:                             */
/*   claude -p --model $RC_MODEL [--dangerously-skip-permissions]      */
/*     < /prompt                                                       */
/*--------------------------------------------------------------------*/
::METHOD runClaude PRIVATE
   EXPOSE model skipPermissions
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   self~setKnob('RC_MODEL', model)
   IF skipPermissions THEN self~setKnob('RC_SKIP_PERMS', '1')
                      ELSE self~setKnob('RC_SKIP_PERMS', '0')

   res = self~dispatchSandboxed('claude', tmpFile, 1800)

   /* agent-entry runs Claude Code with JSON output and appends a       */
   /* RALPHCLIP_USAGE line carrying the CLI's own cost and token counts. */
   RETURN self~applyUsage(res, 'claude', prompt)


/*--------------------------------------------------------------------*/
/* Mistral Vibe adapter  (SANDBOXED)                                   */
/* Inside the container, agent-entry runs:                             */
/*   vibe --prompt-file /prompt --max-turns N --max-price $            */
/*--------------------------------------------------------------------*/
::METHOD runMistral PRIVATE
   EXPOSE model
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   self~setKnob('RC_MODEL', model)
   self~setKnob('RC_MAX_TURNS', '50')
   self~setKnob('RC_MAX_PRICE', '0.50')

   res = self~dispatchSandboxed('mistral', tmpFile, 1800)

   /* agent-entry appends a RALPHCLIP_USAGE line built from Vibe's own  */
   /* export.json (cost and tokens, subagents included).                */
   RETURN self~applyUsage(res, 'mistral', prompt)


/*--------------------------------------------------------------------*/
/* Gemini CLI adapter  (SANDBOXED)                                     */
/* Inside the container, agent-entry runs:  gemini --yolo < /prompt    */
/* Default profile = research (open-web egress, logged).               */
/*--------------------------------------------------------------------*/
::METHOD runGemini PRIVATE
   EXPOSE model
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   /* gemini --yolo takes no model flag; clear RC_MODEL so nothing      */
   /* stale from a previous dispatch is forwarded into the container.   */
   self~setKnob('RC_MODEL', '')

   res = self~dispatchSandboxed('gemini', tmpFile, 1800)

   /* No machine-readable usage from this CLI: tokens are estimated.    */
   RETURN self~applyUsage(res, 'gemini', prompt)


/*--------------------------------------------------------------------*/
/* withTimeout — wrap a shell command line in timeout(1).              */
/* Command lines here start with cd "dir" && ...; the timeout must     */
/* wrap the command AFTER the cd ('timeout N cd ...' fails with RC 127 */
/* because cd is a shell builtin, not an executable).                  */
/*--------------------------------------------------------------------*/
::METHOD withTimeout PRIVATE
   USE ARG cmdLine, timeoutSec
   IF \DATATYPE(timeoutSec, 'W') THEN timeoutSec = 300
   p = POS('&&', cmdLine)
   IF LEFT(STRIP(cmdLine), 3) = 'cd ' & p > 0 THEN
      RETURN LEFT(cmdLine, p + 1) ' timeout' timeoutSec STRIP(SUBSTR(cmdLine, p + 2))
   RETURN 'timeout' timeoutSec cmdLine

/*--------------------------------------------------------------------*/
/* Trinity (Arcee AI) adapter  (SANDBOXED)                             */
/* Calls the OpenRouter API via curl+jq inside the container           */
/* (agent-entry 'trinity' case). The key never appears on the host     */
/* command line or in a host temp file. Output is the raw JSON         */
/* response, parsed below exactly as before.                           */
/*--------------------------------------------------------------------*/
::METHOD runTrinity PRIVATE
   EXPOSE model
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   SELECT
      WHEN model = 'trinity-mini' THEN orModel = 'arcee-ai/trinity-mini'
      WHEN model = 'trinity-large' THEN orModel = 'arcee-ai/trinity-large-preview'
      WHEN model = 'trinity-large-thinking' THEN orModel = 'arcee-ai/trinity-large-thinking'
      OTHERWISE orModel = 'arcee-ai/' || model
   END

   self~setKnob('RC_MODEL', orModel)

   cmdLine = self~withTimeout(self~sandboxInvocation('trinity', tmpFile), 1800)

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')

   rawOutput = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)
   diag = self~takeDiagnostics()

   output = self~extractJsonField(rawOutput, 'content')
   IF output = '' THEN output = rawOutput

   tokenOut = self~extractJsonField(rawOutput, 'completion_tokens')
   tokenIn  = self~extractJsonField(rawOutput, 'prompt_tokens')
   IF \DATATYPE(tokenOut, 'W') THEN tokenOut = 0
   IF \DATATYPE(tokenIn, 'W') THEN tokenIn = 0

   /* Real token counts priced from the cost table (trinity-mini /      */
   /* trinity-large by default, or a rate keyed by the model name).     */
   cost = self~priceTokens('trinity', tokenIn, tokenOut)

   apiError = self~extractJsonField(rawOutput, 'error')

   IF shellRc = 0 & apiError = '' THEN DO
      semantic = self~classifyOutputQuality(output)
      IF semantic \= '' THEN
         res = self~makeResult(.false, 'semantic', -
                     'Suspiciously short or empty output', output, -
                     durationMs, tokenIn, tokenOut)
      ELSE
         res = self~makeResult(.true, .nil, '', output, -
                     durationMs, tokenIn, tokenOut)
   END
   ELSE DO
      IF apiError \= '' THEN DO
         errClass = self~classifyShellError(0, apiError)
         res = self~makeResult(.false, errClass, apiError, rawOutput, -
                     durationMs, tokenIn, tokenOut)
      END
      ELSE DO
         PARSE VALUE self~sandboxFailure(shellRc, rawOutput, diag) WITH errClass '|' errMsg
         res = self~makeResult(.false, errClass, errMsg, rawOutput, -
                     durationMs, tokenIn, tokenOut)
      END
   END

   res['diagnostics'] = diag
   res['cost'] = cost
   res['cost_source'] = self~lastCostSource()
   CALL SysFileDelete tmpFile
   RETURN res


/*--------------------------------------------------------------------*/
/* Grok Build adapter  (SANDBOXED, runtime names 'grok'/'grok-build')  */
/* Official xAI Grok Build CLI, agentic (edits /work). The container   */
/* is the safety boundary, so agent-entry runs it --always-approve.    */
/*--------------------------------------------------------------------*/
::METHOD runGrok PRIVATE
   EXPOSE model
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   /* Grok Build defaults to its own model. Always set RC_MODEL — an    */
   /* empty value clears any stale model from a previous dispatch in    */
   /* this process (sandbox-run.sh only forwards non-empty vars), so a  */
   /* Claude model name can never leak into a Grok container.           */
   self~setKnob('RC_MODEL', model)

   res = self~dispatchSandboxed('grok', tmpFile, 1800)

   /* No machine-readable usage from this CLI: tokens are estimated.    */
   RETURN self~applyUsage(res, 'grok', prompt)


/*--------------------------------------------------------------------*/
/* Grok HTTP API adapter  (SANDBOXED, runtime name 'grok-api')         */
/* Non-agentic: calls the xAI API (https://api.x.ai/v1, OpenAI-        */
/* compatible) via curl+jq inside the container (agent-entry           */
/* 'grok-api' case). Text in, text out — good for review/QA agents     */
/* that only need a key (no Grok Build subscription). Output is the    */
/* raw JSON response, parsed the same way as Trinity.                  */
/*--------------------------------------------------------------------*/
::METHOD runGrokApi PRIVATE
   EXPOSE model
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   IF model = '' THEN model = 'grok-4.3'
   self~setKnob('RC_MODEL', model)

   cmdLine = self~withTimeout(self~sandboxInvocation('grok-api', tmpFile), 1800)

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')

   rawOutput = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)
   diag = self~takeDiagnostics()

   output = self~extractJsonField(rawOutput, 'content')
   IF output = '' THEN output = rawOutput

   tokenOut = self~extractJsonField(rawOutput, 'completion_tokens')
   tokenIn  = self~extractJsonField(rawOutput, 'prompt_tokens')
   IF \DATATYPE(tokenOut, 'W') THEN tokenOut = 0
   IF \DATATYPE(tokenIn, 'W') THEN tokenIn = 0

   /* Real token counts priced from the cost table (grok-api, or        */
   /* grok-api-fast for '-fast'/'mini' models, or a rate keyed by the   */
   /* model name).                                                      */
   cost = self~priceTokens('grok-api', tokenIn, tokenOut)

   apiError = self~extractJsonField(rawOutput, 'error')

   IF shellRc = 0 & apiError = '' THEN DO
      semantic = self~classifyOutputQuality(output)
      IF semantic \= '' THEN
         res = self~makeResult(.false, 'semantic', -
                     'Suspiciously short or empty output', output, -
                     durationMs, tokenIn, tokenOut)
      ELSE
         res = self~makeResult(.true, .nil, '', output, -
                     durationMs, tokenIn, tokenOut)
   END
   ELSE DO
      IF apiError \= '' THEN DO
         errClass = self~classifyShellError(0, apiError)
         res = self~makeResult(.false, errClass, apiError, rawOutput, -
                     durationMs, tokenIn, tokenOut)
      END
      ELSE DO
         PARSE VALUE self~sandboxFailure(shellRc, rawOutput, diag) WITH errClass '|' errMsg
         res = self~makeResult(.false, errClass, errMsg, rawOutput, -
                     durationMs, tokenIn, tokenOut)
      END
   END

   res['diagnostics'] = diag
   res['cost'] = cost
   res['cost_source'] = self~lastCostSource()
   CALL SysFileDelete tmpFile
   RETURN res


/*--------------------------------------------------------------------*/
/* Sakana Fugu adapter  (SANDBOXED, runtime names 'fugu'/'sakana')     */
/* Non-agentic: calls the Sakana API (https://api.sakana.ai/v1,        */
/* OpenAI-compatible chat completions) via curl+jq inside the          */
/* container (agent-entry 'fugu' case). Fugu is a learned multi-agent  */
/* orchestration system exposed as one model: models 'fugu' (default,  */
/* latency-balanced) and 'fugu-ultra' (deep multi-step reasoning).     */
/*                                                                     */
/* GOVERNANCE CAVEATS (documented in docs/RUNTIME-FUGU.md):            */
/* 1. Fugu bills ORCHESTRATION tokens (internal agent-to-agent work)   */
/*    at standard rates, reported OUTSIDE usage.prompt_tokens /        */
/*    completion_tokens. The cost computed below therefore UNDER-      */
/*    COUNTS real spend — reconcile against the Sakana console.        */
/* 2. Fugu's internal routing is opaque and non-deterministic, which   */
/*    is in tension with RalphClip's determinism/auditability goals.   */
/*    Prefer it for advisory lanes (planning, review) whose output is  */
/*    checked by deterministic gates, not for unreviewed actuation.    */
/*--------------------------------------------------------------------*/
::METHOD runFugu PRIVATE
   EXPOSE model
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   IF model = '' THEN model = 'fugu'
   self~setKnob('RC_MODEL', model)

   cmdLine = self~withTimeout(self~sandboxInvocation('fugu', tmpFile), 1800)

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')

   rawOutput = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)
   diag = self~takeDiagnostics()

   output = self~extractJsonField(rawOutput, 'content')
   IF output = '' THEN output = rawOutput

   tokenOut = self~extractJsonField(rawOutput, 'completion_tokens')
   tokenIn  = self~extractJsonField(rawOutput, 'prompt_tokens')
   IF \DATATYPE(tokenOut, 'W') THEN tokenOut = 0
   IF \DATATYPE(tokenIn, 'W') THEN tokenIn = 0

   /* Visible in/out tokens priced from the cost table. Standard 'fugu' */
   /* has no default rate (unverifiable at authoring time): until       */
   /* [cost_per_million_tokens.fugu] is set in company.toml its spend   */
   /* records as $0 and is flagged unpriced. Either way this EXCLUDES   */
   /* orchestration tokens (see caveat above).                          */
   cost = self~priceTokens('fugu', tokenIn, tokenOut)

   apiError = self~extractJsonField(rawOutput, 'error')

   IF shellRc = 0 & apiError = '' THEN DO
      semantic = self~classifyOutputQuality(output)
      IF semantic \= '' THEN
         res = self~makeResult(.false, 'semantic', -
                     'Suspiciously short or empty output', output, -
                     durationMs, tokenIn, tokenOut)
      ELSE
         res = self~makeResult(.true, .nil, '', output, -
                     durationMs, tokenIn, tokenOut)
   END
   ELSE DO
      IF apiError \= '' THEN DO
         errClass = self~classifyShellError(0, apiError)
         res = self~makeResult(.false, errClass, apiError, rawOutput, -
                     durationMs, tokenIn, tokenOut)
      END
      ELSE DO
         PARSE VALUE self~sandboxFailure(shellRc, rawOutput, diag) WITH errClass '|' errMsg
         res = self~makeResult(.false, errClass, errMsg, rawOutput, -
                     durationMs, tokenIn, tokenOut)
      END
   END

   res['diagnostics'] = diag
   res['cost'] = cost
   res['cost_source'] = self~lastCostSource()
   CALL SysFileDelete tmpFile
   RETURN res


/*--------------------------------------------------------------------*/
/* zerostack adapter  (SANDBOXED; runtimes 'zerostack' and             */
/* 'zerostack-local'). Minimal Rust coding agent (GPL-3, invoked as a  */
/* separate process) that edits /work with its own file/bash tools.    */
/* LIVE-verified contract (v1.7.1 static binary, mock provider):       */
/* model text alone on stdout, diagnostics on stderr, exit 0/1,        */
/* fail-closed on a missing key, 3 retries on provider errors.         */
/*                                                                     */
/* 'zerostack'       -> cloud provider (default openrouter), standard  */
/*                      profile. Cost is ESTIMATED from output volume  */
/*                      (the CLI prints no usage in -p mode).          */
/* 'zerostack-local' -> Ollama at rc-ollama on the egress-local        */
/*                      internal network ('local' profile): no key,    */
/*                      no internet, and genuinely zero token cost.    */
/*                      Requires sandbox/setup-local-llm.sh once.      */
/*--------------------------------------------------------------------*/
::METHOD runZerostack PRIVATE
   EXPOSE model
   USE ARG prompt, isLocal

   tmpFile = self~writeTempPrompt(prompt)

   /* Always set RC_MODEL (empty clears any stale value; the launcher   */
   /* only forwards non-empty vars). Local lane defaults to llama3.1    */
   /* inside agent-entry when unset.                                    */
   self~setKnob('RC_MODEL', model)
   IF isLocal THEN self~setKnob('RC_ZS_PROVIDER', '')
   ELSE self~setKnob('RC_ZS_PROVIDER', 'openrouter')

   IF isLocal THEN res = self~dispatchSandboxed('zerostack-local', tmpFile, 2100)
   ELSE res = self~dispatchSandboxed('zerostack', tmpFile, 1800)

   /* The CLI prints no usage in -p mode: tokens are estimated. The     */
   /* local lane is genuinely free whatever the table says.             */
   IF isLocal THEN res = self~applyUsage(res, 'zerostack-local', prompt)
   ELSE res = self~applyUsage(res, 'zerostack', prompt)
   IF isLocal THEN DO
      res['cost'] = 0
      res['cost_source'] = 'free'
   END
   RETURN res


/*--------------------------------------------------------------------*/
/* dispatchSandboxed — run an LLM dispatch through the Podman sandbox. */
/* runCliCommand applies withTimeout as the outer backstop; the        */
/* launcher's per-profile timeout is the real kill switch.             */
/*--------------------------------------------------------------------*/
::METHOD dispatchSandboxed PRIVATE
   USE ARG rt, tmpFile, backstop
   cmdLine = self~sandboxInvocation(rt, tmpFile)
   RETURN self~runCliCommand(cmdLine, tmpFile, backstop)


/*--------------------------------------------------------------------*/
/* sandboxInvocation — build the sandbox/sandbox-run.sh command line.  */
/* Resolves image/profile/agent from the setters with runtime-based    */
/* defaults. Launcher path: RALPHCLIP_SANDBOX_BIN if set, else         */
/* $RALPHCLIP_HOME/sandbox/sandbox-run.sh (orchestrate.rex exports     */
/* RALPHCLIP_HOME), else repo-relative as a last resort. A missing     */
/* launcher fails the dispatch — never a silent un-sandboxed run.      */
/*--------------------------------------------------------------------*/
::METHOD sandboxInvocation PRIVATE
   EXPOSE workingDir agentName sandboxProfile sandboxImage knobs errFile secretName
   USE ARG rt, tmpFile

   image = sandboxImage
   IF image = '' THEN DO
      image = 'ralphclip-agent:' || rt
      /* both zerostack lanes share one image */
      IF rt = 'zerostack-local' THEN image = 'ralphclip-agent:zerostack'
   END

   profile = sandboxProfile
   IF profile = '' THEN profile = self~defaultProfile(rt)

   agent = agentName
   IF agent = '' THEN agent = rt

   /* Per-dispatch knobs travel on THIS command line (env K='v' ...),   */
   /* never through the orchestrator's process environment: workers in  */
   /* a wave run concurrently and the process environment is shared, so */
   /* one agent's model / key var / skip-permissions flag could be      */
   /* overwritten by another between "set" and "spawn". Every knob is   */
   /* always emitted (empty = unset; the launcher forwards non-empty    */
   /* only), so nothing stale is inherited either. RC_PASSENV names the */
   /* host key var to pass through when there is no per-agent secret    */
   /* file (~/.ralphclip/secrets/<agent>.env). Values are not secrets.  */
   envStr = 'env'
   names = 'RC_MODEL RC_SKIP_PERMS RC_MAX_TURNS RC_MAX_PRICE RC_ZS_PROVIDER'
   DO i = 1 TO WORDS(names)
      k = WORD(names, i)
      v = ''
      IF knobs~hasIndex(k) THEN v = .FossilHelper~shellSafe(knobs[k])
      envStr = envStr k"='"v"'"
   END
   envStr = envStr "RC_PASSENV='"self~providerEnvVar(rt)"'"
   envStr = envStr "RC_SECRET_NAME='"secretName"'"

   script = VALUE('RALPHCLIP_SANDBOX_BIN', , 'ENVIRONMENT')
   IF script = '' THEN DO
      home = VALUE('RALPHCLIP_HOME', , 'ENVIRONMENT')
      IF home \= '' THEN script = home || '/sandbox/sandbox-run.sh'
      ELSE script = 'sandbox/sandbox-run.sh'
   END

   /* stderr (launcher diagnostics, the audit manifest, the CLI's own   */
   /* errors) goes to a per-dispatch file: stdout must stay clean for    */
   /* cost/promise parsing, but a failure has to be classifiable and     */
   /* explainable. takeDiagnostics reads and removes the file.           */
   errFile = .FossilHelper~safeTmpFile('sbxerr')

   RETURN envStr 'bash "' || script || '"' agent rt image -
          '"' || workingDir || '"' tmpFile profile '2>"' || errFile || '"'


/*--------------------------------------------------------------------*/
/* takeDiagnostics — stderr of the last sandboxed dispatch (capped),   */
/* then remove its file. '' when there was none.                       */
/*--------------------------------------------------------------------*/
::METHOD takeDiagnostics PRIVATE
   EXPOSE errFile
   IF errFile = '' THEN RETURN ''
   diag = ''
   IF SysFileExists(errFile) THEN DO
      diag = CHARIN(errFile, 1, MIN(CHARS(errFile), 65536))
      CALL STREAM errFile, 'C', 'CLOSE'
      CALL SysFileDelete errFile
   END
   errFile = ''
   RETURN diag


/*--------------------------------------------------------------------*/
/* sandboxFailure — classify a failed sandboxed dispatch and pick its  */
/* message, using stderr as well as stdout. Returns 'class|message'.   */
/* Launcher exit codes 90-98 are fail-closed setup problems (podman,   */
/* image, network, proxy, key ...): retrying cannot fix them -> fatal. */
/*--------------------------------------------------------------------*/
::METHOD sandboxFailure PRIVATE
   USE ARG shellRc, output, diag

   /* Drop the audit manifest line: it is not an error, and its text    */
   /* ("timeout=900s") would trip the transient patterns.               */
   body = ''
   remaining = diag
   DO WHILE remaining \= ''
      PARSE VAR remaining line '0a'x remaining
      IF LEFT(STRIP(line), 17) = 'sandbox-manifest:' THEN ITERATE
      body = body || line || '0a'x
   END

   IF STRIP(body) \= '' THEN errMsg = self~firstErrorLine(body)
   ELSE errMsg = self~firstErrorLine(output)

   IF shellRc >= 90 & shellRc <= 98 THEN RETURN 'fatal|' || errMsg
   RETURN self~classifyShellError(shellRc, body || output) || '|' || errMsg


/*--------------------------------------------------------------------*/
/* setKnob — record a per-dispatch runtime knob on THIS adapter. It is */
/* emitted by sandboxInvocation on the dispatch command line.          */
/*--------------------------------------------------------------------*/
::METHOD setKnob PRIVATE
   EXPOSE knobs
   USE ARG name, value
   knobs[name] = value
   RETURN


/*--------------------------------------------------------------------*/
/* defaultProfile — runtime-based default when no per-agent override.  */
/* gemini browses the open web (research); trinity and grok-api are    */
/* API-only (strict); agentic code runtimes get standard.              */
/*--------------------------------------------------------------------*/
::METHOD defaultProfile PRIVATE
   USE ARG rt
   SELECT
      WHEN rt = 'gemini'   THEN RETURN 'research'
      WHEN rt = 'trinity'  THEN RETURN 'strict'
      WHEN rt = 'grok-api' THEN RETURN 'strict'
      WHEN rt = 'fugu'     THEN RETURN 'strict'
      WHEN rt = 'zerostack-local' THEN RETURN 'local'
      OTHERWISE RETURN 'standard'
   END


/*--------------------------------------------------------------------*/
/* providerEnvVar — host env var holding the key for a runtime, used   */
/* as the fallback when no scoped per-agent secret file is present.    */
/*--------------------------------------------------------------------*/
::METHOD providerEnvVar PRIVATE
   USE ARG rt
   SELECT
      WHEN rt = 'claude'   THEN RETURN 'ANTHROPIC_API_KEY'
      WHEN rt = 'mistral'  THEN RETURN 'MISTRAL_API_KEY'
      WHEN rt = 'gemini'   THEN RETURN 'GEMINI_API_KEY'
      WHEN rt = 'trinity'  THEN RETURN 'OPENROUTER_API_KEY'
      WHEN rt = 'grok'     THEN RETURN 'XAI_API_KEY'
      WHEN rt = 'grok-api' THEN RETURN 'XAI_API_KEY'
      WHEN rt = 'fugu'     THEN RETURN 'SAKANA_API_KEY'
      WHEN rt = 'zerostack' THEN RETURN 'OPENROUTER_API_KEY'
      OTHERWISE RETURN ''
   END


/*--------------------------------------------------------------------*/
/* Shell script adapter                                                */
/* Runs: bash <script> with env vars set                               */
/*--------------------------------------------------------------------*/
::METHOD runScript PRIVATE
   EXPOSE workingDir scriptPath ticketId
   USE ARG prompt

   /* Script paths are workspace-relative; the command cds into the     */
   /* agent working_dir first, so qualify the path against the           */
   /* orchestrator's cwd (the workspace) before building the command.    */
   /* The RALPHCLIP_* variables are set on the command itself, not in    */
   /* the shared process environment (concurrent workers would race).   */
   sp = scriptPath
   IF LEFT(sp, 1) \= '/' THEN sp = DIRECTORY() || '/' || sp
   cmdLine = 'cd "' || workingDir || '" && env' self~scriptEnv() -
             'bash "' || sp || '" 2>&1'
   cmdLine = self~withTimeout(cmdLine, 120)

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')

   output = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)

   IF shellRc = 0 THEN
      res = self~makeResult(.true, .nil, '', output, durationMs, 0, 0)
   ELSE DO
      errClass = self~classifyShellError(shellRc, output)
      errMsg = self~firstErrorLine(output)
      res = self~makeResult(.false, errClass, errMsg, output, durationMs, 0, 0)
   END

   res['cost'] = 0
   RETURN res


/*--------------------------------------------------------------------*/
/* ooRexx script adapter                                               */
/* Runs: rexx <script> with env vars set                               */
/*--------------------------------------------------------------------*/
::METHOD runRexx PRIVATE
   EXPOSE workingDir scriptPath ticketId
   USE ARG prompt

   /* The prompt reaches the script as RALPHCLIP_PROMPT, read from a     */
   /* temp file by the command's own shell — per-dispatch, never via    */
   /* the shared process environment.                                    */
   promptEnv = "RALPHCLIP_PROMPT=''"
   tmpFile = ''
   IF prompt \= '' THEN DO
      tmpFile = self~writeTempPrompt(prompt)
      promptEnv = 'RALPHCLIP_PROMPT="$(cat ' || "'" || tmpFile || "'" || ')"'
   END

   sp = scriptPath
   IF LEFT(sp, 1) \= '/' THEN sp = DIRECTORY() || '/' || sp
   cmdLine = 'cd "' || workingDir || '" && env' self~scriptEnv() promptEnv -
             'rexx "' || sp || '" 2>&1'
   cmdLine = self~withTimeout(cmdLine, 120)

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')
   IF tmpFile \= '' THEN CALL SysFileDelete tmpFile

   output = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)

   IF shellRc = 0 THEN
      res = self~makeResult(.true, .nil, '', output, durationMs, 0, 0)
   ELSE DO
      errClass = self~classifyShellError(shellRc, output)
      errMsg = self~firstErrorLine(output)
      res = self~makeResult(.false, errClass, errMsg, output, durationMs, 0, 0)
   END

   res['cost'] = 0
   RETURN res


/*--------------------------------------------------------------------*/
/* scriptEnv — per-dispatch RALPHCLIP_* assignments for script/rexx    */
/* agents, as arguments to env(1).                                     */
/*--------------------------------------------------------------------*/
::METHOD scriptEnv PRIVATE
   EXPOSE workingDir ticketId
   RETURN 'RALPHCLIP_WORKING_DIR="' || workingDir || '"' -
          "RALPHCLIP_TICKET_ID='" || .FossilHelper~shellSafe(ticketId) || "'"


/*--------------------------------------------------------------------*/
/* MCP Bridge adapter (stub)                                           */
/*                                                                     */
/* Accepts tasks, translates to MCP JSON-RPC tools/call shape, logs   */
/* the would-be request to debug/mcp_dry_run/, returns fatal until     */
/* a real server URL is configured.                                    */
/*--------------------------------------------------------------------*/
::METHOD runMcpBridge PRIVATE
   EXPOSE model workingDir
   USE ARG prompt

   dryRunDir = 'debug/mcp_dry_run'
   ADDRESS SYSTEM 'mkdir -p' dryRunDir

   timestamp = .FossilHelper~isoTimestampCompact()

   mcpRequest = '{' || '0a'x
   mcpRequest = mcpRequest || '  "jsonrpc": "2.0",' || '0a'x
   mcpRequest = mcpRequest || '  "method": "tools/call",' || '0a'x
   mcpRequest = mcpRequest || '  "params": {' || '0a'x
   mcpRequest = mcpRequest || '    "name": "ralphclip_task",' || '0a'x
   mcpRequest = mcpRequest || '    "arguments": {' || '0a'x
   mcpRequest = mcpRequest || '      "prompt": "<see attached prompt file>",' || '0a'x
   mcpRequest = mcpRequest || '      "working_dir": "'workingDir'",' || '0a'x
   mcpRequest = mcpRequest || '      "model": "'model'"' || '0a'x
   mcpRequest = mcpRequest || '    }' || '0a'x
   mcpRequest = mcpRequest || '  },' || '0a'x
   mcpRequest = mcpRequest || '  "id": "dry-run-'timestamp'"' || '0a'x
   mcpRequest = mcpRequest || '}' || '0a'x

   dryRunFile = dryRunDir'/mcp_request_'timestamp'.json'
   CALL CHAROUT dryRunFile, mcpRequest
   CALL STREAM dryRunFile, 'C', 'CLOSE'

   promptFile = dryRunDir'/mcp_prompt_'timestamp'.md'
   CALL CHAROUT promptFile, prompt
   CALL STREAM promptFile, 'C', 'CLOSE'

   SAY '[mcp-bridge] Dry run logged to' dryRunFile

   res = self~makeResult(.false, 'fatal', -
               'MCP bridge not yet connected', -
               'MCP dry run: request logged to' dryRunFile, -
               0, 0, 0)
   res['cost'] = 0
   RETURN res


/*--------------------------------------------------------------------*/
/* Utility methods                                                     */
/*--------------------------------------------------------------------*/

/*--------------------------------------------------------------------*/
/* runCliCommand — shared template for all CLI-based adapters          */
/*                                                                     */
/* Handles: temp file lifecycle, timing, output collection, error      */
/* classification, semantic quality check, and res construction.    */
/*                                                                     */
/* Arguments:                                                          */
/*   cmdLine    — the shell command to execute (without timeout)       */
/*   tmpFile    — temp file to clean up after execution                */
/*   timeoutSec — hard kill timeout in seconds                        */
/*                                                                     */
/* Returns: standardised res Directory with ok, output, duration,   */
/*          error_class, error_message, token_in, token_out, cost.     */
/*          Caller should override token_in/token_out/cost if the      */
/*          adapter can parse them from the output.                    */
/*--------------------------------------------------------------------*/
::METHOD runCliCommand PRIVATE
   USE ARG cmdLine, tmpFile, timeoutSec

   cmdLine = self~withTimeout(cmdLine, timeoutSec)

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')

   output = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)
   diag = self~takeDiagnostics()

   IF shellRc = 0 THEN DO
      semantic = self~classifyOutputQuality(output)
      IF semantic \= '' THEN
         res = self~makeResult(.false, 'semantic', -
                     'Suspiciously short or empty output', output, -
                     durationMs, 0, 0)
      ELSE
         res = self~makeResult(.true, .nil, '', output, -
                     durationMs, 0, 0)
   END
   ELSE DO
      PARSE VALUE self~sandboxFailure(shellRc, output, diag) WITH errClass '|' errMsg
      res = self~makeResult(.false, errClass, errMsg, output, -
                  durationMs, 0, 0)
   END

   res['diagnostics'] = diag
   res['cost'] = 0
   CALL SysFileDelete tmpFile
   RETURN res

::METHOD writeTempPrompt PRIVATE
   USE ARG prompt
   tmpFile = .FossilHelper~safeTmpFile('prompt')
   CALL CHAROUT tmpFile, prompt
   CALL STREAM tmpFile, 'C', 'CLOSE'
   RETURN tmpFile

::METHOD stemToString PRIVATE
   USE ARG lines.
   maxLen = 524288  /* 512 KB safety limit */
   s = ''
   DO j = 1 TO lines.0
      s = s || lines.j || '0a'x
      IF LENGTH(s) > maxLen THEN DO
         s = LEFT(s, maxLen) || '0a'x || -
            '... (output truncated at 512KB — full output in run log)'
         LEAVE
      END
   END
   RETURN s

/*--------------------------------------------------------------------*/
/* priceTokens — USD for a token count, from the shared cost table      */
/* (orchestrate.rex registers it; rates are per million tokens, looked  */
/* up by .TraceWriter~ratesFor: model, variant, runtime, alias).        */
/* Remembers how the figure was obtained for lastCostSource:            */
/*   'tokens'   — priced from a configured/default rate                 */
/*   'unpriced' — no rate (or 0/0) for this runtime/model: returns 0    */
/*--------------------------------------------------------------------*/
::METHOD priceTokens PRIVATE
   EXPOSE model costSource
   USE ARG rt, tokenIn, tokenOut
   costSource = 'unpriced'
   IF \DATATYPE(tokenIn, 'N') THEN tokenIn = 0
   IF \DATATYPE(tokenOut, 'N') THEN tokenOut = 0

   table = .environment~at('RALPHCLIP.COSTTABLE')
   IF table = .nil THEN DO
      tw = .environment~at('TRACEWRITER')
      IF tw \= .nil THEN table = tw~buildCostTable(.nil)
   END
   IF table = .nil THEN RETURN 0
   rates = .environment~at('TRACEWRITER')~ratesFor(table, rt, model)
   IF rates = .nil THEN RETURN 0

   inRate = 0; outRate = 0
   IF rates~hasIndex('input')  THEN inRate  = rates['input']
   IF rates~hasIndex('output') THEN outRate = rates['output']
   IF \DATATYPE(inRate, 'N') THEN inRate = 0
   IF \DATATYPE(outRate, 'N') THEN outRate = 0
   IF inRate = 0 & outRate = 0 THEN RETURN 0

   costSource = 'tokens'
   RETURN FORMAT((tokenIn * inRate + tokenOut * outRate) / 1000000,, 6)

::METHOD lastCostSource PRIVATE
   EXPOSE costSource
   RETURN costSource

/*--------------------------------------------------------------------*/
/* applyUsage — fill cost / token_in / token_out / cost_source on the   */
/* result of a CLI dispatch, in order of trust:                         */
/*   1. a RALPHCLIP_USAGE line appended by agent-entry                  */
/*        RALPHCLIP_USAGE: cost_usd=N input_tokens=N output_tokens=N    */
/*      cost_usd is the CLI's own figure      -> cost_source 'reported' */
/*      tokens only                           -> priced, 'tokens'       */
/*   2. nothing machine-readable: tokens estimated from the prompt and  */
/*      output word counts and priced         -> 'estimated'            */
/*      (an UNDERCOUNT for agentic runs: tool-call turns are invisible) */
/* No rate for the runtime/model              -> cost 0, 'unpriced'.    */
/* The usage line is removed from the output.                           */
/*--------------------------------------------------------------------*/
::METHOD applyUsage PRIVATE
   EXPOSE costSource
   USE ARG res, rt, prompt

   output = res['output']
   marker = 'RALPHCLIP_USAGE:'
   reported = ''; tokIn = ''; tokOut = ''
   p = LASTPOS(marker, output)
   IF p > 0 THEN DO
      lineEnd = POS('0a'x, output, p)
      IF lineEnd = 0 THEN lineEnd = LENGTH(output) + 1
      fields = SUBSTR(output, p + LENGTH(marker), lineEnd - p - LENGTH(marker))
      DO i = 1 TO WORDS(fields)
         PARSE VALUE WORD(fields, i) WITH k '=' v
         IF \DATATYPE(v, 'N') THEN ITERATE
         IF k = 'cost_usd' THEN reported = v
         ELSE IF k = 'input_tokens' THEN tokIn = v
         ELSE IF k = 'output_tokens' THEN tokOut = v
      END
      output = LEFT(output, p - 1) || SUBSTR(output, MIN(lineEnd + 1, LENGTH(output) + 1))
      res['output'] = output
   END

   estimated = 0
   IF tokIn = '' | tokOut = '' THEN DO
      estimated = 1
      IF tokIn = ''  THEN tokIn  = TRUNC(WORDS(prompt) * 1.3)
      IF tokOut = '' THEN tokOut = TRUNC(WORDS(output) * 1.3)
   END
   res['token_in']  = TRUNC(tokIn)
   res['token_out'] = TRUNC(tokOut)

   IF reported \= '' THEN DO
      res['cost'] = FORMAT(reported,, 6)
      res['cost_source'] = 'reported'
      RETURN res
   END
   res['cost'] = self~priceTokens(rt, tokIn, tokOut)
   res['cost_source'] = costSource
   IF costSource = 'tokens' & estimated THEN res['cost_source'] = 'estimated'
   RETURN res

::METHOD firstErrorLine PRIVATE
   USE ARG output
   remaining = output
   DO WHILE remaining \= ''
      PARSE VAR remaining line '0a'x remaining
      line = STRIP(line)
      IF line \= '' THEN RETURN LEFT(line, MIN(LENGTH(line), 200))
   END
   RETURN 'Unknown error'

::METHOD extractJsonField PRIVATE
   USE ARG json, fieldName
   marker = '"' || fieldName || '"'
   pos = POS(marker, json)
   IF pos = 0 THEN RETURN ''
   chunk = SUBSTR(json, pos + LENGTH(marker))
   PARSE VAR chunk ':' rest
   rest = STRIP(rest)
   IF LEFT(rest, 1) = '"' THEN DO
      val = ''; escaped = 0
      DO i = 2 TO LENGTH(rest)
         c = SUBSTR(rest, i, 1)
         IF escaped THEN DO
            IF c = 'n' THEN val = val || '0a'x
            ELSE IF c = 't' THEN val = val || '09'x
            ELSE val = val || c
            escaped = 0
         END
         ELSE IF c = '\' THEN escaped = 1
         ELSE IF c = '"' THEN LEAVE
         ELSE val = val || c
      END
      RETURN val
   END
   ELSE DO
      numVal = ''
      DO i = 1 TO LENGTH(rest)
         c = SUBSTR(rest, i, 1)
         IF DATATYPE(c, 'N') | c = '.' | c = '-' THEN numVal = numVal || c
         ELSE LEAVE
      END
      RETURN numVal
   END


/*====================================================================*/
/* BackoffHelper — static backoff/wait utility                         */
/*====================================================================*/
::CLASS BackoffHelper PUBLIC

/*--------------------------------------------------------------------*/
/* wait — sleep for the appropriate backoff interval                   */
/*                                                                     */
/* strategy: "fixed" | "linear" | "exponential"                       */
/* baseSec:  base wait time in seconds                                */
/* attempt:  current attempt number (1-based)                         */
/*--------------------------------------------------------------------*/
::METHOD wait CLASS
   USE ARG strategy, baseSec, attempt

   IF \DATATYPE(baseSec, 'N') THEN baseSec = 5
   IF baseSec = 0 THEN RETURN

   SELECT
      WHEN strategy = 'exponential' THEN DO
         power = 1
         DO i = 1 TO attempt - 1
            power = power * 2
         END
         waitSec = MIN(power * baseSec, 300)
      END
      WHEN strategy = 'linear' THEN
         waitSec = MIN(attempt * baseSec, 300)
      OTHERWISE  /* fixed */
         waitSec = baseSec
   END

   SAY '[backoff] Waiting' waitSec 'seconds (strategy:' strategy', attempt:' attempt')'
   ADDRESS SYSTEM 'sleep' waitSec
   RETURN
