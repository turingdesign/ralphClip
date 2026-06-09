#!/usr/bin/env rexx
/*--------------------------------------------------------------------*/
/* adapters.rex — CLI adapter layer for RalphClip                      */
/*                                                                     */
/* Normalises invocation and output parsing across all supported        */
/* runtimes: Claude Code, Mistral Vibe, Gemini CLI, Trinity,          */
/* shell scripts, ooRexx scripts, and MCP bridge (stub).              */
/*                                                                     */
/* Every adapter returns a standardised result Directory:              */
/*   result['ok']            — .true / .false                         */
/*   result['error_class']   — "transient"|"semantic"|"fatal"|.nil    */
/*   result['error_message'] — human-readable error string            */
/*   result['output']        — text output from the agent             */
/*   result['duration_ms']   — wall-clock execution time (integer)    */
/*   result['token_in']      — input token count (0 for non-AI)       */
/*   result['token_out']     — output token count (0 for non-AI)      */
/*   result['complete']      — 1 if <promise>COMPLETE</promise> found */
/*   result['cost']          — estimated cost in USD (legacy compat)  */
/*                                                                     */
/* Error classification:                                               */
/*   transient — timeout, rate limit, temporary API error → retry     */
/*   semantic  — malformed output, schema violation → retry + context */
/*   fatal     — auth failure, missing tool, unsupported → park now   */
/*--------------------------------------------------------------------*/

::CLASS AgentAdapter PUBLIC

::ATTRIBUTE runtime   GET
::ATTRIBUTE model     GET
::ATTRIBUTE workingDir GET
::ATTRIBUTE scriptPath GET
::ATTRIBUTE ticketId  GET
::ATTRIBUTE skipPermissions GET

/*--------------------------------------------------------------------*/
/* init — construct an adapter for a specific agent                    */
/*--------------------------------------------------------------------*/
::METHOD init
   EXPOSE runtime model workingDir scriptPath ticketId skipPermissions
   USE ARG runtime, model, workingDir
   /* Sanitise paths to prevent injection inside double-quoted shell args */
   workingDir = .FossilHelper~shellSafe(workingDir)
   model = .FossilHelper~shellSafe(model)
   scriptPath = ''
   ticketId = ''
   skipPermissions = 0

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

/*--------------------------------------------------------------------*/
/* run — dispatch to the correct runtime, return normalised result     */
/*--------------------------------------------------------------------*/
::METHOD run
   EXPOSE runtime
   USE ARG prompt

   /* Start timing */
   CALL TIME 'R'

   SELECT
      WHEN runtime = 'claude'       THEN result = self~runClaude(prompt)
      WHEN runtime = 'claude-code'  THEN result = self~runClaude(prompt)
      WHEN runtime = 'mistral'      THEN result = self~runMistral(prompt)
      WHEN runtime = 'mistral-vibe' THEN result = self~runMistral(prompt)
      WHEN runtime = 'gemini'       THEN result = self~runGemini(prompt)
      WHEN runtime = 'gemini-cli'   THEN result = self~runGemini(prompt)
      WHEN runtime = 'trinity'      THEN result = self~runTrinity(prompt)
      WHEN runtime = 'script'       THEN result = self~runScript(prompt)
      WHEN runtime = 'bash'         THEN result = self~runScript(prompt)
      WHEN runtime = 'rexx'         THEN result = self~runRexx(prompt)
      WHEN runtime = 'oorexx'       THEN result = self~runRexx(prompt)
      WHEN runtime = 'mcp-bridge'   THEN result = self~runMcpBridge(prompt)
      OTHERWISE DO
         result = self~makeResult(.false, 'fatal', -
                     'Unknown runtime:' runtime, '', 0, 0, 0)
         RETURN result
      END
   END

   /* Fill in duration if not already set */
   elapsed = TIME('E')
   IF \result~hasIndex('duration_ms') | result['duration_ms'] = 0 THEN
      result['duration_ms'] = TRUNC(elapsed * 1000)

   /* Universal completion check */
   IF result~hasIndex('output') THEN
      result['complete'] = (POS('<promise>COMPLETE</promise>', result['output']) > 0)
   ELSE
      result['complete'] = 0

   /* R3: in-flight check. An actuator that has dispatched an irreversible,*/
   /* long-running external action (e.g. start-print) and is now awaiting  */
   /* completion via an external event emits <promise>IN_FLIGHT</promise>  */
   /* instead of COMPLETE. The orchestrator parks the ticket in the        */
   /* durable 'in-flight' state and the reconcile phase resolves it later. */
   IF result~hasIndex('output') THEN
      result['inflight'] = (POS('<promise>IN_FLIGHT</promise>', result['output']) > 0)
   ELSE
      result['inflight'] = 0

   /* Legacy compat: populate 'success' from 'ok' */
   IF result['ok'] THEN result['success'] = 1
   ELSE result['success'] = 0

   RETURN result


