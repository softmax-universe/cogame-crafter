## Claude-backed single-seat command. A policy is just a prompt: the game
## server composes the seat's partially observed view plus that seat's
## PLAYER_PROMPT and asks Claude what the cog does for the next twelve ticks.
##
## Credentials, in order of preference:
##   COWORLD_LLM_ENDPOINT (hosted), or local Bedrock bearer token
##   ANTHROPIC_API_KEY
##   ANTHROPIC_API_KEY_URI
## With none of them the client disables itself immediately with no network
## wait: scripted certification seats run locally, while LLM seats fail cleanly
## without substituting a scripted move.

import
  std/[json, os, strutils],
  bitworld/runtime,
  curly,
  sim_types, sim_config, prompts, driver

const
  AnthropicUrl = "https://api.anthropic.com/v1/messages"
  AnthropicVersion = "2023-06-01"
  BedrockAnthropicVersion = "bedrock-2023-05-31"
  DefaultBedrockModel* = "us.anthropic.claude-haiku-4-5-20251001-v1:0"

type
  LlmTransport* = enum
    ltNone, ltSidecar, ltBedrock, ltAnthropic

  LlmClient* = ref object
    transport*: LlmTransport
    apiKey: string
    sidecarEndpoint: string
    bedrockEndpoint: string
    bedrockModel: string
    bedrockToken: string
    model*: string
    maxOutputTokens*: int
    disabled*: bool
    throttled*: bool
      ## The provider answered 429 on this turn. Set per turn, cleared by the
      ## turn loop: retrying inside the same turn cannot succeed, so the turn
      ## stops immediately without swapping models.

  LlmError* = object of ValueError

proc resolveApiKey(): string =
  result = getEnv("ANTHROPIC_API_KEY").strip()
  if result.len > 0:
    return
  let uri = getEnv("ANTHROPIC_API_KEY_URI").strip()
  if uri.len == 0:
    return ""
  try:
    result = readCogameUri(uri, "ANTHROPIC_API_KEY_URI").strip()
  except CatchableError as error:
    echo "crafter llm: failed to fetch ANTHROPIC_API_KEY_URI: ", error.msg
    result = ""

proc bedrockModelId*(): string =
  ## Single Bedrock inference-profile model ID; BEDROCK_MODEL overrides the
  ## default. Never silently rotates to an alternate model.
  let pinned = getEnv("BEDROCK_MODEL").strip()
  if pinned.len > 0:
    return pinned
  DefaultBedrockModel

proc bedrockUrl(client: LlmClient): string =
  client.bedrockEndpoint & "/model/" & client.bedrockModel & "/invoke"

proc newLlmClient*(config: GameConfig): LlmClient =
  result = LlmClient(
    model: (if config.model.len > 0: config.model
            else: "claude-haiku-4-5-20251001"),
    maxOutputTokens: max(1, config.maxOutputTokens)
  )
  let sidecarEndpoint = getEnv("COWORLD_LLM_ENDPOINT").strip()
  if sidecarEndpoint.len > 0:
    result.transport = ltSidecar
    result.sidecarEndpoint = sidecarEndpoint.strip(chars = {'/'}, leading = false)
    result.model = getEnv("COWORLD_LLM_MODEL", "anthropic/claude-haiku-5.5")
    return
  let
    bedrockEndpoint = getEnv("AWS_ENDPOINT_URL_BEDROCK_RUNTIME").strip()
    bedrockToken = getEnv("AWS_BEARER_TOKEN_BEDROCK").strip()
  if bedrockEndpoint.len > 0 or bedrockToken.len > 0:
    let region = getEnv("AWS_REGION", getEnv("AWS_DEFAULT_REGION", "us-west-2"))
    let endpoint =
      if bedrockEndpoint.len > 0: bedrockEndpoint
      else: "https://bedrock-runtime." & region & ".amazonaws.com"
    result.transport = ltBedrock
    result.bedrockEndpoint = endpoint.strip(chars = {'/'}, leading = false)
    result.bedrockModel = bedrockModelId()
    result.model = result.bedrockModel
    result.bedrockToken = bedrockToken
    echo "crafter llm: bedrock transport, model ", result.bedrockModel
    return
  result.apiKey = resolveApiKey()
  if result.apiKey.len > 0:
    result.transport = ltAnthropic
    echo "crafter llm: anthropic transport, model ", result.model
  else:
    result.transport = ltNone
    result.disabled = true
    echo "crafter llm: no credentials — the LLM provider is unavailable"

