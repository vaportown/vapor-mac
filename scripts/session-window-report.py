#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Build a local comparison from the native session replay's counts and images."""

import argparse
import json
from pathlib import Path
import tempfile


SIZES = ("0", "1", "4", "12", "17", "32", "75", "158", "2000", "history", "sample")
LAYOUTS = {"map": "Map", "latest": "Latest", "cards": "Cards", "narrow": "Narrow"}
FOLLOW = {"question": "Question", "zoom": "Zoom in", "finished": "Answered"}
COUNTS = {"open", "finished", "columns", "sameProjectNeighbor", "withPeer"}
VISIBLE = {"visibleOpen", "visibleFinished"}
MODEL_SIZES = (12, 75, 158)
MODEL_WIDTHS = {1180: "Wide", 390: "Narrow"}
MODEL_ORDERS = {"model": "EmbeddingGemma 2", "project": "Project and title", "latest": "Latest"}
ADJACENCY = ("nearest", "top3", "project")


def require(condition):
    if not condition:
        raise ValueError()


def unique_object(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs))
    return result


def read_counts(path):
    require(not path.is_symlink() and path.is_file() and path.stat().st_size <= 65536)
    data = json.loads(path.read_bytes(), object_pairs_hook=unique_object)
    require(isinstance(data, dict) and data)
    return data


def measurements(folder):
    data = read_counts(folder / "comparison.json")
    groups = {}
    # Construct file names from the renderer's vocabulary. Never interpolate an
    # input key into markup or discover additional files by scanning a folder.
    for size in SIZES:
        layouts = {}
        for layout in LAYOUTS:
            key = "sessions-" + size + ("" if layout == "map" else "-" + layout)
            if key not in data:
                continue
            row = data.pop(key)
            require(isinstance(row, dict) and set(row) in (COUNTS, COUNTS | VISIBLE))
            require(all(type(n) is int and 0 <= n <= 2000 for n in row.values()))
            total = row["open"] + row["finished"]
            require(total <= 2000 and row["columns"] > 0)
            require(row["sameProjectNeighbor"] <= row["withPeer"] <= row["open"])
            require(not size.isdigit() or int(size) == total)
            if "visibleOpen" in row:
                require(row["visibleOpen"] <= row["open"] and row["visibleFinished"] <= row["finished"])
            if layouts:
                first = next(iter(layouts.values()))[1]
                require(all(row[k] == first[k] for k in ("open", "finished", "withPeer")))
            layouts[layout] = (key + ".png", row)
        if layouts:
            groups[size] = layouts
    require(not data and ("sample" not in groups or len(groups) == 1))
    # Follow-up screenshots have no measurements. A sample may reuse a sweep's
    # output folder, so never offer a previous sweep's follow-ups for a sample.
    if "75" in groups:
        for phase in FOLLOW:
            if phase == "zoom" and not all((folder / f"follow-{order}-zoom.png").is_file() for order in ("map", "latest")):
                continue  # Earlier sweeps have only the question and answer.
            groups[phase] = {order: (f"follow-{order}-{phase}.png", None) for order in ("map", "latest")}
    return groups


def label(size):
    if size.isdigit():
        return f"{int(size):,}"
    return FOLLOW.get(size, size.capitalize())


def visible(row, kind):
    number = row.get("visible" + kind.capitalize())
    if number is None:
        return "Not measured"
    return f'{number:,} of {row[kind]:,}'


def picture(folder, layout, filename, description):
    path = folder / filename
    width = 390 if layout == "narrow" else 1180
    name = LAYOUTS[layout]
    if not path.is_symlink() and path.is_file():
        image = (f'<img src="{filename}" alt="{name}, {description}" '
                 f'width="{width}" height="780" loading="lazy">')
    else:
        image = '<p class="missing">Image unavailable. Run the replay again to capture it.</p>'
    return (f'<figure class="{layout}"><figcaption>{name} <span>{width:,} × 780</span></figcaption>'
            f'{image}</figure>')


