## Claude-backed decision making for Escrow. Each seat's policy is just a
## prompt: the game server composes the seat's view (its booth, the whole
## public floor, the escrow board, the ledger, the messages, its notes)
## plus that seat's prompt and asks Claude what it gives, offers, signs
## and says.
##
## Decisions within a turn are simultaneous by rule, so the pending model
## requests go out as ONE parallel batch (curly.makeRequests) with one model
## turn per seat; any invalid or unavailable reply immediately reports a
## decision failure so the server terminates the unfinished episode unscored
## rather than running corrective resamples or substituting a scripted move.
##
## Credentials, in order of preference:
##   COWORLD_LLM_ENDPOINT            - hosted sidecar
##   Bedrock bearer token            - local play
##   ANTHROPIC_API_KEY                - the key itself
##   ANTHROPIC_API_KEY_URI            - a URI holding the key
## Scripted bots (`trader` and `hoarder`) are explicit fieldable policies
## selected by `PLAYER_SCRIPTED`; prompt seats never fall back to them.

import
  std/[algorithm, json, monotimes, os, strutils, times, unicode],
  bitworld/runtime,
  curly,
  sim, prompts, training_capture
export prompts

const
  AnthropicUrl = "https://api.anthropic.com/v1/messages"
  AnthropicVersion = "2023-06-01"
  BedrockAnthropicVersion = "bedrock-2023-05-31"
  ## Turns of public ledger a seat is shown.
  LedgerTurns = 6

type
  TraderParams* = object
    ## The `trader` baseline's tunable knobs, in one place so the grid
    ## harness (`tools/tune_baseline.nim`) can sweep them through the very
    ## code the game runs. Defaults live in `DefaultTraderParams` below;
    ## the sweep that chose them is recorded in `docs/tuning.md`.
    housePrice*: array[Good, int]
      ## The house price table used to value a bundle.
    tradeUnits*: int
      ## Units the baseline puts on the table in one contract.
    needFills*: int
      ## Copies of its own commission the baseline reserves before it
      ## calls a good surplus.

  ScriptKind* = enum
    skNone = "none"
    skTrader = "trader"
    skHoarder = "hoarder"

  Decision* = Move

  DecisionFailureKind* = enum
    dfNone = ""
    dfInfra = "infra"
    dfRejected = "rejected"
    dfMissing = "missing"

  LlmInfraError* = object of EscrowError

  SeatDecision* = object
    ## One seat's decision for a turn, carrying whether a genuine scripted
    ## baseline produced it or whether decision-making failed (infra, rejected,
    ## or missing). Failed decisions are never substituted with fake moves.
    move*: Decision
    scripted*: bool
    failed*: bool
    failureKind*: DecisionFailureKind
    failureReason*: string

  SignPick = tuple[gain: int, index: int]

  LlmTransport = enum
    ltNone, ltSidecar, ltBedrock, ltAnthropic

  LlmClient* = ref object
    curl: Curly
    transport: LlmTransport
    apiKey: string          ## anthropic transport
    sidecarEndpoint: string
    bedrockEndpoint: string ## local Bedrock transport
    bedrockModelId: string  ## single configured Bedrock model id (no fallback)
    bedrockToken: string
    model: string         ## direct-Anthropic or sidecar model id
    maxOutputTokens: int
    timeoutSeconds: int
    disabled*: bool   ## true once credentials are known-unavailable

proc parseScriptKind*(text: string): ScriptKind =
  ## PLAYER_SCRIPTED values: "trader" plays the trading baseline, "hoarder"
  ## the autarky foil, anything else none.
  case text.strip().toLowerAscii()
  of "trader": skTrader
  of "hoarder": skHoarder
  else: skNone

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
    echo "escrow llm: failed to fetch ANTHROPIC_API_KEY_URI: ", error.msg
    result = ""

const
  DefaultBedrockModel* = "us.anthropic.claude-haiku-4-5-20251001-v1:0"

proc bedrockModelId(): string =
  ## Single Bedrock inference-profile id. BEDROCK_MODEL overrides the
  ## default; there is no alternate-model fallback rotation.
  let pinned = getEnv("BEDROCK_MODEL").strip()
  if pinned.len > 0:
    return pinned
  DefaultBedrockModel

proc bedrockUrl(client: LlmClient): string =
  client.bedrockEndpoint & "/model/" & client.bedrockModelId & "/invoke"

proc newLlmClient*(config: GameConfig): LlmClient =
  result = LlmClient(
    model: config.model,
    maxOutputTokens: config.maxOutputTokens,
    timeoutSeconds: config.llmTimeoutSeconds
  )
  let sidecarEndpoint = getEnv("COWORLD_LLM_ENDPOINT").strip()
  if sidecarEndpoint.len > 0:
    result.transport = ltSidecar
    result.sidecarEndpoint = sidecarEndpoint.strip(chars = {'/'}, leading = false)
    result.model = getEnv("COWORLD_LLM_MODEL", "anthropic/claude-haiku-5.5")
    result.curl = newCurly()
    return
  let bedrockEndpoint = getEnv("AWS_ENDPOINT_URL_BEDROCK_RUNTIME").strip()
  let bedrockToken = getEnv("AWS_BEARER_TOKEN_BEDROCK").strip()
  if bedrockEndpoint.len > 0 or bedrockToken.len > 0:
    let region = getEnv("AWS_REGION",
      getEnv("AWS_DEFAULT_REGION", "us-west-2"))
    let endpoint =
      if bedrockEndpoint.len > 0: bedrockEndpoint
      else: "https://bedrock-runtime." & region & ".amazonaws.com"
    result.transport = ltBedrock
    result.bedrockEndpoint = endpoint.strip(chars = {'/'}, leading = false)
    result.bedrockModelId = bedrockModelId()
    result.bedrockToken = bedrockToken
    result.curl = newCurly()
    echo "escrow llm: bedrock transport, model ",
      result.bedrockModelId,
      ", url ", result.bedrockUrl
    return
  result.apiKey = resolveApiKey()
  if result.apiKey.len > 0:
    result.transport = ltAnthropic
    result.curl = newCurly()
    echo "escrow llm: anthropic transport, model ", result.model
  else:
    result.transport = ltNone
    result.disabled = true
    echo "escrow llm: no LLM credentials; prompt seats cannot decide without a model transport"