/*--------------------------------------------------------------------*/
/* makeResult — construct a standardised result Directory              */
/*--------------------------------------------------------------------*/
::METHOD makeResult PRIVATE
   USE ARG ok, errorClass, errorMessage, output, durationMs, tokenIn, tokenOut
   result = .Directory~new
   result['ok']            = ok
   result['error_class']   = errorClass
   result['error_message'] = errorMessage
   result['output']        = output
   result['duration_ms']   = durationMs
   result['token_in']      = tokenIn
   result['token_out']     = tokenOut
   result['complete']      = 0
   result['inflight']      = 0
   result['cost']          = 0
   RETURN result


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
   IF LENGTH(output) < 30 & output \= '' THEN RETURN 'semantic'
   IF STRIP(output) = '' THEN RETURN 'semantic'
   RETURN ''


/*--------------------------------------------------------------------*/
/* Claude Code adapter                                                 */
/* Uses: claude -p --model <model> < prompt_file                      */
/*--------------------------------------------------------------------*/
::METHOD runClaude PRIVATE
   EXPOSE model workingDir skipPermissions
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   permFlag = ''
   IF skipPermissions THEN permFlag = '--dangerously-skip-permissions'

   cmdLine = 'cd "' || workingDir || '" &&' -
             'claude -p' -
             '--model "' || model || '"' -
             permFlag -
             '<' tmpFile -
             '2>&1'

   result = self~runCliCommand(cmdLine, tmpFile, 600)

   /* Claude reports cost and tokens in its output */
   result['cost']      = self~parseCostFromOutput(result['output'], 'cost: $')
   result['token_in']  = self~parseIntFromOutput(result['output'], 'Input tokens:')
   result['token_out'] = self~parseIntFromOutput(result['output'], 'Output tokens:')
   RETURN result


/*--------------------------------------------------------------------*/
/* Mistral Vibe adapter                                                */
/* Uses: vibe --prompt "..." --max-turns N --max-price $               */
/*--------------------------------------------------------------------*/
::METHOD runMistral PRIVATE
   EXPOSE model workingDir
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   cmdLine = 'cd "' || workingDir || '" &&' -
             'vibe --prompt-file' tmpFile -
             '--max-turns 50' -
             '--max-price 0.50' -
             '2>&1'

   result = self~runCliCommand(cmdLine, tmpFile, 300)

   result['cost'] = self~parseCostFromOutput(result['output'], 'Total cost: $')
   IF result['cost'] = 0 THEN
      result['cost'] = self~parseCostFromOutput(result['output'], 'cost: $')
   result['token_in']  = self~parseIntFromOutput(result['output'], 'Input tokens:')
   result['token_out'] = self~parseIntFromOutput(result['output'], 'Output tokens:')
   RETURN result


/*--------------------------------------------------------------------*/
/* Gemini CLI adapter                                                  */
/* Uses: gemini -p "..." --yolo                                        */
/*--------------------------------------------------------------------*/
::METHOD runGemini PRIVATE
   EXPOSE model workingDir
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   cmdLine = 'cd "' || workingDir || '" &&' -
             'gemini --yolo' -
             '<' tmpFile -
             '2>&1'

   result = self~runCliCommand(cmdLine, tmpFile, 300)

   /* Gemini doesn't report tokens — estimate from word count */
   words = WORDS(result['output'])
   result['token_out'] = TRUNC(words * 1.3)
   result['token_in']  = 0
   result['cost'] = self~estimateTokenCost(result['output'], 0.000000075)
   RETURN result