def panel(folder, size, layouts):
    if size in FOLLOW:
        state = {"question": "question pending", "zoom": "zoomed in with a question pending", "finished": "question answered"}
        description = "75 open sessions, " + state[size]
    else:
        first = next(iter(layouts.values()))[1]
        description = f'{first["open"]:,} open · {first["finished"]:,} recent'
    controls, pictures = [], []
    for index, (layout, (filename, row)) in enumerate(layouts.items()):
        checked = " checked" if not index else ""
        control = (f'<label><input type="radio" aria-label="{LAYOUTS[layout]}" name="layout-{size}" value="{layout}"{checked}>'
                   f'{LAYOUTS[layout]}</label>')
        if row is not None:
            peer = f'{row["sameProjectNeighbor"]:,} of {row["withPeer"]:,}' if row["withPeer"] else "No peers"
            control = (f'<tr><th scope="row">{control}</th><td>{row["columns"]:,}</td>'
                       f'<td>{visible(row, "open")}</td><td>{visible(row, "finished")}</td><td>{peer}</td></tr>')
        controls.append(control)
        pictures.append(picture(folder, layout, filename, description))
    choices = "".join(controls)
    if size in FOLLOW:
        choices = f'<div class="orders">{choices}</div>'
    else:
        choices = ('<table><thead><tr><th scope="col">Layout</th><th scope="col">Columns</th>'
                   '<th scope="col">Open in view</th><th scope="col">Recent in view</th>'
                   '<th scope="col">Project neighbors</th></tr></thead>'
                   f'<tbody>{choices}</tbody></table>')
    compare = ""
    if "map" in layouts and len(layouts) > 1:
        compare = '<label class="compare"><input type="checkbox" aria-label="Pair with Map">Pair with Map</label>'
    return (f'<section id="work-{size}" aria-labelledby="title-{size}">'
            f'<header><h2 id="title-{size}">{description}</h2>{compare}</header>{choices}'
            f'<div class="shots">{"".join(pictures)}</div></section>')