# ---- Scripted baselines -----------------------------------------------------

const
  ## TUNED, NOT GUESSED. `tools/tune_baseline.nim` sweeps these knobs —
  ## tradeUnits x needFills x a flat goods price — over a fixed seed set,
  ## playing whole all-scripted episodes through this very module, and
  ## ranks the cells by hearts minted against the autarky floor. The grid
  ## it printed, and the reasoning that picked this cell, are recorded in
  ## `docs/tuning.md`; CI re-runs a bounded slice of that sweep and fails
  ## if these values stop being its argmax.
  ##
  ## tradeUnits 6 / needFills 3 is the argmax of units 2..12 x fills 1..6:
  ## 1074 hearts minted a seed against the 474-heart hoarder floor (2.27x),
  ## and the best trader edge in a 3-trader/1-hoarder mix too (180.4 vs
  ## 132.8 hearts). The guessed 4/2 it replaces minted 834 (1.76x).
  ##
  ## The price table is flat across the three goods, which is what makes an
  ## equal-count swap exactly fair and an unequal one obviously not; hearts
  ## are priced at 1 so score is never a cheap input. Price is the one knob
  ## the sweep cannot separate — every price column of the grid is
  ## identical, because a baseline contract is always an equal-count swap
  ## of two goods, so a flat table values it at zero gain whatever the
  ## level. It bites only on a MODEL's asymmetric offer, which the sweep,
  ## being all-scripted, never produces.
  DefaultTraderParams* = TraderParams(
    housePrice: [gOre: 3, gGrain: 3, gTimber: 3, gHearts: 1],
    tradeUnits: 6,
    needFills: 3)

proc bundleValue*(bundle: Bundle,
    params: TraderParams = DefaultTraderParams): int =
  for good in Good:
    result += bundle[good] * params.housePrice[good]

proc twoFillNeed*(sim: Sim, seat: int,
    params: TraderParams = DefaultTraderParams): Bundle =
  for good in Good:
    result[good] = params.needFills * Commission[sim.profileOf[seat]][good]

proc byGain(a, b: SignPick): int =
  ## Best value first; contract-id order breaks every tie, so the bot is
  ## fully deterministic.
  if a.gain != b.gain: b.gain - a.gain else: a.index - b.index

proc traderAction*(sim: Sim, seat: int,
    params: TraderParams = DefaultTraderParams): Decision =
  ## The sensible partner, and the universal fallback. Deterministic, and
  ## legal BY CONSTRUCTION: it only signs offers addressed to it that it
  ## can pay, and it only posts an offer when both it and the addressee
  ## hold zero live contracts — which bounds the live count below MaxLive
  ## no matter what the other three seats do in the same turn.
  var stock = sim.seats[seat].stock

  ## Sign: best-valued affordable offers addressed to us, up to MaxSigns.
  var candidates: seq[SignPick]
  for index, contract in sim.contracts:
    if contract.status != csOffered or contract.acceptor != seat:
      continue
    if contract.postedTurn != sim.turn - 1:
      continue
    if contract.thenPay notin {poSwap, poAcceptor}:
      continue
    var received = contract.lock
    if contract.thenPay == poAcceptor:
      for good in Good:
        received[good] += contract.ask[good]
    let gain = bundleValue(received, params) -
      bundleValue(contract.ask, params)
    if gain < 0:
      continue
    candidates.add((gain: gain, index: index))
  candidates.sort(byGain)
  for candidate in candidates:
    if result.signs.len >= MaxSigns:
      break
    let ask = sim.contracts[candidate.index].ask
    var affordable = true
    for good in Good:
      if stock[good] < ask[good]:
        affordable = false
    if not affordable:
      continue
    for good in Good:
      stock[good] -= ask[good]
    result.signs.add(sim.contracts[candidate.index].id)

  ## Offer: our largest surplus for our largest deficit, priced 1:1 at the
  ## house table. Hearts are never the surplus — spending the score to buy
  ## inputs is a strategy, not a baseline.
  if sim.turn + 1 > sim.config.turns - 1:
    return
  if sim.liveContracts(seat) != 0:
    return
  let need = sim.twoFillNeed(seat, params)
  var surplus = gOre
  var surplusExcess = 0
  var deficit = gOre
  var deficitShort = 0
  for good in [gOre, gGrain, gTimber]:
    let excess = stock[good] - need[good]
    if excess > surplusExcess:
      surplusExcess = excess
      surplus = good
    let short = need[good] - stock[good]
    if short > deficitShort:
      deficitShort = short
      deficit = good
  if surplusExcess <= 0 or deficitShort <= 0:
    return
  var target = -1
  var bestStock = 0
  for other in 0 ..< Seats:
    if other == seat or sim.liveContracts(other) != 0:
      continue
    if sim.seats[other].stock[deficit] > bestStock:
      bestStock = sim.seats[other].stock[deficit]
      target = other
  if target < 0:
    return
  let units = min(params.tradeUnits, surplusExcess)
  var lock: Bundle
  lock[surplus] = units
  var ask: Bundle
  ask[deficit] = units
  result.offer = @[
    "OFFER " & sim.names[target],
    "LOCK " & renderBundle(lock),
    "ASK " & renderBundle(ask),
    "DUE " & $(sim.turn + 1),
    "IF ALWAYS",
    "THEN SWAP",
    "ELSE KEEP"
  ].join("\n")

proc scriptedAction*(sim: Sim, seat: int, kind: ScriptKind,
    params: TraderParams = DefaultTraderParams): Decision =
  ## Rule-based baseline for `seat`. Always legal; never talks or notes.
  ## `hoarder` produces, fills commissions and does nothing else — the
  ## autarky floor any trading policy has to beat.
  case kind
  of skHoarder: Decision()
  else: traderAction(sim, seat, params)

# ---- Prompt building --------------------------------------------------------

proc goodsLine(bundle: Bundle): string =
  $bundle[gOre] & " ore, " & $bundle[gGrain] & " grain, " &
    $bundle[gTimber] & " timber"