proc requestFor*(
  client: LlmClient, system, user: string, slot: int
): tuple[url: string, headers: HttpHeaders, body: string] =
  ## One Messages-API request, shaped for whichever transport is live.
  var body = %*{
    "max_tokens": client.maxOutputTokens,
    "system": system,
    "messages": [{"role": "user", "content": user}]
  }
  var headers: HttpHeaders
  if client.transport == ltSidecar and slot >= 0:
    headers["X-Coworld-Player-Slot"] = $slot
  headers["content-type"] = "application/json"
  if client.transport == ltBedrock:
    body["anthropic_version"] = %BedrockAnthropicVersion
    if client.bedrockToken.len > 0:
      headers["authorization"] = "Bearer " & client.bedrockToken
    result.url = client.bedrockUrl()
  elif client.transport == ltSidecar:
    body["model"] = %client.model
    if client.model == "anthropic/claude-haiku-5.5":
      body["thinking"] = %*{"type": "disabled"}
      var variants = newJArray()
      var simple: seq[string]
      for kind in ActionKind:
        let repeat = repeatable(kind)
        if not repeat.ok and kind != akGoto:
          simple.add($kind)
          continue
        let fields = %*{"act": {"type": "string", "enum": [$kind]}}
        var required = @["act"]
        if kind == akGoto:
          fields["x"] = %*{"type": "integer", "minimum": 0, "maximum": WorldSize - 1}
          fields["y"] = fields["x"]
          required.add(["x", "y"])
        elif kind == akMove:
          fields["dir"] = %*{"type": "string", "enum": ["up", "down", "left", "right"]}
          required.add("dir")
        if repeat.ok:
          var counts: seq[int]
          for n in 1 .. repeat.limit: counts.add(n)
          fields["n"] = %*{"type": "integer", "enum": counts}
        variants.add(%*{"type": "object", "additionalProperties": false,
          "properties": fields, "required": required})
      variants.add(%*{"type": "object", "additionalProperties": false, "required": ["act"],
        "properties": {"act": {"type": "string", "enum": simple}}})
      let action = %*{"anyOf": variants}
      body["output_config"] = %*{"format": {"type": "json_schema", "schema": {
        "type": "object", "additionalProperties": false, "required": ["actions"],
        "properties": {"actions": {"type": "array", "items": action}, "say": {"type": "string"},
          "notes": {"type": "string"}}}}}
    headers["anthropic-version"] = AnthropicVersion
    result.url = client.sidecarEndpoint & "/v1/messages"
  else:
    body["model"] = %client.model
    ## Only the Claude 5 / Opus tiers accept an effort setting; Haiku 4.5
    ## rejects the whole request with a 400 if it is present.
    if "haiku" notin client.model and "4-5" notin client.model:
      body["output_config"] = %*{"effort": "low"}
    headers["x-api-key"] = client.apiKey
    headers["anthropic-version"] = AnthropicVersion
    result.url = AnthropicUrl
  result.headers = headers
  result.body = $body

