# Hansard parser handoff

14 December 2026 · [celsomilne/openaustralia-parser](https://github.com/celsomilne/openaustralia-parser/tree/codex/hansard-colspan) · `codex/hansard-colspan`

**Start here.** Read AGENTS.md and [OpenAustralia #1002](https://github.com/openaustralia/openaustralia/issues/1002). The tracker is in the umbrella repository. The code belongs in this component. This status file is fork-only. Exclude its commit from upstream submissions. No upstream PR, data reload, submodule update or deployment has been made.

## Current fix

Upstream base `2aeccce53bc3ec91280939cd942990a9c1dac97a`. The single code commit is `3d3eef028d91d0842d385b94025dc3a31550e13b`.

The table renderer appends the colspan attribute to a frozen literal and raises FrozenError. The change starts with a mutable string, preserving the existing markup. The new spec in [hansard_speech_spec.rb](spec/lib/hansard_speech_spec.rb) checks the whole rendered table with a cell spanning two columns.

## Evidence

- Ran the speech spec in isolation, with the shared database bootstrap omitted. The new example failed before the fix. All 25 examples passed after it. This used Ruby 4.0.9 and Nokogiri 1.19.5 on the host. The project pins Ruby 3.4.9.
- Downloaded the [original House XML for 12 February 2008](https://data.openaustralia.org.au/origxml/representatives_debates/2008-02-12.xml). All five entries with colspan retained the value 3 and the enclosing table rendered. The complete sitting and MySQL import are still unverified.

## Next steps

1. Check the upstream issue, existing component PRs and the [umbrella pin](https://github.com/openaustralia/openaustralia). Check [PR #285](https://github.com/openaustralia/openaustralia-parser/pull/285) if database setup fails. The schema loader can use a sibling twfy checkout or the bundled fixture.
2. Use the pinned environment with disposable MySQL. Run the targeted spec, the full suite and lint. Record exact failures separately from missing services. The Docker results in the companion [Morph handoff](https://github.com/celsomilne/morph/blob/codex/morph-python-3/HANDOFF.md) apply only to Morph.

```sh
make test ARGS=spec/lib/hansard_speech_spec.rb
make test
make lint ARGS='lib/hansard_speech.rb spec/lib/hansard_speech_spec.rb'
```

3. Reprocess the complete sitting locally using the repository's documented no-load mode. Compare table structure, spans and speech counts against the published XML. Check ordinary cells and empty attributes. Avoid unrelated formatting changes or live imports.
4. Keep [batch proof refresh](https://github.com/openaustralia/openaustralia-parser/pull/300) and [missing divisions](https://github.com/openaustralia/theyvoteforyou/issues/1820) separate. They require a separate comparison of published XML with downstream records. This table change alone cannot establish downstream completeness.

Before submitting, follow the [contribution guide](https://github.com/openaustralia/.github/blob/main/.github/CONTRIBUTING.md), disclose assistance, arrange human review and sign-off and exclude this handoff document.