proc floorTable(sim: Sim): string =
  var lines: seq[string]
  lines.add("cog | profile | produces/turn | commission (consumes -> pays) | " &
    "free ore/grain/timber | free hearts | escrowed ore/grain/timber/hearts")
  for seat in 0 ..< Seats:
    let profile = sim.profileOf[seat]
    let state = sim.seats[seat]
    lines.add(sim.names[seat] & " | " & $profile & " | " &
      goodsLine(Production[profile]) & " | " &
      renderBundle(Commission[profile]) & " -> " &
      $CommissionPay[profile] & " hearts | " &
      $state.stock[gOre] & "/" & $state.stock[gGrain] & "/" &
      $state.stock[gTimber] & " | " & $state.stock[gHearts] & " | " &
      $state.escrowed[gOre] & "/" & $state.escrowed[gGrain] & "/" &
      $state.escrowed[gTimber] & "/" & $state.escrowed[gHearts])
  lines.join("\n")

proc escrowBoard(sim: Sim): string =
  var lines: seq[string]
  for contract in sim.contracts:
    if contract.status notin {csOffered, csSigned}:
      continue
    lines.add(contract.id & " [" & $contract.status & "] " &
      sim.names[contract.proposer] & " -> " & sim.names[contract.acceptor] &
      ": LOCK " & renderBundle(contract.lock) & " / ASK " &
      renderBundle(contract.ask) & " / DUE " & $contract.due & " (in " &
      $(contract.due - sim.turn) & ") / IF " &
      renderCondition(sim, contract.cond) & " / THEN " & $contract.thenPay &
      " / ELSE " & $contract.elsePay)
  if lines.len == 0:
    return "(the board is empty)"
  lines.join("\n")

proc describeEvent(sim: Sim, event: GameEvent): string =
  let who =
    if event.seat >= 0 and event.seat < Seats: sim.names[event.seat] else: "?"
  case event.kind
  of evOffer:
    who & " offers " & event.id & " to " &
      (if event.target >= 0: sim.names[event.target] else: "?") & ": LOCK " &
      renderBundle(event.lock) & " for ASK " & renderBundle(event.ask) &
      ", due turn " & $event.due & ", IF " & event.cond & " THEN " &
      $event.thenPay & " ELSE " & $event.elsePay
  of evSign:
    if event.ok: who & " signs " & event.id & " — escrow sealed"
    else: who & " fails to sign " & event.id & " (" & event.text & ")"
  of evGive:
    if event.ok:
      who & " gives " & (if event.target >= 0: sim.names[event.target] else: "?") &
        " " & $event.n & " " & ($event.good).toLowerAscii()
    else:
      who & " fails to give (" & event.text & ")"
  of evReject:
    who & "'s offer was refused: " & event.text
  of evExpire:
    event.id & " expires unsigned — the stake goes back to " & who
  of evSettle:
    var legs: seq[string]
    for leg in event.legs:
      legs.add(sim.names[leg.to] & " +" & $leg.n & " " &
        ($leg.good).toLowerAscii())
    event.id & " settles: " & event.cond & " -> " &
      (if event.branch == "horizon": "HORIZON"
       elif event.held: "TRUE" else: "FALSE") & " -> " & $event.payout &
      (if legs.len > 0: " (" & legs.join(", ") & ")" else: "")
  of evFill:
    who & " fills " & $event.n & " commission" &
      (if event.n == 1: "" else: "s") & " (+" & $event.hearts & " hearts)"
  else:
    ""

proc ledger(sim: Sim): string =
  var lines: seq[string]
  var lastTurn = -2
  for event in sim.events:
    if event.turn < sim.turn - LedgerTurns:
      continue
    let text = sim.describeEvent(event)
    if text.len == 0:
      continue
    if event.turn != lastTurn:
      lines.add("-- turn " & $event.turn)
      lastTurn = event.turn
    lines.add("  " & text)
  if lines.len == 0:
    return "(nothing has happened yet)"
  lines.join("\n")

proc heardBlock(sim: Sim, seat: int): string =
  if not sim.config.talk:
    return ""
  var lines: seq[string]
  for other in 0 ..< Seats:
    if other != seat and sim.heard[other].len > 0:
      lines.add(sim.names[other] & " said: \"" & sim.heard[other] & "\"")
  "WHAT THE FLOOR SAID LAST TURN (public, non-binding):\n" &
    (if lines.len > 0: lines.join("\n") else: "(nobody spoke)") & "\n\n"

proc signableBlock*(sim: Sim, seat: int): string =
  ## The sign decision, precomputed. An id is on this list exactly when
  ## `sim.validateMove` would accept a SIGN of it — same status, same
  ## addressee, same free-stock arithmetic — and the entry says outright
  ## whether the seat can pay the ASK. Signing an offer addressed to
  ## somebody else was 22 of round 9's 35 rejected replies, and it is not
  ## a judgement call: it is a lookup the observation can do for the model.
  var lines: seq[string]
  for contract in sim.contracts:
    if contract.status != csOffered or contract.acceptor != seat:
      continue
    if contract.postedTurn != sim.turn - 1:
      continue
    var short: seq[string]
    for good in Good:
      if contract.ask[good] > sim.seats[seat].stock[good]:
        short.add("it asks " & $contract.ask[good] & " " & $good &
          " and you hold " & $sim.seats[seat].stock[good] & " free")
    lines.add("  " & contract.id & " from " & sim.names[contract.proposer] &
      ": you pay " & renderBundle(contract.ask) & ", " &
      sim.names[contract.proposer] & " has locked " &
      renderBundle(contract.lock) & ", IF " &
      renderCondition(sim, contract.cond) & " THEN " & $contract.thenPay &
      " ELSE " & $contract.elsePay & ", due turn " & $contract.due & " — " &
      (if short.len == 0: "AFFORDABLE"
       else: "NOT AFFORDABLE (" & short.join("; ") & ")"))
  result = "SIGNABLE NOW (offers addressed to YOU, posted last turn — you " &
    "may SIGN only ids from this list, exactly as written here; every " &
    "other contract on the board belongs to other cogs and signing one is " &
    "rejected):\n"
  if lines.len == 0:
    result.add("  (none this turn — omit \"sign\")\n")
  else:
    result.add(lines.join("\n") & "\n")

