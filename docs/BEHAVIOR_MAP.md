# AgentKit behavior map

The repository map connects three behaviors to verified Ruby methods, an
Attention form, shared state, failure paths and focused RSpec examples. It
covers initial dispatch recovery, stale parallel branch retry and versioned
human review of suggestions in Attention. The Rake tasks read the repository
and emit JSON outside the Rails runtime.

```bash
bundle exec rake quality:behaviors
bundle exec rake 'quality:behaviors[reintento de rama]'
bundle exec rake 'quality:behavior[branch_retry]'
bundle exec rake quality:verify_behavior_map
```

Start with the overview. Open a behavior to get its state readers and writers,
method locations, failure paths and `specs` entries. Each spec location can
be passed to `quality:focused` through `SPEC`. A `#` in a Ruby anchor denotes
the declared instance method, including definitions exposed via
`module_function`. A `.` denotes a singleton method.

## Maintain references

Ruby method fingerprints hash the parsed method after dropping token positions.
Moving a method or editing an unrelated method leaves its fingerprint valid.
For form and spec anchors, the fingerprint covers the entire file. Example
descriptions also have to resolve to a unique `it` declaration. The map covers
explicit, reviewed links. Ruby metaprogramming and behavior outside the mapped
paths can require further source inspection.

`bundle exec rake verify` checks map freshness before running regressions. A
changed or unresolved anchor appears under `unavailable` and is omitted from
the active anchors, state links and spec list. When a change is intentional,
read the current source, update the behavior and affected state relationships,
and copy the reported `actual_sha256` into the reviewed anchor. A removed or
renamed symbol needs an updated location or removal from the map and state
references. Run `quality:verify_behavior_map` to confirm the result.

## Retrospective evaluation

```bash
bundle exec rake quality:behavior_eval
bundle exec rake quality:behavior_cases
bundle exec rake 'quality:behavior_cases[assisted]'
```

The fixture pins the source to commit `d6fe3c1` and uses six questions based on
published changes. The baseline ranks files by distinct query term matches.
The assisted arm uses the same ranking with a boost for verified map anchors.
Both return up to five paths per request from `app`, `lib`, `db` and `config`.
The report includes its map fingerprint for reproducibility.

| Retrieval arm | Reference sites found | Sites missed | Paths outside the reference |
| --- | ---: | ---: | ---: |
| Keyword search | 9 of 20 | 11 | 21 |
| Keyword search with the map | 17 of 20 | 3 | 13 |

These counts come from a small retrospective exercise. The map describes the
same behaviors as the questions. The reference paths were reviewed against
historical changes, and other proposed paths can still be relevant. Offline
retrieval makes no model calls and leaves planner token counts unset.

For a paired model run, use fresh read-only sessions, the same Git revision,
model, instructions and total token ceiling. Supply the exported request for
each arm and the `behavior_context` only for the assisted arm. Keep the answer
key in `docs/data/behavior_pilot.json` out of the planners' workspaces. Record
provider-reported totals over all planner calls for each arm and case. With
future cases, freeze the map and reference paths before collecting results.

To score the recorded runs, invoke
`PREDICTIONS=/path/to/results.json bundle exec rake quality:behavior_eval`.
The results file has the exported `revision`, `map_sha256` and `path_budget`,
plus `model`, `max_planner_tokens`, and a `cases` object. Key `cases` by every
exported ID, with `baseline` and `assisted` objects each containing `paths` and
`planner_tokens`. The scorer enforces the declared budgets and complete pairs.
The sweep also requires the pinned commit to be available locally.