proc textOf*(
  client: LlmClient, response: Response, error, url: string
): string =
  ## The text of one batched reply, or an LlmError describing why there is
  ## none. Auth/access failures disable the client for the rest of the episode;
  ## 429 throttling marks `client.throttled` without rotating models.
  if error.len > 0:
    raise newException(LlmError, "llm transport: " & error)
  if response.code == 401 or response.code == 403:
    ## RUNE-safe: this text becomes `fallback.detail` in the replay, and a
    ## provider body is arbitrary bytes. A byte slice can cut a codepoint in
    ## half, and truncateRunes downstream only SHORTENS — it cannot repair a
    ## broken one.
    let detail = response.body.truncateRunes(MaxFallbackDetailRunes)
    client.disabled = true
    raise newException(
      LlmError, "llm auth failed (" & $response.code & ") at " & url & ": " &
      detail)
  if response.code == 429:
    let detail = response.body.truncateRunes(MaxFallbackDetailRunes)
    client.throttled = true
    raise newException(LlmError, "llm throttled (429): " & detail)
  if response.code < 200 or response.code >= 300:
    raise newException(LlmError, "anthropic error " & $response.code & ": " &
      response.body.truncateRunes(MaxFallbackDetailRunes))
  let payload = parseJson(response.body)
  if payload{"stop_reason"}.getStr() == "refusal":
    raise newException(LlmError, "anthropic refusal")
  for contentBlock in payload["content"]:
    if contentBlock{"type"}.getStr() == "text":
      result.add(contentBlock{"text"}.getStr())
  if payload{"stop_reason"}.getStr() == "max_tokens" and '{' notin result:
    raise newException(LlmError, "reply cut off at max_tokens before any " &
      "JSON: " & result.truncateRunes(160).replace("\n", " "))

const CanonicalIntroduction = """You are one cog alone in a 64x64 wilderness. You can see a 9x9 square around
yourself and nothing else. You are hungry, thirsty and tired, and monsters come
out at night. There are 22 things you have never done, and the ONLY thing that
is scored is how many of them you do before you die."""

const Rules = """WHAT YOU GET EACH TURN
- "view": 9 rows of 9 characters, the world around you, NORTH UP. You are the @
  in the middle. Row 0 is north, the last row is south.
- "region": the whole 64x64 world you have explored, squashed 4x4 into 16x16.
  ? means you have never been there.
- "nearest": exact x,y of the closest thing of each kind you have SEEN. This is
  what you aim "goto" at.
- "agent": your x, y, facing, and your four bars: health, food, drink, energy,
  each 0 to 9. Any bar at 0 eats your health until you die.
- "achievements": what you have done and what is LEFT. The list of what is left
  is your to-do list. Work down it.

GLYPHS
  .  grass   ,  sand    ~  water    #  stone    =  cave floor   T  tree
  c  coal    i  iron    D  diamond  !  LAVA (walking into it kills you instantly)
  t  table   f  furnace p  sapling  Y  ripe plant  B  world edge
  U  cow     Z  zombie  K  skeleton ^  arrow    @  you    ?  never seen

THE TECH TREE (each step needs the one before it)
  chop a tree            -> wood
  place_table (1 wood)   -> you can now craft, but only while STANDING NEXT TO IT
  make_wood_pickaxe (1 wood)      make_wood_sword (1 wood)
  mine stone (needs wood pickaxe) -> stone
  make_stone_pickaxe (1 wood + 1 stone)   make_stone_sword (1 wood + 1 stone)
  place_furnace (1 stone)
  mine coal (wood pickaxe), mine iron (STONE pickaxe)
  make_iron_pickaxe / make_iron_sword (1 wood + 1 coal + 1 iron, needs table
    AND furnace both within one cell of you)
  mine diamond (needs IRON pickaxe)

STAYING ALIVE
  drink: face water, "do". food: kill a cow ("do" it 2-4 times) or eat a ripe
  plant. energy: "sleep". Sleeping outdoors is how cogs die - wall yourself in
  with place_stone first, or dig into a hillside and seal the hole.
  Zombies spawn at night on grass and burn up at dawn. Skeletons live in caves
  and shoot arrows down straight lines.

WHAT YOU SEND
"""