PAGE = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src 'self' file:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>Session windows · Vapor for Mac</title>
<style>
:root{color-scheme:light dark;--paper:#f7f8fa;--ink:#18222e;--dim:#506073;--line:#d7dee6;
  --accent:#1858a4;--tint:#e1edfe;--panel:#fff}
@media(prefers-color-scheme:dark){
  :root{--paper:#12161c;--ink:#eef3f9;--dim:#abb9ca;--line:#37414f;--panel:#1c232c;--tint:#203c59;--accent:#94c5ff}
}
*{box-sizing:border-box}
body{margin:0;background:var(--paper);color:var(--ink);font:15px/1.45 system-ui,sans-serif;
  font-variant-numeric:tabular-nums;accent-color:var(--accent)}
main{width:min(1420px,96%);margin:clamp(14px,3vh,36px) auto}
header,figcaption,.orders{display:flex;align-items:center;justify-content:space-between;gap:.7rem;flex-wrap:wrap}
h1,h2,figure,p,fieldset{margin:0}
h1{font-size:clamp(22px,3vw,30px);letter-spacing:-.04em}
h2{font-size:18px;letter-spacing:-.02em}
span,legend,thead,p{color:var(--dim)}
fieldset{border:none;padding:0;margin:18px 0}
legend{padding:0;margin-bottom:5px;font-size:13px;font-weight:600}
label{cursor:pointer;display:inline-flex;align-items:center;gap:.5em;padding:.48em .65em}
input{margin:0;cursor:pointer}
label:focus-within{outline:2px solid var(--accent);outline-offset:-2px;border-radius:6px}
label:hover{background:var(--tint)}
fieldset label,.orders label{position:relative;background:var(--panel);border:1px solid var(--line);
  border-radius:8px;margin:0 5px 5px 0;padding:.45em .8em}
fieldset input,.orders input{position:absolute;inset:0;appearance:none;width:100%;height:100%;border:0;background:none}
label:has(:checked),tr:has(:checked){color:var(--accent);background:var(--tint);border-color:var(--accent)}
.compare{font-size:14px}
section{display:none}
table{width:100%;border-collapse:collapse;background:var(--panel);margin:8px 0 14px;table-layout:fixed}
td,th{border-bottom:1px solid var(--line);text-align:right;padding:0 .9em}
th{text-align:left;font-weight:600}
thead th{font-size:.9em;padding-block:.5em;text-align:right}
th:first-child{padding-left:.35em;text-align:left}
th label{width:100%}
.orders{justify-content:flex-start;margin-block:8px}
.shots{display:grid;gap:16px;justify-items:center;grid-template-columns:minmax(0,1fr)}
section:has(.compare :checked) .shots{grid-template-columns:repeat(2,minmax(0,1fr))}
figure{display:none;width:min(100%,1180px)}
figure.narrow{max-width:390px}
figcaption{font-weight:600;margin-bottom:.45em}
figcaption span{font-weight:400;font-size:13px}
img{display:block;width:100%;height:auto;border-radius:9px;box-shadow:0 4px 18px #0001}
.missing{padding:4rem 1rem;text-align:center;border:1px dashed var(--line)}
section:has(.compare :checked) .map,
section:has(.compare :checked):has([value=map]:checked) figure:nth-child(2){display:block}
footer{margin-top:22px;border-top:1px solid var(--line);padding:12px 0;font-size:13px;max-width:85ch}
footer p+p{margin-top:.5em}
@media(max-width:700px){
  section:has(.compare :checked) .shots{grid-template-columns:minmax(0,1fr)}
  table{font-size:13px}
  td,th,th:first-child{padding-inline:.2em}
  th label{padding:.6em 0;gap:.25em}
  th:first-child{width:23%}
  thead th{font-size:12px;overflow-wrap:anywhere}
}
@media(forced-colors:active){label:has(:checked){text-decoration:underline}}
"""


def report(folder):
    groups = measurements(folder)
    default = "75" if "75" in groups else next(iter(groups))
    choices, styles, panels = [], [], []
    for size, layouts in groups.items():
        checked = " checked" if size == default else ""
        choices.append(f'<label><input type="radio" aria-label="{label(size)}" name="size" value="{size}"{checked}>{label(size)}</label>')
        styles.append(f'main:has([name=size][value="{size}"]:checked) #work-{size}{{display:block}}')
        panels.append(panel(folder, size, layouts))
    for layout in LAYOUTS:
        styles.append(f'section:has([value={layout}]:checked) .{layout}{{display:block}}')
    return PAGE + "\n".join(styles) + """
</style>
</head>
<body>
<main>
<header><h1>Session windows</h1><span>Vapor for Mac</span></header>
<fieldset><legend>Workload</legend>""" + "".join(choices) + "</fieldset>\n" + "\n".join(panels) + """
<footer>
<p>Use Tab to reach a group and arrow keys to switch choices.
<strong>Pair with Map</strong> shows two captures of the same sessions.</p>
<p>The replay counts fully visible cells through 160 sessions.
<strong>Project neighbors</strong> shows how many open sessions have a project peer directly above, below, left, or right.
The total includes only open sessions with a project peer.</p>
</footer>
</main>
</body>
</html>
"""


def choice_group(name, legend, options, default):
    choices = []
    for value, text in options:
        checked = " checked" if value == default else ""
        choices.append(f'<label><input type="radio" aria-label="{text}" name="{name}" '
                       f'value="{value}"{checked}>{text}</label>')
    return f'<fieldset><legend>{legend}</legend>{"".join(choices)}</fieldset>'


def model_panel(folder, data, count, width):
    rows, pictures = [], []
    columns = summaries = None
    for order, name in MODEL_ORDERS.items():
        key = f"{count}-{width}-{order}"
        row = data.pop(key, None)
        require(isinstance(row, dict) and set(row) == {"count", "columns", "summaries", *ADJACENCY})
        require(all(type(n) is int and 0 <= n <= count for n in row.values()))
        require(row["count"] == count and row["columns"] > 0 and row["nearest"] <= row["top3"])
        if columns is None:
            columns, summaries = row["columns"], row["summaries"]
        require((columns, summaries) == (row["columns"], row["summaries"]))
        path = folder / (key + ".png")
        require(not path.is_symlink() and path.is_file())
        with path.open("rb") as image:
            require(image.read(16) == b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")
            image.seek(-12, 2)
            require(image.read() == b"\x00\x00\x00\x00IEND\xae\x42\x60\x82")
        cells = "".join(f'<td>{row[metric]} of {count}</td>' for metric in ADJACENCY)
        rows.append(f'<tr class="{order}"><th scope="row">{name}</th>{cells}</tr>')
        pictures.append(
            f'<figure class="{order}"><figcaption>{name} <span>{width:,} × 780</span></figcaption>'
            f'<a href="{key}.png" aria-label="Open the full {name} capture">'
            f'<img src="{key}.png" width="{width}" height="780" '
            f'alt="{name}, {count} open sessions at {width:,} points"></a></figure>')
    heading = (f'{count} sessions · {columns} {"column" if columns == 1 else "columns"} · '
               f'{summaries} chapter {"summary" if summaries == 1 else "summaries"}')
    return (f'<section id="work-{count}-{width}" aria-labelledby="title-{count}-{width}">'
            f'<h2 id="title-{count}-{width}">{heading}</h2>'
            '<table><thead><tr><th scope="col">Order</th><th scope="col">Closest match</th>'
            '<th scope="col">Any of top three</th><th scope="col">Same project</th></tr></thead>'
            f'<tbody>{"".join(rows)}</tbody></table><div class="shots">{"".join(pictures)}</div></section>')


def model_report(folder):
    require(not folder.is_symlink() and not (folder / "index.html").is_symlink())
    data = read_counts(folder / "neighbors.json")
    choices = (
        choice_group("size", "Open sessions", [(n, str(n)) for n in MODEL_SIZES], 75),
        choice_group("width", "Window", MODEL_WIDTHS.items(), 1180),
        choice_group("against", "Compare the model with",
                     [(key, name) for key, name in MODEL_ORDERS.items() if key != "model"], "project"),
    )
    styles, panels = [], []
    for count in MODEL_SIZES:
        for width in MODEL_WIDTHS:
            styles.append(f'main:has([name=size][value="{count}"]:checked):has([name=width][value="{width}"]:checked)'
                          f' #work-{count}-{width}{{display:block}}')
            panels.append(model_panel(folder, data, count, width))
    require(not data)
    return PAGE.replace("<title>Session windows", "<title>Model comparison") + "\n".join(styles) + """
fieldset{display:inline-block;vertical-align:top;margin:16px 12px 10px 0}
td,th,th:first-child{padding:.45em .6em}
section table th:first-child{width:30%}
tr.model{color:var(--accent);background:var(--tint)}
.shots{grid-template-columns:repeat(2,minmax(0,1fr))}
figure.model,main:has([value=project]:checked) figure.project,
main:has([value=latest]:checked) figure.latest{display:block}
main:has([value=project]:checked) tr.project,main:has([value=latest]:checked) tr.latest{font-weight:700}
main:has([name=width][value="390"]:checked) .shots{max-width:796px;margin:auto}
main:has([name=width][value="390"]:checked) figure{max-width:390px}
figure a{display:block}
figure a:focus-visible{outline:3px solid var(--accent);outline-offset:3px}
@media(max-width:720px){
  .shots{grid-template-columns:minmax(0,1fr)}
  td,th,th:first-child{padding:.4em .2em;overflow-wrap:anywhere}
  fieldset{margin:10px 4px 4px 0}
}
</style>
</head>
<body>
<main>
<header><h1>Model comparison</h1><span>Vapor for Mac</span></header>
<p>Compare the same sessions in two orders. Open either capture at full size.</p>
""" + "".join(choices) + "\n" + "\n".join(panels) + """
<footer>
<p>Each count covers the whole grid, including sessions below the screen. Neighbors share an edge.
The same model ranks the closest matches for all three orders.</p>
<p>These measures show spatial grouping. They cannot tell how quickly someone recognizes a session.</p>
</footer>
</main>
</body>
</html>
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", action="store_true", help="Compare model orders using neighbors.json and 18 captures.")
    parser.add_argument("folder", type=Path, help="Replay output folder.")
    args = parser.parse_args()
    folder = args.folder
    try:
        html = model_report(folder) if args.model else report(folder)
    except (OSError, ValueError, RecursionError):
        if args.model:
            parser.error("expected matching counts in neighbors.json and 18 local PNG captures")
        parser.error("expected a readable comparison.json with matching replay counts")
    try:
        with tempfile.TemporaryDirectory(dir=folder) as temporary:
            path = Path(temporary) / "index.html"
            path.write_text(html, encoding="utf-8")
            path.chmod(0o600)
            path.replace(folder / "index.html")
    except OSError:
        parser.error("could not write index.html in the replay folder")


if __name__ == "__main__":
    main()