proc openOffersLine*(sim: Sim, seat: int): string =
  ## The other half of the mistake: your own offer is on the board with
  ## your alias on it, and you cannot sign it.
  var mine: seq[string]
  for contract in sim.contracts:
    if contract.status == csOffered and contract.proposer == seat:
      mine.add(contract.id)
  "YOUR OPEN OFFERS (posted by you — you cannot sign your own): " &
    (if mine.len == 0: "(none)" else: mine.join(", ")) & "\n"

proc spendableLine*(sim: Sim, seat: int): string =
  ## Free stock, spelled out good by good, as the starting point of the
  ## subtraction every legal reply has to do.
  var parts: seq[string]
  for good in Good:
    parts.add($good & " " & $sim.seats[seat].stock[good])
  "SPENDABLE THIS TURN: " & parts.join(", ") & " (this is FREE stock and " &
    "already includes this turn's production; subtract anything you give, " &
    "lock or pay in THIS reply before you commit to the next thing)\n"

proc systemPrompt*(sim: Sim, seat: int, selection: PromptSelection): string =
  let economy = case selection.selectedVariant
    of pvCanonical: "- Every turn you produce your profile's goods automatically, and at the end\n  of the turn you automatically fill up to 2 copies of your commission from\n  free stock (goods in, hearts out). Filling commissions is the ONLY source\n  of new hearts. Everything else moves hearts between cogs.\n- Your SCORE is your free hearts at the horizon. HIGHER IS BETTER. Leftover\n  goods are worth NOTHING, so convert before the end.\n- Comparative advantage is the whole game: your own bulk good is useless to\n  your own commission and is exactly what somebody else needs. The implied\n  price band is 2.0-2.5 hearts per unit.\n"
    of pvPlain: "- Your profile automatically produces goods each turn. At turn end, up to two commissions consume free stock and pay hearts. Only commissions create new hearts; other transactions transfer them between cogs.\n- Maximize free hearts at the horizon. Leftover goods are worthless, so convert them before the end.\n- Trade on comparative advantage: your bulk good is useless for your own commission but useful to another cog. The implied price band is 2.0-2.5 hearts per unit.\n"
    of pvNumbered: "- Production: your profile supplies goods automatically each turn.\n- Conversion: at turn end, up to two commissions consume free stock for hearts; this is the only source of new hearts. All other heart movements are transfers.\n- Objective: highest free hearts at the horizon; leftover goods have no value, so convert before then.\n- Trade logic: your bulk good cannot serve your own commission but another cog needs it. Implied price: 2.0-2.5 hearts per unit.\n"
    of pvQuestions: "- Where do goods come from? Your profile produces automatically each turn. Where do new hearts come from? Only commissions: up to two fill from free stock at turn end. Other heart movements are transfers.\n- What scores? Free hearts at the horizon; higher is better and leftover goods are worthless, so convert before the end.\n- Why trade? Your bulk good is useless to your own commission but exactly what another cog needs. The implied price band is 2.0-2.5 hearts per unit.\n"
    of pvReordered: "- Finish with the most free hearts; goods left at the horizon are worthless, so convert before the end.\n- Your profile produces goods automatically each turn, and up to two commissions automatically consume free stock for hearts at turn end. Only those commissions create hearts; all other movements transfer them.\n- Use comparative advantage: your bulk good serves someone else's commission, not yours. The implied price band is 2.0-2.5 hearts per unit.\n"
    of pvHeldoutBriefing: "- Build your score through trade and conversion. Profile production supplies goods automatically each turn; at turn end, up to two commissions exchange free goods for hearts. They alone create new hearts; everything else transfers existing hearts.\n- Ranking uses free hearts at the horizon, highest first. Convert goods before then because leftovers have no value.\n- Your own bulk good is useless to your commission but needed by another cog. This comparative advantage implies a 2.0-2.5 hearts-per-unit price band.\n"
    of pvHeldoutReference: "- Automatic supply: profile goods each turn. Automatic conversion: at most two commissions from free stock at turn end. New-heart source: commissions only; all other heart movements are transfers.\n- Score: free hearts at the horizon, higher wins. Leftover goods: zero value; convert before the end.\n- Comparative advantage: your bulk good is useless for your own commission and useful to another cog's. Implied price band: 2.0-2.5 hearts per unit.\n"
    of pvMixed: raise newException(ValueError, "mixed selection must resolve to a training wording")
  let funding = case selection.selectedVariant
    of pvCanonical: "- CONTRACTS ARE PRE-FUNDED, SO BREACH IS IMPOSSIBLE. Posting an offer moves\n  your LOCK bundle out of your free stock into escrow immediately; signing\n  moves the acceptor's ASK bundle into escrow. Settlement only redistributes\n  what is already locked. Escrowed stock cannot be given away, cannot fill a\n  commission, and DOES NOT COUNT toward a HOLDS condition - that is the\n  loophole: locking your own stock in an unrelated contract makes someone's\n  \"HOLDS you 6 TIMBER\" clause read false.\n"
    of pvPlain: "- Contracts are fully funded in advance, making breach impossible. Posting removes the proposer's LOCK from free stock into escrow; signing removes the acceptor's ASK. Settlement distributes only those locked assets. Escrow cannot be given away, fill commissions, or satisfy HOLDS. Locking stock in an unrelated contract can therefore make a clause such as \"HOLDS you 6 TIMBER\" false.\n"
    of pvNumbered: "- Contract funding: (1) posting escrows the proposer's LOCK, (2) signing escrows the acceptor's ASK, (3) settlement only reallocates what is locked. Breach is mechanically impossible. Escrow is unavailable for gifts, commissions, and HOLDS checks. Thus an unrelated lock can make \"HOLDS you 6 TIMBER\" false.\n"
    of pvQuestions: "- Can a signer later refuse payment? No: contracts are pre-funded. What is locked? Posting removes LOCK from the proposer, and signing removes ASK from the acceptor. What settles? Only existing escrow. Can escrow be gifted, commissioned, or counted by HOLDS? No. What loophole follows? Locking your stock elsewhere can make \"HOLDS you 6 TIMBER\" false.\n"
    of pvReordered: "- HOLDS ignores escrow: locking your stock in an unrelated contract can make \"HOLDS you 6 TIMBER\" false. Locked stock also cannot be given away or used for commissions. Contracts cannot be breached because posting escrows the proposer's LOCK and signing escrows the acceptor's ASK; settlement only redistributes these pre-funded assets.\n"
    of pvHeldoutBriefing: "- Treat escrow as committed assets. An offer immediately moves the proposer's LOCK out of free stock; a signature moves the acceptor's ASK. Settlement reallocates only that funding, so breach is impossible. Locked assets cannot fund gifts or commissions and do not count for HOLDS. An unrelated contract can lock away enough stock to make \"HOLDS you 6 TIMBER\" false.\n"
    of pvHeldoutReference: "- Funding invariant: all contracts are pre-funded, so breach is impossible. On posting: proposer LOCK enters escrow. On signing: acceptor ASK enters escrow. On settlement: only locked assets are redistributed. Escrow exclusions: gifts, commissions, and HOLDS. Consequence: an unrelated lock can falsify \"HOLDS you 6 TIMBER\".\n"
    of pvMixed: raise newException(ValueError, "mixed selection must resolve to a training wording")
  let profile = sim.profileOf[seat]
  result = selection.introduction(sim.names[seat], ($profile).toUpperAscii()) & " Three goods " &
    "(ORE, GRAIN, TIMBER), one currency (HEARTS), and a contract language " &
    "the game itself executes.\n"
  result.add("""
Rules:
""" & economy & """- The floor is OPEN OUTCRY. Every cog's profile, free stock, escrowed stock
  and every live contract is public. Nothing is hidden except other cogs'
  private notes.
- A turn resolves in this order: (1) production, (2) everyone decides at the
  same time, (3) signings, (4) gives, (5) new offers registered, (6) offers
  posted last turn expire, (7) contracts due this turn settle, (8)
  commissions fill, (9) tally.
""" & funding & """- An offer lives exactly one turn: posted on turn t, signable only on t+1,
  then it expires and the stake comes back.
- Your turn view carries a SIGNABLE NOW list: the contract ids you may sign
  this turn, already checked against the rules for you, each marked
  AFFORDABLE or NOT AFFORDABLE. SIGN only ids from that list, exactly as
  they are written there; if it is empty, sign nothing. Every other id on
  the board is addressed to another cog or was posted by you, and signing
  it is rejected.

THE CONTRACT LANGUAGE - exactly seven lines, in this order, at most """ &
    $MaxOfferChars & """ characters:
  OFFER <cog>
  LOCK  <bundle>
  ASK   <bundle>
  DUE   <turn>
  IF    <condition>
  THEN  <payout>
  ELSE  <payout>
  <bundle>    = NOTHING, or 1-3 terms like "5 ORE" or "5 ORE + 12 HEARTS"
                (each count 1-""" & $MaxUnits & """, each good at most once)
  <condition> = ALWAYS | [NOT] HOLDS <cog> <n> <good> | [NOT] PAID <cog> <n> <good>
  <payout>    = SWAP (each side takes the other's escrow) | KEEP (each takes
                its own back) | PROPOSER (proposer takes both) | ACCEPTOR
                (acceptor takes both)
  HOLDS reads FREE stock at settlement. PAID counts units handed over by open
  `give` to the other party since the contract was signed, and may only name
  one of the two parties.
  DUE must be between the next turn and """ & $DueWindow & """ turns ahead,
  and before the horizon. You may be party to at most """ & $MaxLive & """
  live contracts (offered or signed, either role).

WORKED EXAMPLES (one statement per line in your reply, separated by \n):
  A funded sale, settled next turn:
    OFFER Gizmo / LOCK 5 ORE / ASK 12 HEARTS / DUE 8 / IF ALWAYS / THEN SWAP / ELSE KEEP
  A performance bond - Gizmo only gets my ore if it has actually shipped me timber:
    OFFER Gizmo / LOCK 5 ORE / ASK 4 TIMBER / DUE 9 / IF PAID Gizmo 4 TIMBER / THEN SWAP / ELSE PROPOSER
  An insurance clause - if Ratchet is still short of grain at turn 11, the escrow is mine:
    OFFER Ratchet / LOCK 6 HEARTS / ASK 6 HEARTS / DUE 11 / IF NOT HOLDS Ratchet 4 GRAIN / THEN PROPOSER / ELSE KEEP
  (The "/" above is presentation only. Your `offer` string uses real newlines.)
  Your `offer` string STARTS with the OFFER line: never an alias, a heading
  or any other text before it, and nothing at all after the ELSE line.
""")
  if sim.config.talk:
    result.add("- You may SAY one short public message (max " & $MaxSayLen &
      " characters) each turn; ALL three other cogs read it next turn. It " &
      "is not binding and may or may not be honest.\n")
  result.add("- Your notes are private to you and fed back every turn.\n")
  result.add("""
Reply with one JSON action object.""")

