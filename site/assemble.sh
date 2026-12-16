#!/bin/sh
# Finish a site whose editions have been built with site/build-edition.sh:
# write versions.json (the switcher's list of editions) and a root
# index.html that redirects to the default edition.
#
#   site/assemble.sh OUT_ROOT
set -eu
[ $# -eq 1 ] || { echo "usage: $0 OUT_ROOT" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
out=$1
python3 - "$here/editions.json" "$out" <<'EOF'
import json, os, sys
src, out = sys.argv[1], sys.argv[2]
editions = json.load(open(src))["editions"]
public = [{k: e[k] for k in ("name", "label", "path", "default", "banner") if k in e}
          for e in editions]
missing = [e["path"] for e in editions if not os.path.isdir(os.path.join(out, e["path"]))]
if missing:
    sys.exit("missing editions in %s: %s" % (out, ", ".join(missing)))
json.dump({"editions": public}, open(os.path.join(out, "versions.json"), "w"), indent=2)
default = next(e for e in editions if e.get("default"))
html = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>The OCaml 5 Garbage Collector</title>
<meta http-equiv="refresh" content="0; url={p}">
<link rel="canonical" href="{p}">
</head><body><p>Redirecting to <a href="{p}">the {l} edition</a>.</p>
<ul>{items}</ul></body></html>
""".format(p=default["path"], l=default["label"],
           items="".join('<li><a href="%s">%s</a></li>' % (e["path"], e["label"]) for e in editions))
open(os.path.join(out, "index.html"), "w").write(html)
open(os.path.join(out, ".nojekyll"), "w").close()
print("assembled %s: %s (default %s)" % (out, ", ".join(e["name"] for e in editions), default["name"]))
EOF