/*--------------------------------------------------------------------*/
/* Trinity (Arcee AI) adapter                                          */
/* Uses OpenRouter API via curl.                                       */
/*--------------------------------------------------------------------*/
::METHOD runTrinity PRIVATE
   EXPOSE model workingDir
   USE ARG prompt

   tmpFile = self~writeTempPrompt(prompt)

   SELECT
      WHEN model = 'trinity-mini' THEN orModel = 'arcee-ai/trinity-mini'
      WHEN model = 'trinity-large' THEN orModel = 'arcee-ai/trinity-large-preview'
      WHEN model = 'trinity-large-thinking' THEN orModel = 'arcee-ai/trinity-large-thinking'
      OTHERWISE orModel = 'arcee-ai/' || model
   END

   cmdLine = 'cd "' || workingDir || '" &&' -
      'printf "header = \\"Authorization: Bearer %s\\"" "$OPENROUTER_API_KEY"' -
      '>' tmpFile'.hdr &&' -
      'curl -s https://openrouter.ai/api/v1/chat/completions' -
      '-K' tmpFile'.hdr' -
      '-H "Content-Type: application/json"' -
      '-d "$(jq -n --arg model "' || orModel || '"' -
      '--rawfile prompt' tmpFile -
      "'{model: $model, messages: [{role: ""user"", content: $prompt}], max_tokens: 16000}')" -
      '2>&1; rm -f' tmpFile'.hdr'

   cmdLine = 'timeout 600' cmdLine

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')

   rawOutput = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)

   output = self~extractJsonField(rawOutput, 'content')
   IF output = '' THEN output = rawOutput

   tokenOut = self~extractJsonField(rawOutput, 'completion_tokens')
   tokenIn  = self~extractJsonField(rawOutput, 'prompt_tokens')
   IF \DATATYPE(tokenOut, 'W') THEN tokenOut = 0
   IF \DATATYPE(tokenIn, 'W') THEN tokenIn = 0

   SELECT
      WHEN POS('mini', model) > 0 THEN
         cost = FORMAT(tokenIn * 0.000000045 + tokenOut * 0.00000015,, 6)
      OTHERWISE
         cost = FORMAT(tokenIn * 0.0000005 + tokenOut * 0.0000009,, 6)
   END

   apiError = self~extractJsonField(rawOutput, 'error')

   IF shellRc = 0 & apiError = '' THEN DO
      semantic = self~classifyOutputQuality(output)
      IF semantic \= '' THEN
         result = self~makeResult(.false, 'semantic', -
                     'Suspiciously short or empty output', output, -
                     durationMs, tokenIn, tokenOut)
      ELSE
         result = self~makeResult(.true, .nil, '', output, -
                     durationMs, tokenIn, tokenOut)
   END
   ELSE DO
      IF apiError \= '' THEN DO
         errClass = self~classifyShellError(0, apiError)
         result = self~makeResult(.false, errClass, apiError, rawOutput, -
                     durationMs, tokenIn, tokenOut)
      END
      ELSE DO
         errClass = self~classifyShellError(shellRc, rawOutput)
         errMsg = self~firstErrorLine(rawOutput)
         result = self~makeResult(.false, errClass, errMsg, rawOutput, -
                     durationMs, tokenIn, tokenOut)
      END
   END

   result['cost'] = cost
   CALL SysFileDelete tmpFile
   RETURN result


/*--------------------------------------------------------------------*/
/* Shell script adapter                                                */
/* Runs: bash <script> with env vars set                               */
/*--------------------------------------------------------------------*/
::METHOD runScript PRIVATE
   EXPOSE workingDir scriptPath ticketId
   USE ARG prompt

   CALL VALUE 'RALPHCLIP_WORKING_DIR', workingDir, 'ENVIRONMENT'
   CALL VALUE 'RALPHCLIP_TICKET_ID', ticketId, 'ENVIRONMENT'

   cmdLine = 'cd "' || workingDir || '" && bash "' || scriptPath || '" 2>&1'
   cmdLine = 'timeout 120' cmdLine

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')

   output = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)

   IF shellRc = 0 THEN
      result = self~makeResult(.true, .nil, '', output, durationMs, 0, 0)
   ELSE DO
      errClass = self~classifyShellError(shellRc, output)
      errMsg = self~firstErrorLine(output)
      result = self~makeResult(.false, errClass, errMsg, output, durationMs, 0, 0)
   END

   result['cost'] = 0
   RETURN result


