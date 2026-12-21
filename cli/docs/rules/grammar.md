# Noun-verb grammar

**Rule**: Commands are `trv <noun> <verb> [args] [--flags]`, nouns singular, verbs from the fixed list in CLI.md section 2.

**Why**: Agents guess commands from patterns; a fixed vocabulary makes the guess right.

**Enforced by**: `grammar_is_noun_verb_from_the_fixed_lists` in `tests/contract`.