const CanonicalPlanning = """One JSON object with your actions in order. They run one per tick, in order, up to 24
ticks, then you are asked again. ANY hit you take ENDS YOUR TURN EARLY and
throws away the rest of your plan - so do not plan 24 ticks of mining with a
zombie on screen.
"""

const ActionReference = """  {"act":"goto","x":35,"y":25}   WALK THERE. Shortest path through ground you
      have already seen; it will not path through water, lava, rock or the
      unknown. It stops ON the target if you can stand there, otherwise NEXT TO
      it, FACING it - which is exactly what you want before "do".
  {"act":"move","dir":"up","n":4}  step 1..12 times (dir: up|down|left|right).
      "move" also TURNS you: moving into a wall just turns you to face it.
  {"act":"do","n":4}   use the cell you are FACING, 1..12 times: chop, mine,
      drink, or hit whatever is standing there.
  {"act":"sleep","n":12}  sleep 1..24 ticks. +1 energy a tick. A zombie that
      bites you while asleep does 5 damage, not 2.
  Single-tick primitives (no "n"):
    noop, move_left, move_right, move_up, move_down,
    place_stone, place_table, place_furnace, place_plant,
    make_wood_pickaxe, make_stone_pickaxe, make_iron_pickaxe,
    make_wood_sword, make_stone_sword, make_iron_sword.

HOW YOU ARE SCORED
"""

const CanonicalScoring = """Only the count of achievements. Surviving longer is the tie-break, and only the
tie-break. A cog that hides in a hole all episode scores almost nothing.
"""

const ReplyRules = """
REPLY FORMAT
Return one compact JSON object. Put your next actions in order in the actions array.
Use n to compress repeated steps where allowed. Omit optional say and notes unless needed.
Output only JSON, without an explanation or a Markdown fence.
Use exact canonical action names, dir in "up"|"down"|"left"|"right", x/y in 0..63.
{"actions":[{"act":"goto","x":35,"y":25},{"act":"do","n":4}]}
"""

