---
name: createdocs
description: "Create or refresh the source-verified README for the MemLabs GenConfig UI, including every option, why to use it, and worked environment examples."
disable-model-invocation: true
argument-hint: "Optional: add a GenConfig area or environment recipe to emphasize"
---
Create or refresh the complete GenConfig UI documentation at
`vmbuild/docs/GenConfig/README.md`.

Delegate this request to the **GenConfig Docs** agent, passing through any
additional focus supplied with this invocation. That agent owns the full
discovery, writing, source-coverage, and validation workflow; do not narrow away
the required complete option reference or environment recipes.