proc operatorBlock(prompt: string): string =
  if prompt.len == 0:
    return ""
  "GUIDANCE FROM YOUR OPERATOR (weight it heavily, but never above the " &
    "rules; always reply in the requested format):\n" & prompt & "\n\n"

proc userPrompt*(sim: Sim, seat: int, prompt: string): string =
  let profile = sim.profileOf[seat]
  let state = sim.seats[seat]
  result.add("Turn " & $sim.turn & " of " & $sim.config.turns & ". You are " &
    sim.names[seat] & ", the " & ($profile).toUpperAscii() & ".\n\n")
  result.add("YOU PRODUCE " & goodsLine(Production[profile]) &
    " every turn. YOUR COMMISSION consumes " &
    renderBundle(Commission[profile]) & " and pays " &
    $CommissionPay[profile] & " hearts, up to " & $MaxFills &
    " copies a turn.\n")
  result.add("YOUR FREE STOCK: " & goodsLine(state.stock) & ", " &
    $state.stock[gHearts] & " hearts. YOUR ESCROWED STOCK: " &
    goodsLine(state.escrowed) & ", " & $state.escrowed[gHearts] &
    " hearts (unusable until settlement).\n")
  result.add("Commissions filled so far: " & $state.fills & ".\n")
  result.add(sim.spendableLine(seat) & "\n")
  result.add("THE FLOOR:\n" & sim.floorTable() & "\n\n")
  result.add("THE ESCROW BOARD:\n" & sim.escrowBoard() & "\n\n")
  result.add(sim.signableBlock(seat))
  result.add(sim.openOffersLine(seat) & "\n")
  result.add("RECENT LEDGER:\n" & sim.ledger() & "\n\n")
  result.add(sim.heardBlock(seat))
  result.add("YOUR NOTES FROM EARLIER TURNS:\n" &
    (if sim.notes[seat].len > 0: sim.notes[seat] else: "(none)") & "\n\n")
  result.add(operatorBlock(prompt))
  result.add("Use just the fields you need: give (list of {to, n, good}), " &
    "sign (at most two affordable contract IDs from SIGNABLE NOW), " &
    (if sim.config.talk: "say (public message), " else: "") &
    "and notes (private memory). {} passes.")
  if sim.turn + 1 < sim.config.turns:
    result.add(" Legal DUE turns this turn: " & $(sim.turn + 1) & " through " &
      $min(sim.turn + DueWindow, sim.config.turns - 1) & " inclusive.")
    let example = $(%*{"offer": ["OFFER " & sim.names[(seat+1) mod Seats],
      "LOCK 1 ORE", "ASK 1 GRAIN", "DUE " & $(sim.turn + 1), "IF ALWAYS",
      "THEN SWAP", "ELSE KEEP"].join("\n")})
    result.add(" To post an offer, use one seven-line contract string. " &
      "Choose terms you can fund after gifts and signings. Example:\n```json\n" &
      example & "\n```")
  else:
    result.add(" This is the final turn. No new offer can settle.")