proc systemPrompt*(selection: PromptSelection): string =
  let introduction = case selection.selectedVariant
    of pvCanonical: CanonicalIntroduction
    of pvPlain: "You are a lone cog in a 64x64 wilderness, with a view limited to a 9x9 square around you. Hunger, thirst and fatigue threaten you, and monsters appear at night. Complete as many of the 22 achievements as possible before dying; survival time breaks ties."
    of pvNumbered: "1. You are one cog alone in a 64x64 wilderness.\n2. Your current view covers only the surrounding 9x9 square.\n3. You are hungry, thirsty and tired; monsters come out at night.\n4. Complete the 22 achievements before you die. Achievement count determines your score, with survival as the tie-break."
    of pvQuestions: "Where are you? Alone as a cog in a 64x64 wilderness. What can you see? Only a 9x9 square around yourself. What threatens you? Hunger, thirst, fatigue and monsters at night. What is your objective? Complete as many of the 22 achievements as you can before death; survival breaks ties."
    of pvReordered: "Complete as many of the 22 achievements as possible before you die; surviving longer is the tie-break. You are hungry, thirsty and tired, with monsters coming out at night. As the only cog in a 64x64 wilderness, you can see just the 9x9 square around yourself."
    of pvHeldoutBriefing: "Your assignment is to control a solitary cog in a 64x64 wilderness. Your sight reaches the surrounding 9x9 square only. Manage hunger, thirst and fatigue while facing monsters at night. Pursue the 22 achievements before death: their count ranks your run, and survival time resolves ties."
    of pvHeldoutReference: "Setting: 64x64 wilderness; one cog, alone. Visibility: the surrounding 9x9 square only. Conditions: hunger, thirst, fatigue and nocturnal monsters. Objective: the greatest number of the 22 achievements before death, using survival time as the tie-break."
    of pvMixed: raise newException(ValueError, "mixed selection must resolve to a training wording")
  let planning = case selection.selectedVariant
    of pvCanonical: CanonicalPlanning
    of pvPlain: "Submit one JSON object containing an actions array. The plan executes in order, one primitive per tick, for at most 24 ticks before another request. Taking any damage immediately ends the turn and discards unfinished actions. Avoid a long mining plan while a zombie is visible.\n"
    of pvNumbered: "1. Send a single JSON object with your actions in order.\n2. Actions execute sequentially, one primitive per tick, with a 24-tick turn limit.\n3. Any incoming hit interrupts the turn and discards the remaining plan.\n4. With a zombie on screen, do not commit to 24 ticks of mining.\n"
    of pvQuestions: "How much can you plan? Send your actions in one JSON object. How do they run? In sequence, one primitive per tick, until the 24-tick limit and the next request. What if you are hit? The turn ends immediately and the rest is discarded. Should you mine for 24 ticks with a zombie visible? No.\n"
    of pvReordered: "Any hit interrupts your turn and cancels its remaining actions; avoid 24-tick mining plans with a zombie on screen. Otherwise your ordered plan runs one primitive per tick, for at most 24 ticks before you are asked again. Send your actions in a single JSON object.\n"
    of pvHeldoutBriefing: "Plan a bounded sequence: a single JSON object holds your actions in order. Execution proceeds in order at one primitive per tick, stopping for a new request after at most 24 ticks. Damage cuts the turn short and throws away unfinished work. A visible zombie makes a 24-tick mining commitment unwise.\n"
    of pvHeldoutReference: "Submission: one JSON object, actions in execution order. Execution: ordered primitives, one per tick, no more than 24 ticks per turn. Interruption: any hit ends the turn and drops the remainder. Planning hint: avoid mining for all 24 ticks while a zombie is visible.\n"
    of pvMixed: raise newException(ValueError, "mixed selection must resolve to a training wording")
  let scoring = case selection.selectedVariant
    of pvCanonical: CanonicalScoring
    of pvPlain: "Your achievement count determines your score. Longer survival only breaks ties; hiding in a hole for the entire episode earns almost nothing.\n"
    of pvNumbered: "1. Achievement count is the scoring objective.\n2. Survival time only breaks achievement ties.\n3. Hiding in a hole all episode earns almost nothing.\n"
    of pvQuestions: "What determines your score? The number of achievements. Does survival matter? Only to break ties. What if you hide in a hole all episode? You score almost nothing.\n"
    of pvReordered: "Hiding in a hole all episode scores almost nothing. Pursue achievements: their count determines the score, and survival time is only the tie-break.\n"
    of pvHeldoutBriefing: "Measure progress by achievements completed. Survival duration resolves ties and has no higher priority. Spending the episode hiding in a hole scores almost nothing.\n"
    of pvHeldoutReference: "Primary objective: achievement count. Tie-break only: survival duration. Strategic implication: an episode spent hiding in a hole scores almost nothing.\n"
    of pvMixed: raise newException(ValueError, "mixed selection must resolve to a training wording")
  introduction & "\n\n" & Rules & planning & ActionReference & scoring & "\n" & ReplyRules

proc operatorBlock*(prompt: string): string =
  ## The seat's own PLAYER_PROMPT, under a heading that tells the model how
  ## much weight it carries. Never echoed into the replay or the results.
  if prompt.len == 0:
    return ""
  "GUIDANCE FROM YOUR OPERATOR (weight it heavily, but never above the " &
    "rules):\n" &
    prompt.truncateRunes(MaxPromptRunes) & "\n\n"

proc userMessage*(operatorPrompt: string, viewJson: string): string =
  ## The user message: the operator's guidance, a blank line, then the seat's
  ## observation. The observation is built server-side (see sim_state.nim).
  operatorBlock(operatorPrompt) & viewJson
