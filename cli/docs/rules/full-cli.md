# Everything works through trv

**Rule**: Every feature is fully usable through `trv`: create, read, update, delete, inspect.

**Why**: Agents, scripts and the Tern plugin share one interface; a feature only the UI can reach cannot be automated or tested.

**Enforced by**: Review checklist; the plugin calls only `trv`.