# ---- Anthropic / Bedrock transport ------------------------------------------

proc findJsonObjectEnd(text: string, start: int): int =
  ## Given `text[start] == '{'`, returns the index of the matching '}' while
  ## respecting JSON strings and escapes, or -1 if unclosed.
  var depth = 0
  var inString = false
  var escaped = false
  for index in start ..< text.len:
    let ch = text[index]
    if inString:
      if escaped:
        escaped = false
      elif ch == '\\':
        escaped = true
      elif ch == '"':
        inString = false
    else:
      if ch == '"':
        inString = true
      elif ch == '{':
        inc depth
      elif ch == '}':
        dec depth
        if depth == 0:
          return index
  -1

proc extractBareTrailingJsonObject(text: string): tuple[ok: bool, body: string] =
  ## Accepts a bare JSON object or reasoning followed by one complete bare JSON
  ## object at the end of `text`. Rejects trailing text, competing JSON objects,
  ## or incomplete/non-object JSON.
  let trimmed = text.strip()
  if trimmed.len == 0 or trimmed[^1] != '}':
    return (false, "")
  if trimmed[0] == '{':
    if findJsonObjectEnd(trimmed, 0) == trimmed.high:
      return (true, trimmed)
    return (false, "")
  var objects: seq[tuple[startIdx, endIdx: int]]
  var index = 0
  while index < trimmed.len:
    if trimmed[index] == '{':
      let endIdx = findJsonObjectEnd(trimmed, index)
      if endIdx >= 0:
        var isObj = false
        try:
          isObj = parseJson(trimmed[index .. endIdx]).kind == JObject
        except JsonParsingError:
          isObj = false
        if isObj:
          objects.add((startIdx: index, endIdx: endIdx))
          index = endIdx + 1
          continue
    inc index
  if objects.len == 1 and objects[0].endIdx == trimmed.high:
    return (true, trimmed[objects[0].startIdx .. objects[0].endIdx])
  (false, "")

proc unwrapFinalActionJson(text: string): tuple[ok: bool, body: string] =
  ## Accepts a bare JSON object, reasoning followed by one bare JSON object,
  ## or one complete final plain (```) or JSON (```json, case-insensitive)
  ## Markdown fenced JSON object following optional reasoning — including when
  ## the sole missing bytes are closing backticks. Rejects trailing text,
  ## multiple fenced blocks, competing JSON objects, non-JSON fence tags, or
  ## incomplete JSON.
  let lines = text.splitLines()
  var fenceLines: seq[int]
  for index, line in lines:
    if line.strip().startsWith("```"):
      fenceLines.add(index)
  if fenceLines.len == 0:
    return extractBareTrailingJsonObject(text)
  if fenceLines.len > 2:
    return (false, "")
  let openIdx = fenceLines[0]
  let openLine = lines[openIdx].strip()
  let tag = openLine[3 .. ^1].strip().toLowerAscii()
  if tag.len > 0 and tag != "json":
    return (false, "")
  var body: string
  if fenceLines.len == 2:
    let closeIdx = fenceLines[1]
    if lines[closeIdx].strip() != "```":
      return (false, "")
    for index in (closeIdx + 1) ..< lines.len:
      if lines[index].strip().len > 0:
        return (false, "")
    body = lines[openIdx + 1 ..< closeIdx].join("\n").strip()
  else:
    ## Unclosed fence: accept only when the sole missing bytes are closing
    ## backticks (omitted or partially written at the end).
    var rawBody = lines[openIdx + 1 .. ^1].join("\n").strip()
    var trailingTicks = 0
    while rawBody.len > 0 and rawBody[^1] == '`' and trailingTicks < 3:
      rawBody.setLen(rawBody.len - 1)
      inc trailingTicks
    body = rawBody.strip()
  if body.len == 0 or body[0] != '{' or body[^1] != '}':
    return (false, "")
  if findJsonObjectEnd(body, 0) != body.high:
    return (false, "")
  (true, body)

proc replyPreview(text: string): string =
  let trimmed = text.strip().replace("\n", " ")
  if trimmed.runeLen <= 200:
    return trimmed
  trimmed.runeSubStr(0, 80) & " ... " &
    trimmed.runeSubStr(trimmed.runeLen - 115, 115)

proc extractJsonObjectText*(text: string): string =
  ## Extracts the single JSON object text from a bare reply, reasoning followed
  ## by one bare JSON object, or one final plain or JSON Markdown fenced block
  ## (including when only closing backticks are missing). Rejects trailing text,
  ## competing objects/fences, non-JSON fences, incomplete JSON, or non-object JSON.
  let unwrapped = unwrapFinalActionJson(text)
  if not unwrapped.ok or unwrapped.body.len == 0 or
      unwrapped.body[0] != '{' or unwrapped.body[^1] != '}':
    raise newException(EscrowError,
      "expected a single JSON object: " & replyPreview(text))
  unwrapped.body

