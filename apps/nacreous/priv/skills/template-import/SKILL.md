---
name: template-import
description: Import PNG/JPEG pages into a reviewed, versioned Form template with stable Section/Cell ids, image source maps, Tamale regeneration and deterministic Typst output.
---

# Template Import

Use this skill when a user supplies page images of an application form, letter,
report or similar document that should become a reusable internal template.
The goal is faithful structure and text with approximate layout, not a
pixel-perfect reconstruction.

## Import the evidence

1. Call `artifact_source_import` with the source image paths in page order.
   Only PNG/JPEG are accepted. The result contains each source's SHA-256,
   page and media type, followed by the actual images.
2. Inspect every page before constructing the model. Transcribe visible text
   conservatively. Never invent obscured text or silently normalize wording.
3. Distinguish fixed template text from placeholders and example values. Mark
   uncertain recognition or classification in the affected node's
   `review_notes`; an empty list means no known uncertainty.
4. Keep the returned source hashes unchanged. A template can only reference
   sources registered through `artifact_source_import`.

## Construct the canonical Form

Call `artifact_template_create` with `artifact_id` (a meaningful stable id or
null) and this model:

```json
{
  "schema_version": 1,
  "kind": "form",
  "title": "Application",
  "sources": [
    {"hash": "<64 lowercase hex>", "page": 1, "media_type": "image/png"}
  ],
  "nodes": []
}
```

`nodes` is in reading order. Every node has `id`, `type`, `parent`, `sources`
and `review_notes`. Content source references have this shape:

```json
{"hash": "<source hash>", "page": 1, "bbox": [0, 0, 1000, 500]}
```

The bbox is optional evidence and may be null. Coordinates are approximate
integer per-mille values, never floats. They are not identity or layout data.
Every reference must match a root source's hash and page.

Node variants:

- Section: required non-empty `title`, `paragraphs` (a list of strings, may be
  empty), and `parent` set to null or another Section id.
- Table: required positive `columns`, optional positive-integer `widths` of the
  same length, and `parent` set to a Section id.
- Cell: required positive `row` and `column`, positive `row_span` and
  `column_span` (both default to 1), `paragraphs`, and `parent` set to a Table
  id. Cells in one table must not overlap or extend past its column count.

Use semantic ids such as `sec:applicant` or `cell:legal-declaration`. Never use
an array index, pixel coordinate, `r1c2`, or current row/column as identity.
Do not reuse an id for a different meaning.

All schema fields are closed: do not add arbitrary fields. Content is plain
text, not Typst markup; the renderer performs escaping. Do not attempt to embed
Typst code in paragraphs or titles.

After creation, call `artifact_get` and verify the committed nodes, source
maps and review notes. New and regenerated templates require trusted human
review before Typst output is published.

## Regenerate without erasing human work

When source images change or the user asks for regeneration:

1. Call `artifact_get`. Preserve its exact current `hash` as `expected_hash`.
2. Submit the complete normalized new base and an explicit `ops` list to
   `artifact_regenerate`. The final node list must exactly match active ids and
   order after those ops.
3. Keep ids unchanged when content alone changes. Use structural ops only for
   real structure changes:

```json
{"type": "insert", "id": "sec:new", "after_id": "sec:intro"}
{"type": "delete", "id": "sec:obsolete"}
{"type": "split", "id": "sec:details", "children": ["sec:details", "sec:details-extra"]}
{"type": "merge", "ids": ["sec:a", "sec:b"], "into": "sec:a"}
{"type": "move", "id": "sec:summary", "after_id": "head"}
```

A Split's first child must retain the original id. Deleted ids stay dead and
cannot be inserted again. There is no fuzzy relocation.

Human edits are full-node patches against the previous upstream base. A patch
survives only if its identity survives and the new base node's canonical digest
is unchanged. Otherwise the revision becomes `conflict` or the patch becomes
`dead`. Never claim human authorship, discard a patch, resolve a conflict or
mark a template reviewed: those operations belong to the host's trusted human
API. Return conflicts and review requirements to the caller unchanged.