/*--------------------------------------------------------------------*/
/* ooRexx script adapter                                               */
/* Runs: rexx <script> with env vars set                               */
/*--------------------------------------------------------------------*/
::METHOD runRexx PRIVATE
   EXPOSE workingDir scriptPath ticketId
   USE ARG prompt

   CALL VALUE 'RALPHCLIP_WORKING_DIR', workingDir, 'ENVIRONMENT'
   CALL VALUE 'RALPHCLIP_TICKET_ID', ticketId, 'ENVIRONMENT'
   CALL VALUE 'RALPHCLIP_PROMPT', prompt, 'ENVIRONMENT'

   cmdLine = 'cd "' || workingDir || '" && rexx "' || scriptPath || '" 2>&1'
   cmdLine = 'timeout 120' cmdLine

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')

   output = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)

   IF shellRc = 0 THEN
      result = self~makeResult(.true, .nil, '', output, durationMs, 0, 0)
   ELSE DO
      errClass = self~classifyShellError(shellRc, output)
      errMsg = self~firstErrorLine(output)
      result = self~makeResult(.false, errClass, errMsg, output, durationMs, 0, 0)
   END

   result['cost'] = 0
   RETURN result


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

   result = self~makeResult(.false, 'fatal', -
               'MCP bridge not yet connected', -
               'MCP dry run: request logged to' dryRunFile, -
               0, 0, 0)
   result['cost'] = 0
   RETURN result


/*--------------------------------------------------------------------*/
/* Utility methods                                                     */
/*--------------------------------------------------------------------*/

/*--------------------------------------------------------------------*/
/* runCliCommand — shared template for all CLI-based adapters          */
/*                                                                     */
/* Handles: temp file lifecycle, timing, output collection, error      */
/* classification, semantic quality check, and result construction.    */
/*                                                                     */
/* Arguments:                                                          */
/*   cmdLine    — the shell command to execute (without timeout)       */
/*   tmpFile    — temp file to clean up after execution                */
/*   timeoutSec — hard kill timeout in seconds                        */
/*                                                                     */
/* Returns: standardised result Directory with ok, output, duration,   */
/*          error_class, error_message, token_in, token_out, cost.     */
/*          Caller should override token_in/token_out/cost if the      */
/*          adapter can parse them from the output.                    */
/*--------------------------------------------------------------------*/
::METHOD runCliCommand PRIVATE
   USE ARG cmdLine, tmpFile, timeoutSec

   IF \DATATYPE(timeoutSec, 'W') THEN timeoutSec = 300
   cmdLine = 'timeout' timeoutSec cmdLine

   CALL TIME 'R'
   ADDRESS SYSTEM cmdLine WITH OUTPUT STEM out.
   shellRc = RC
   elapsed = TIME('E')

   output = self~stemToString(out.)
   durationMs = TRUNC(elapsed * 1000)

   IF shellRc = 0 THEN DO
      semantic = self~classifyOutputQuality(output)
      IF semantic \= '' THEN
         result = self~makeResult(.false, 'semantic', -
                     'Suspiciously short or empty output', output, -
                     durationMs, 0, 0)
      ELSE
         result = self~makeResult(.true, .nil, '', output, -
                     durationMs, 0, 0)
   END
   ELSE DO
      errClass = self~classifyShellError(shellRc, output)
      errMsg = self~firstErrorLine(output)
      result = self~makeResult(.false, errClass, errMsg, output, -
                  durationMs, 0, 0)
   END

   result['cost'] = 0
   CALL SysFileDelete tmpFile
   RETURN result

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

::METHOD parseCostFromOutput PRIVATE
   USE ARG output, marker
   costPos = LASTPOS(marker, output)
   IF costPos = 0 THEN RETURN 0
   chunk = SUBSTR(output, costPos + LENGTH(marker))
   PARSE VAR chunk cost .
   cleanCost = ''
   DO i = 1 TO LENGTH(cost)
      c = SUBSTR(cost, i, 1)
      IF DATATYPE(c, 'N') | c = '.' THEN cleanCost = cleanCost || c
      ELSE LEAVE
   END
   IF DATATYPE(cleanCost, 'N') THEN RETURN cleanCost
   RETURN 0

::METHOD parseIntFromOutput PRIVATE
   USE ARG output, marker
   pos = POS(marker, output)
   IF pos = 0 THEN RETURN 0
   chunk = SUBSTR(output, pos + LENGTH(marker))
   PARSE VAR chunk val .
   val = STRIP(val)
   IF DATATYPE(val, 'W') THEN RETURN val
   RETURN 0

::METHOD estimateTokenCost PRIVATE
   USE ARG output, costPerToken
   words = WORDS(output)
   tokens = TRUNC(words * 1.3)
   RETURN FORMAT(tokens * costPerToken,, 6)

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