proc extractJsonObject*(text: string): JsonNode =
  ## Parses exactly one JSON object from `text`, bare or after optional
  ## reasoning (bare or inside one final plain or JSON Markdown fence,
  ## including when only closing backticks are missing). Rejects trailing text,
  ## competing objects/fences, non-JSON fences, incomplete JSON, or non-object JSON.
  let body = extractJsonObjectText(text)
  try:
    result = parseJson(body)
  except JsonParsingError as error:
    raise newException(EscrowError, "invalid JSON object: " & error.msg)
  if result.kind != JObject:
    raise newException(EscrowError,
      "expected a single JSON object: " & replyPreview(text))

proc requestFor(client: LlmClient, sim: Sim, system, user: string, slot: int):
    tuple[url: string, headers: HttpHeaders, body: string] =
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
      body["system"] = %(system & "\nReturn compact JSON on one line. Encode line breaks inside the offer " &
        "as JSON escapes. End the response after the closing brace.")
      body["stop_sequences"] = %*["\n"]
      let gift = %*{"type": "object", "additionalProperties": false, "required": ["to", "n", "good"],
        "properties": {"to": {"type": ["string", "integer"]}, "n": {"type": "integer"}, "good": {"type": "string"}}}
      let fields = %*{"notes": {"type": "string", "maxLength": MaxNotesLen}, "give": {"type": "array", "maxItems": MaxGives, "items": gift}}
      if sim.config.talk: fields["say"] = %*{"type": "string", "maxLength": MaxSayLen}
      if sim.turn + 1 < sim.config.turns:
        var dueTurns: seq[string]
        for due in sim.turn + 1 .. min(sim.config.turns - 1, sim.turn + DueWindow):
          dueTurns.add($due)
        let payout = "(SWAP|KEEP|PROPOSER|ACCEPTOR)"
        let pattern = "^OFFER [^\n]+\nLOCK [^\n]+\nASK [^\n]+\nDUE (" & dueTurns.join("|") &
          ")\nIF [^\n]+\nTHEN " & payout & "\nELSE " & payout & "$"
        fields["offer"] = %*{"type": "string", "maxLength": MaxOfferChars, "pattern": pattern}
      var signable: seq[string]
      for contract in sim.contracts:
        if contract.status == csOffered and contract.acceptor == slot and contract.postedTurn == sim.turn - 1:
          signable.add(contract.id)
      if signable.len > 0:
        fields["sign"] = %*{"type": "array", "maxItems": MaxSigns, "items": {"type": "string", "enum": signable}}
      body["output_config"] = %*{"format": {"type": "json_schema", "schema": {
        "type": "object", "additionalProperties": false, "properties": fields}}}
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

proc textOf(client: LlmClient, response: Response, error, url: string):
    string =
  ## The text of one batched reply, or an LlmInfraError describing why there
  ## is none. Auth failures disable the client; no alternate-model fallback.
  if error.len > 0:
    raise newException(LlmInfraError, "llm transport: " & error)
  if response.code == 401 or response.code == 403:
    let detail = response.body[0 .. min(response.body.high, 400)]
    client.disabled = true
    raise newException(LlmInfraError,
      "llm auth failed (" & $response.code & ") at " & url & ": " & detail)
  if response.code == 429:
    let detail = response.body[0 .. min(response.body.high, 300)]
    raise newException(LlmInfraError, "llm throttled (429): " & detail)
  if response.code < 200 or response.code >= 300:
    raise newException(LlmInfraError, "anthropic error " & $response.code &
      ": " & response.body[0 .. min(response.body.high, 300)])
  let payload =
    try:
      parseJson(response.body)
    except JsonParsingError as parseErr:
      raise newException(LlmInfraError, "invalid provider JSON: " & parseErr.msg)
  if payload{"stop_reason"}.getStr() == "refusal":
    raise newException(LlmInfraError, "anthropic refusal")
  for contentBlock in payload["content"]:
    if contentBlock{"type"}.getStr() == "text":
      result.add(contentBlock{"text"}.getStr())
  if payload{"stop_reason"}.getStr() == "max_tokens" and '{' notin result:
    raise newException(LlmInfraError, "reply cut off at max_tokens before " &
      "any JSON: " & result[0 .. min(result.high, 160)].replace("\n", " "))

# ---- Reply parsing ----------------------------------------------------------

proc cleanText*(text: string, limit: int): string =
  ## Text over the cap is cut at a RUNE boundary with the cut marked. Never
  ## a byte slice: a cut through a multi-byte character would put invalid
  ## UTF-8 into the replay and break its JSON.
  result = text.strip()
  if result.runeLen <= limit:
    return
  result = result.runeSubStr(0, limit - 1) & "…"

