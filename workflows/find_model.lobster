name: find-model
description: Search a local/JSON model catalog for printable models by query.
args:
  query:
    default: ""
    description: Search text (model name, tag, or keyword).
  catalogUrl:
    default: ""
    description: Optional HTTP(S) URL to a JSON model catalog.
  catalogPath:
    default: "~/3dprint/model-catalog.json"
    description: Fallback local catalog path if catalogUrl is not set.
  limit:
    default: 10
    description: Maximum number of results to return.
steps:
  - id: search
    command: |-
      python3 - <<'PY'
      import json
      import os
      import urllib.request
      from pathlib import Path

      query = (os.environ.get("LOBSTER_ARG_query") or "").strip().lower()
      catalog_url = (os.environ.get("LOBSTER_ARG_catalogUrl") or "").strip()
      catalog_path = (os.environ.get("LOBSTER_ARG_catalogPath") or "~/3dprint/model-catalog.json").strip()
      limit_raw = os.environ.get("LOBSTER_ARG_limit") or "10"
      try:
        limit = max(1, int(limit_raw))
      except ValueError:
        limit = 10

      data = []
      source = None

      try:
        if catalog_url:
          with urllib.request.urlopen(catalog_url, timeout=12) as r:
            data = json.loads(r.read().decode("utf-8"))
          source = catalog_url
        else:
          p = Path(catalog_path).expanduser()
          if p.exists():
            data = json.loads(p.read_text(encoding="utf-8"))
            source = str(p)
      except Exception as exc:
        print(json.dumps({
          "error": "catalog_load_failed",
          "detail": str(exc),
          "source": catalog_url or str(Path(catalog_path).expanduser()),
        }))
        raise SystemExit(2)

      if isinstance(data, dict):
        data = data.get("models", [])
      if not isinstance(data, list):
        data = []

      def score(item):
        name = str(item.get("name", "")).lower()
        tags = " ".join(str(t).lower() for t in item.get("tags", [])) if isinstance(item.get("tags"), list) else ""
        text = f"{name} {tags} {str(item.get('description', '')).lower()}"
        if not query:
          return 0
        if query in name:
          return 3
        if query in tags:
          return 2
        if query in text:
          return 1
        return -1

      ranked = []
      for item in data:
        if not isinstance(item, dict):
          continue
        s = score(item)
        if s < 0:
          continue
        ranked.append((s, item))

      ranked.sort(key=lambda t: (-t[0], str(t[1].get("name", "")).lower()))
      out = [item for _, item in ranked[:limit]]

      print(json.dumps({
        "query": query,
        "source": source,
        "count": len(out),
        "results": out,
      }))
      PY
