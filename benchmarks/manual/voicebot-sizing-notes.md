# Voicebot sizing, explained from scratch

This note explains how the numbers in `voicebot-replay.yaml` were worked out. It assumes no
background in LLM serving. Every step is plain arithmetic.

## The words you need first

- **Token.** A piece of a word. The model reads and writes in tokens. Rule of thumb: 1 token is
  about 0.75 English words, so 500 tokens is about 375 words.
- **Turn.** One back-and-forth in a call: the user says something, the bot answers.
- **Prompt.** Everything the model reads before it answers. In a conversation that is the system
  prompt (the bot's instructions), plus every earlier user message and bot answer, plus the new
  user message. The model has no memory between turns, so the whole history is sent again each time.
- **max-model-len.** The longest prompt + answer the server accepts, in tokens. Ours is 20,480.
  Anything longer is rejected with an error.
- **Replica (pod).** One copy of the model running on one GPU. We have 8, so 8 GPUs share the work.
- **Concurrency.** How many calls are going on at the same moment.
- **Prefill.** The model reading the prompt. Fast per token, but a long prompt still takes time.
- **Decode.** The model writing the answer, one token at a time. This is the slow part.
- **KV cache.** The GPU memory where the model keeps what it has already read, so it does not
  have to re-read it. Think of it as the model's short-term notepad. Each pod has room for about
  300,000 tokens on its notepad.
- **Prefix caching.** If two prompts start with the same text (like the same system prompt), the
  model reads that text once and reuses it from the notepad. Reading from the notepad is almost free.

## The inputs

| What | Value |
|---|---|
| Calls per month | 425,000 |
| Working time | 10 hours a day, 18 days a month |
| Calls at the same moment | 40-45 |
| System prompt | 14,000 tokens |
| User message per turn | 100-150 tokens |
| Bot answer per turn | about 500 tokens |
| Turns per call | up to 20 |
| max-model-len | 20,480 tokens |
| Replicas | 8 |

Three numbers come from earlier benchmark runs on the same GPU type (RTX PRO 6000), not from your
deployment, so treat them as estimates:

| What | Value | Where to get the real one |
|---|---|---|
| Notepad size per pod | about 300,000 tokens | "GPU KV cache size" line in the vLLM log |
| Time to write one token | about 46 ms | the benchmark's TPOT result |
| Prefill speed | about 5,287 tokens per second | the router's `peakPrefillThroughput` setting |

## Step 1: How busy is the system?

First turn the monthly number into a per-second number.

```
10 hours x 18 days        = 180 hours a month
180 hours x 3,600 seconds = 648,000 seconds a month
425,000 calls / 648,000 s = 0.656 calls per second
```

So on average a new call starts about every 1.5 seconds (2,361 calls an hour).

### How long is a call?

There is a simple rule from queueing theory called **Little's law**:

```
calls in progress = calls arriving per second x how long each call lasts
```

Picture a shop: if 2 people walk in every minute and each stays 10 minutes, about 20 people are
inside at any time. Turn it around to find the call length:

```
call length = calls in progress / calls arriving per second
40 / 0.656  = 61 seconds
45 / 0.656  = 69 seconds
```

So your numbers say an average call lasts about **one minute**. Keep that in mind; it matters in Step 5.

## Step 2: How many turns fit in 20,480 tokens?

Because the model re-reads the whole conversation every turn, the prompt gets longer each turn.

Take the worst case: user says 150 tokens, bot answers 500 tokens.

| Turn | What the model must hold | Total |
|---|---|---|
| 1 | 14,000 system + 150 user + 500 answer | 14,650 |
| 2 | turn 1 + 150 user + 500 answer | 15,300 |
| 3 | turn 2 + 650 | 15,950 |
| ... | +650 every turn | ... |
| n | 14,000 + n x 650 | |

Each turn adds 650 tokens. How many fit under 20,480?

```
room after the system prompt = 20,480 - 14,000 = 6,480 tokens
6,480 / 650                  = 9.97  ->  9 whole turns
```

So **at most 9 turns fit**. Turn 10 is rejected by the server.

For 20 turns you would need:

```
14,000 + 20 x 650 = 27,000 tokens  ->  set max-model-len to 32,768
```

### Why the config stops at 8 turns, not 9

Answers are not always exactly 500 tokens; the config lets them go up to 550. The chat format
also adds a few tokens per message. Worst case with 8 turns:

```
13,500  shared system prompt
+  500  per-call part of the system prompt
+1,200  8 user messages x 150
+3,850  7 earlier answers x 550
+  550  the answer being written now
=19,600 tokens
```

That leaves 880 tokens of safety margin. With 9 turns the worst case is 20,300, which is too close
to the limit.

### Why the system prompt is split 13,500 + 500

Most of a voicebot's system prompt is the same for every caller (rules, tone, product info). A
small part changes per call (the caller's name, account details). The shared part can be reused
from the notepad (prefix caching); the per-call part cannot. The 500 is a guess; if you know how
much of your prompt changes per caller, change it.

## Step 3: Does the notepad (KV cache) have room?

Each pod keeps **one** copy of the shared system prompt, no matter how many calls use it. Each call
then adds its own turns.

```
one call with 8 turns = 8 x (150 user + 550 answer) = 5,600 tokens
```

With 8 replicas, the 45 calls spread out to about 6 per pod:

```
45 calls / 8 pods        = about 6 calls per pod
14,000 + 6 x 5,600       = about 48,000 tokens per pod
48,000 / 300,000         = 16% of the notepad
```

Lots of room. How many calls could one pod hold before the notepad is full?

```
(300,000 - 14,000) / 5,600 = 51 calls per pod
51 x 8 pods                = about 408 calls in total
```

That is why the test goes up to 360 calls (45 per pod): it gets close to the notepad limit
without going over.

## Step 4: Can the GPUs write fast enough?

Writing (decode) is the slow part. Count how many answer tokens the whole system must write every
second.

```
tokens per second = calls per second x turns per call x tokens per answer
```

| Turns per call | Tokens per second needed |
|---|---|
| 9 | 0.656 x 9 x 500 = 2,950 |
| 9, busiest hour (1.5x) | 2,950 x 1.5 = 4,425 |
| 20 | 0.656 x 20 x 500 = 6,560 |

A GPU writes for many calls at once. Serving about 40 calls at about 60 ms per token, one pod writes:

```
40 calls / 0.060 seconds = about 670 tokens per second per pod
8 pods x 670             = about 5,360 tokens per second
```

So 8 replicas cover the 9-turn case even in the busiest hour, but **not** 20 turns per call
(6,560 is more than 5,360; that would need about 10 pods, or 14-15 for the busiest hour).

The 670 per pod is an estimate. The benchmark measures the real number.

## Step 5: The numbers don't quite add up

This is the most important finding.

How long does it take to *write* one 500-token answer?

```
500 tokens x 0.046 seconds = 23 seconds
```

How long does it take to *say* it out loud?

```
500 tokens = about 375 words
people speak about 150 words a minute
375 / 150  = 2.5 minutes
```

But Step 1 said a call lasts about one minute. In one minute you can fit 2-3 answers at most, even
if the caller never speaks. Ten turns of spoken 500-token answers would take about 25 minutes, and
then Little's law gives:

```
0.656 calls per second x 1,500 seconds = about 985 calls at once (not 45)
```

So one of the inputs must mean something different. The likely answer: most of the 500 tokens are
**not spoken**. For example, the bot writes tool calls (JSON to look up an account) or reasoning
that the caller never hears. Worth checking, because it changes the size of the system a lot:

- If 45 calls at once is right: 8 replicas are plenty (Step 3).
- If 425,000 calls x many turns x 500 tokens is right: you are at the edge (Step 4).

## Step 6: Why the first word comes out fast (or not)

Callers notice silence. The target is: first word of the answer within **500 ms**.

Before writing, the model must read the prompt (prefill).

```
reading 14,000 tokens from scratch = 14,000 / 5,287 = 2.6 seconds   (way too slow)
```

But if the earlier part of the conversation is already on that pod's notepad, the model only reads
the new bits: the user's new message and the last answer.

```
new tokens          = 125 to 675
675 / 5,287         = 0.13 seconds   (fast)
```

So the 500 ms target is only met if **every turn of a call goes to the same pod** that already has
that call on its notepad. That is the job of the llm-d router (the "EPP"): it looks at each request
and sends it to the pod that has its beginning cached. Without it, requests land on random pods and
often pay the 2.6 seconds.

## Step 7: Where each setting in the config comes from

| Setting | Value | Why |
|---|---|---|
| Test steps (calls at once) | 25, 45, 70, 110, 180 | Start below production, hit production (45), the busiest hour (70 = 1.5 x 45), then 110 and 180 to find where it breaks. `--max-num-seqs=32` lets a pod work on up to 32 requests, so 8 pods cap at 256 in progress; at 180 calls about 170 are in progress, under the cap. |
| `num_requests` per step | 20 x calls at once | Every call slot runs about 20 turns (about 3.3 conversations). Each step starts with every call on turn 1 together; after the first conversation the calls drift out of step. With 20 turns, about 70% of the step looks like real traffic (10 turns would give only about 40%). |
| `num_conversations` | 600 | Different made-up conversations to use. Must be at least the biggest step (180), and at least 3,600 requests / 6 turns = 600 so no conversation is reused. |
| Turns per call | 2 to 8, average 6 | Fits under 20,480 (Step 2). |
| User message | 100 to 150 tokens | Your input. |
| Answer | 400 to 550, average 500 | Your "around 500", capped so the worst case fits. |
| Pause between turns | 5 to 15 seconds | Time for the bot's voice to finish and the caller to answer. The call keeps its slot during the pause, so "calls at once" means real calls. This is a guess; take the real gap from production logs. |
| Workers | 8 x 72 = 576 | The test client must be able to hold more open requests than the biggest step: 1.5 x 360 = 540. |
| Request timeout | 840 seconds | The gateway cuts connections at 900 seconds. The client gives up 60 seconds earlier so failures are reported cleanly, not as broken half-answers. |
| First-word target | 500 ms | Callers notice silence. |
| Time-per-token target | 100 ms | 10 tokens a second. Speech is about 3 tokens a second, so the voice never waits for the model. |

## How long the test takes

```
one turn  = about 23 s writing + about 10 s pause = about 33 s
one step  = about 20 turns per slot x 33 s       = about 11 minutes
5 steps                                          = about 55 minutes
```

The high steps take longer because the GPUs slow down when they are busy.

## How to read the results

For each step, look at:

1. **TTFT** (time to first token). Should stay under 500 ms.
2. **TPOT** (time per output token). Should stay under 100 ms.
3. **SLO pass rate.** The share of requests that met both targets.

The last step where both targets still hold is your real capacity on 8 replicas.
Divide it by 45 to see how much headroom you have. For example, if 180 still passes, you can
handle 4x today's load.

## If you change something

| Change | What to update |
|---|---|
| max-model-len becomes 32,768 | Turns max 20, average 10. Turn n now fits up to 27,000 tokens. |
| You know the real notepad size | Redo Step 3 with it; the top test step should be about 90% of the limit. |
| You measure the real time per token | Redo Steps 4 and 5. |
| Different number of replicas | Multiply or divide the test steps by the same factor. |