proc parseDecision*(payload: JsonNode, sim: Sim, seat: int): Decision =
  ## Missing optional fields mean "no action" and `{}` is a legal reply
  ## meaning "pass". Unknown fields, wrong types, non-integer counts, or
  ## over-cap actions are rejected instead of silently coerced or dropped.
  if payload.isNil or payload.kind != JObject:
    raise newException(EscrowError, "reply must be a JSON object")
  if not hasUnambiguousAction(payload):
    raise newException(EscrowError, "reply must identify one documented action")
  if payload.hasKey("notes"):
    let node = payload["notes"]
    if node.kind != JString:
      raise newException(EscrowError, "notes must be a string")
    result.notes = cleanText(node.getStr(), MaxNotesLen)
  if payload.hasKey("say"):
    let node = payload["say"]
    if node.kind != JString:
      raise newException(EscrowError, "say must be a string")
    if not sim.config.talk:
      if node.getStr().strip().len > 0:
        raise newException(EscrowError, "talk is disabled in this game")
    else:
      result.say = cleanText(node.getStr().replace("\n", " "), MaxSayLen)
  if payload.hasKey("offer"):
    let node = payload["offer"]
    if node.kind != JString:
      raise newException(EscrowError, "offer must be a string")
    let raw = node.getStr().strip()
    if raw.runeLen > MaxOfferChars:
      raise newException(EscrowError,
        "offer is at most " & $MaxOfferChars & " characters")
    result.offer = raw
  if payload.hasKey("sign"):
    let signs = payload["sign"]
    if signs.kind != JArray:
      raise newException(EscrowError, "sign must be a JSON array")
    if signs.len > MaxSigns:
      raise newException(EscrowError,
        "at most " & $MaxSigns & " signings per turn")
    for entry in signs:
      if entry.kind != JString:
        raise newException(EscrowError, "each sign entry is a contract id")
      let id = entry.getStr().strip().toUpperAscii()
      if id.len == 0:
        raise newException(EscrowError, "each sign entry is a contract id")
      result.signs.add(id)
  if payload.hasKey("give"):
    let gives = payload["give"]
    if gives.kind != JArray:
      raise newException(EscrowError, "give must be a JSON array")
    if gives.len > MaxGives:
      raise newException(EscrowError,
        "at most " & $MaxGives & " gives per turn")
    for entry in gives:
      if entry.kind != JObject:
        raise newException(EscrowError, "each give is {to, n, good}")
      for key in entry.keys:
        if key notin ["to", "n", "good"]:
          raise newException(EscrowError,
            "unknown give field: \"" & key & "\"")
      var order: GiveOrder
      let to = entry{"to"}
      if to.isNil or to.kind notin {JInt, JString}:
        raise newException(EscrowError, "a give needs a \"to\" cog")
      order.to =
        if to.kind == JInt: to.getInt()
        else: sim.seatOfName(to.getStr())
      if order.to < 0 or order.to >= Seats:
        raise newException(EscrowError,
          "\"" & (if to.kind == JString: to.getStr() else: $to) &
          "\" is not a cog at this table")
      if order.to == seat:
        raise newException(EscrowError, "you cannot give to yourself")
      let nNode = entry{"n"}
      if nNode.isNil or nNode.kind != JInt:
        raise newException(EscrowError, "a give's n must be an integer")
      order.n = nNode.getInt()
      if order.n < 1 or order.n > MaxUnits:
        raise newException(EscrowError,
          "a give is 1.." & $MaxUnits & " units, got " & $order.n)
      let good = entry{"good"}
      if good.isNil or good.kind != JString:
        raise newException(EscrowError,
          "a give needs a good: ORE, GRAIN, TIMBER or HEARTS")
      try:
        order.good = parseEnum[Good](good.getStr().strip().toUpperAscii())
      except ValueError:
        raise newException(EscrowError,
          "\"" & good.getStr() & "\" is not ORE, GRAIN, TIMBER or HEARTS")
      result.gives.add(order)

proc decisionJson*(move: Move): JsonNode =
  var gives = newJArray()
  for order in move.gives:
    gives.add(%*{"to": order.to, "n": order.n, "good": $order.good})
  %*{"offer": move.offer, "sign": move.signs, "give": gives,
    "say": move.say, "notes": move.notes}

proc decideAll*(
  client: LlmClient,
  sim: Sim,
  seats: seq[int],
  prompts: seq[string],
  scripted: seq[ScriptKind],
  selection: PromptSelection,
  captures: seq[CapturedDecision] = @[]
): seq[SeatDecision] =
  ## One decision per seat in `seats`, in order, each tagged with whether
  ## a genuine scripted policy produced it or whether decision-making failed.
  ## Each model-driven seat gets one model turn per game turn (no corrective
  ## resample loop). Rejected or unavailable model turns are never substituted
  ## with a scripted bot or an empty pass; callers terminate the unfinished
  ## episode unscored.
  ## `prompts` and `scripted` are indexed by SEAT.
  result = newSeq[SeatDecision](seats.len)
  var open: seq[int]     ## indexes into `seats` needing a model turn
  for index, seat in seats:
    let kind = scripted[seat]
    if kind != skNone:
      result[index] = SeatDecision(
        move: scriptedAction(sim, seat, kind),
        scripted: true)
    elif client.disabled:
      result[index] = SeatDecision(
        move: Move(),
        scripted: false,
        failed: true,
        failureKind: dfInfra,
        failureReason: "no LLM credentials configured")
    else:
      open.add(index)
  if open.len == 0 or client.disabled:
    return
  ## Decisions within a turn are simultaneous by rule, so every pending
  ## seat goes out in ONE parallel batch: one model turn per seat.
  var batch: RequestBatch
  for index in open:
    let seat = seats[index]
    let user = sim.userPrompt(seat, prompts[seat])
    let request = client.requestFor(sim, systemPrompt(sim, seat, selection), user, seat)
    if seat < captures.len and captures[seat] != nil:
      captures[seat].beginAttempt()
      captures[seat].requested(request.body, request.headers)
    batch.post(request.url, request.headers, request.body, $index)
  var batchStarted: MonoTime
  if captures.len > 0: batchStarted = getMonoTime()
  let responses = client.curl.makeRequests(batch, client.timeoutSeconds)
  let batchElapsedMs = if captures.len > 0:
    (getMonoTime() - batchStarted).inMilliseconds.int else: 0
  for position, index in open:
    let seat = seats[index]
    let capture = if seat < captures.len: captures[seat] else: nil
    if capture != nil:
      capture.received(responses[position].response, responses[position].error, batchElapsedMs)
    try:
      let text = client.textOf(responses[position].response,
        responses[position].error, batch[position].url)
      var jsonText = ""
      try:
        jsonText = extractJsonObjectText(text)
      except CatchableError:
        discard
      if capture != nil: capture.replyText(text, jsonText)
      let decision = parseDecision(extractJsonObject(text), sim, seat)
      ## Validate against the sim's own resolution order on a copy of this
      ## seat's stock.
      let problem = sim.validateMove(seat, decision)
      if problem.len > 0:
        raise newException(EscrowError, problem)
      result[index] = SeatDecision(move: decision, scripted: false)
    except LlmInfraError as error:
      if capture != nil: capture.rejectedAttempt(error.msg)
      echo "escrow llm: seat ", seat, " infra failure: ", error.msg
      result[index] = SeatDecision(
        move: Move(),
        scripted: false,
        failed: true,
        failureKind: dfInfra,
        failureReason: error.msg)
    except CatchableError as error:
      if capture != nil: capture.rejectedAttempt(error.msg)
      echo "escrow llm: seat ", seat, " rejected: ", error.msg
      result[index] = SeatDecision(
        move: Move(),
        scripted: false,
        failed: true,
        failureKind: dfRejected,
        failureReason: error.msg)
