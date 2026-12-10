#!/usr/bin/env python3
"""Build the tracked index: which GitHub issues and merged PRs carry which
open papercuts.

For every repo in the owners registry, plus the unowned repo, this lists
every issue in every state with its body and comments, and every merged pull
request with its body, through paged GraphQL, and greps the text locally for
each open papercut's 8-character `pc_` id prefix. The result maps a prefix to
every issue or merged PR that carries it -- consumers filter on `kind` and
`state` themselves (see dev_docs/designs/2026-09-07-triage-and-route.md §4.4).

Each entry's `kind` is "issue" or "pull_request". An issue's `state` is OPEN
or CLOSED; a pull request's is always MERGED, because only merged PRs are
listed: a merged PR that declares a papercut is the evidence
papercut_fixed.py resolves it on, for a PR opened with no tracking issue. An
open PR is not indexed; it is not evidence of a fix.

A PR declares the papercuts it fixes under a `Papercuts:` label in its body,
with ids full or 8-character. The label is matched in any case, after at
most three leading spaces and an optional list marker (`-`, `*`, `+`), with
optional bold or underline markup around it. These all count (shown indented
here, as a code block -- and so, in a PR body, none of these lines would):

    Papercuts: pc_1234abcd, pc_5678ef90
    - **Papercuts:** pc_1234abcd
    **Papercuts**: pc_1234abcd
    Papercuts:

    - pc_1234abcd -- the alpha widget breaks on save
    - pc_5678ef90

Ids are read from the label's own line and, when that line holds nothing
after the label, from the bullet lines under it. Blank lines and HTML
comments may come before the first bullet. Only bullets at the first bullet's indent are read: a
deeper bullet is a note about its parent, and a non-bullet line indented to
the bullet's text continues a wrapped bullet; neither is read, and the list
goes on. The list ends at a blank line, a non-bullet line indented short of
the bullet's text (markdown may start a heading or quote there), a bullet
shallower than the first, or a fence or an HTML comment at most three
spaces in (one indented to the bullet's text is a wrapped bullet's
continuation).

The list must sit where markdown would put it. Under a bulleted label, its
first bullet sits deeper than the label's own marker (a bullet at the
marker's indent is the next item of the outer list) and fewer than four
columns past the label's text. Under a plain label, which opens no
container, it sits at column 0 to 3 whatever the label's own indent. Four
or more columns past either point is indented code. Nothing else in the
body is read,
nor any comment, and a label inside a code block -- fenced (``` or ~~~) or
indented four or more spaces -- is not a declaration; it is an example. Nor
is one inside an HTML comment (a block opening `<!--` at the start of a
line, running to the line holding `-->`), which GitHub does not show. An
issue's whole text is grepped because an
issue exists to track its papercuts; a PR body quotes ids for every other
reason too -- an example in a tooling PR, a "not resolved by this PR" note.
The first run against the real repos found only such mentions, and a
full-body grep would have resolved three of them as `fixed` (design doc
§4.0).

There is no search pass. A full listing already carries every prefix a
consolidated id lives under (in a body or a comment), so there is nothing a
search call would find that the listing does not, and no rate limit to
manage.

Inputs:
  Open set  -- JSONL records from `papercut_open.py --json`, read from stdin
               by default, or from --open <file>. Each record's `id` (e.g.
               "pc_1234abcd...") supplies the 8-character prefix (the first 8
               hex characters after "pc_"). A record with no well-formed id
               is ignored.
  Registry  -- scripts/papercut_owners.py's load(), imported by path the same
               way papercut_owners.py imports papercut_config.py. The repos
               listed are every [owners.*].repo plus unowned.repo, deduped.

GitHub access goes through one seam, $PAPERCUT_GH_CMD (default "gh"), split
with shlex.split -- the same seam pattern as $PAPERCUT_APPEND_CMD. One
GraphQL listing call per distinct repo:

  <gh_cmd> api graphql --paginate --slurp \
      -F owner=<owner> -F name=<name> -f query=<QUERY>

and one more, with PR_QUERY in place of QUERY, for the repo's merged pull
requests.

`--slurp` makes gh print one JSON array holding every page's response. Each
query is paged on `pageInfo { hasNextPage endCursor }` through the
$endCursor variable, which gh's own --paginate follows automatically. The
collected node count is checked against `totalCount`: a mismatch is a hard
error naming the repo and both numbers, because a partial index is worse
than a failed one.

An issue's `comments.totalCount` can exceed the 100 comment nodes GraphQL
returns per issue; when it does, this fetches every comment for that issue
with a second, per-issue call through the same seam:

  <gh_cmd> api --paginate repos/<owner>/<name>/issues/<number>/comments

and uses those bodies instead of the truncated node list.

Requires Python 3.11+, same as papercut_owners.py and papercut_config.py
(though nothing here uses tomllib directly -- the registry loader does).

Usage:
  papercut_open.py --json | python3 papercut_tracked.py
  python3 papercut_tracked.py --open open.jsonl
"""

import argparse
import json
import os
import re
import shlex
import subprocess
import sys

PREFIX_RE = re.compile(r"pc_([0-9a-f]{8})")
PAPERCUTS_LINE_RE = re.compile(
    r"^(?P<indent> {0,3})(?P<marker>[-*+][ \t]+)?(?:\*\*|__)?papercuts(?:\*\*|__)?:(?:\*\*|__)?(?P<rest>.*)$",
    re.IGNORECASE,
)
BULLET_RE = re.compile(r"^([ \t]*)[-*+][ \t]+(.*)$")
BULLET_MARKER_RE = re.compile(r"^([ \t]*[-*+])([ \t]+)")
FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
COMMENT_RE = re.compile(r"^ {0,3}<!--")
OPEN_ID_RE = re.compile(r"^pc_([0-9a-f]{8})")

QUERY = """\
query($owner: String!, $name: String!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    issues(first: 100, after: $endCursor, states: [OPEN, CLOSED]) {
      totalCount
      pageInfo { hasNextPage endCursor }
      nodes {
        number
        state
        stateReason
        url
        title
        body
        labels(first: 100) { nodes { name } }
        comments(first: 100) { totalCount nodes { body } }
      }
    }
  }
}
"""

PR_QUERY = """\
query($owner: String!, $name: String!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequests(first: 100, after: $endCursor, states: [MERGED]) {
      totalCount
      pageInfo { hasNextPage endCursor }
      nodes {
        number
        url
        title
        body
        labels(first: 100) { nodes { name } }
      }
    }
  }
}
"""

_OWNERS_MODULE = None


def _owners_module():
    """Import papercut_owners.py from THIS file's directory, by path -- the
    same pattern papercut_owners.py itself uses for papercut_config.py."""
    global _OWNERS_MODULE
    if _OWNERS_MODULE is None:
        import importlib.util

        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "papercut_owners.py")
        spec = importlib.util.spec_from_file_location("papercut_owners", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _OWNERS_MODULE = module
    return _OWNERS_MODULE


def registered_repos(registry):
    """Every [owners.*].repo plus unowned.repo, deduped, order not
    significant (the caller sorts repos before use)."""
    repos = {owner["repo"] for owner in registry["owners"].values()}
    unowned_repo = registry.get("unowned", {}).get("repo")
    if unowned_repo:
        repos.add(unowned_repo)
    return repos


def load_open_prefixes(lines):
    """Return {8-char prefix: full_id} from JSONL open-set records. A record
    whose id does not start with "pc_" followed by 8 hex characters is
    ignored."""
    prefixes = {}
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except (ValueError, TypeError):
            continue
        if not isinstance(rec, dict):
            continue
        rec_id = rec.get("id")
        if not isinstance(rec_id, str):
            continue
        match = OPEN_ID_RE.match(rec_id)
        if not match:
            continue
        prefixes[f"pc_{match.group(1)}"] = rec_id
    return prefixes


def _gh_argv():
    gh_cmd = os.environ.get("PAPERCUT_GH_CMD", "gh")
    return shlex.split(gh_cmd)


def _stderr_tail(stderr, n=20):
    lines = stderr.splitlines()
    return "\n".join(lines[-n:])


class TrackedError(Exception):
    """A gh call failed, or a repo's listing was incomplete."""


def _run_gh(args):
    """Run a gh_argv + args subprocess. Returns stdout. Raises TrackedError
    (message already formatted for stderr) on a non-zero exit."""
    proc = subprocess.run(_gh_argv() + args, capture_output=True, text=True)
    if proc.returncode != 0:
        raise TrackedError(f"gh {' '.join(args[:2])} failed:\n{_stderr_tail(proc.stderr)}")
    return proc.stdout


def _parse_concatenated_json(text):
    """Parse one or more whitespace-separated top-level JSON values from
    text, flattening any that are lists into a single list. Handles both a
    single JSON array (one page) and several arrays back to back (gh
    --paginate on a REST list endpoint, without --slurp)."""
    text = text.strip()
    if not text:
        return []
    decoder = json.JSONDecoder()
    idx = 0
    values = []
    while idx < len(text):
        while idx < len(text) and text[idx].isspace():
            idx += 1
        if idx >= len(text):
            break
        obj, end = decoder.raw_decode(text, idx)
        values.append(obj)
        idx = end
    flat = []
    for value in values:
        if isinstance(value, list):
            flat.extend(value)
        else:
            flat.append(value)
    return flat


def _list_paged(owner, name, query, field, noun):
    """Run one paged GraphQL listing and return its nodes. `field` is the
    connection under `repository` (issues, pullRequests); `noun` names its
    items in the totalCount error. Raises TrackedError on a gh failure or a
    totalCount mismatch."""
    try:
        stdout = _run_gh(["api", "graphql", "--paginate", "--slurp", "-F", f"owner={owner}", "-F", f"name={name}", "-f", f"query={query}"])
    except TrackedError as exc:
        raise TrackedError(f"{owner}/{name}: {exc}") from None
    pages = json.loads(stdout)

    nodes = []
    total_count = None
    for page in pages:
        connection = page["data"]["repository"][field]
        if total_count is None:
            total_count = connection["totalCount"]
        nodes.extend(connection["nodes"])

    if total_count is not None and len(nodes) != total_count:
        raise TrackedError(f"{owner}/{name}: collected {len(nodes)} {noun}(s) but totalCount is {total_count}")

    return nodes


def list_repo_issues(owner, name):
    """Every issue in one repo, any state."""
    return _list_paged(owner, name, QUERY, "issues", "issue")


def list_repo_merged_prs(owner, name):
    """Every merged pull request in one repo."""
    return _list_paged(owner, name, PR_QUERY, "pullRequests", "merged pull request")


def fetch_all_comments(owner, name, number):
    """Fetch every comment body for one issue via the REST endpoint, for an
    issue whose comments.totalCount exceeds the GraphQL node cap."""
    try:
        stdout = _run_gh(["api", "--paginate", f"repos/{owner}/{name}/issues/{number}/comments"])
    except TrackedError as exc:
        raise TrackedError(f"{owner}/{name}#{number}: {exc}") from None
    comments = _parse_concatenated_json(stdout)
    return [c.get("body") or "" for c in comments if isinstance(c, dict)]


def _extract_prefixes(text, open_prefixes):
    return {f"pc_{m}" for m in PREFIX_RE.findall(text or "")} & open_prefixes.keys()


def _width(line):
    """The column a line's text starts at, tabs expanded to stops of 4."""
    expanded = line.expandtabs(4)
    return len(expanded) - len(expanded.lstrip())


def _text_col(line):
    """The column a bullet line's text starts at, as CommonMark sets a list
    item's content column: after the marker and the spaces following it, or
    one column past the marker when five or more spaces follow (the text is
    then indented code inside the item)."""
    match = BULLET_MARKER_RE.match(line)
    marker_end = len(match.group(1).expandtabs(4))
    gap = len((match.group(1) + match.group(2)).expandtabs(4)) - marker_end
    return marker_end + (1 if gap >= 5 else gap)


def declared_papercuts(body):
    """The declared text of a PR body, joined -- the only part of a PR body
    the index reads: what follows each `Papercuts:` label outside a fenced
    code block, and, under a bare label, its bullet list (module docstring).

    Fences follow CommonMark's closing rule: a fence closes only on a line of
    the same character, at least as long as the opener, with nothing after it.
    An unclosed fence runs to the end of the body, which errs toward not
    resolving. A line that starts with ``` but has another backtick after it
    is an inline code span, not a fence, as CommonMark has it.

    An HTML comment block follows CommonMark too: it opens on a line starting
    `<!--` (outside a fence) and closes on the first line holding `-->`, the
    opening line included; nothing in it is read. An unclosed one, like an
    unclosed fence, runs to the end of the body."""
    declared = []
    fence = None
    comment = False
    # None: not under a label; "await": a bare label, its list not begun;
    # "list": inside the list under a bare label, at width list_indent.
    under = None
    list_indent = 0
    # Under a bare label, its list's first bullet must be indented more than
    # list_floor (the label's marker, or -1 for a plain label) and less than
    # list_ceiling (four columns past the label's text: indented code).
    list_floor = list_ceiling = 0
    # The column the last list bullet's text starts at: a wrapped line
    # continues that bullet only when indented at least this far.
    text_col = 0
    for line in (body or "").splitlines():
        if comment:
            comment = "-->" not in line
            continue
        if fence is None and COMMENT_RE.match(line):
            comment = "-->" not in line[line.index("<!--") + 4 :]
            # Between a bare label and its first bullet, a comment (a
            # template's guidance) is invisible and the label still waits;
            # inside the list, it ends it.
            if under != "await":
                under = None
            continue
        opener = FENCE_RE.match(line)
        if opener and opener.group(1)[0] == "`" and "`" in line[opener.end() :]:
            opener = None
        if fence is not None:
            if opener and opener.group(1)[0] == fence[0] and len(opener.group(1)) >= len(fence) and not line[opener.end() :].strip():
                fence = None
            continue
        if opener:
            fence = opener.group(1)
            under = None
            continue
        if under == "list" and line.strip() and not BULLET_RE.match(line) and _width(line) > list_indent:
            # Indented to the last bullet's text, the line continues that
            # bullet: not read, the list goes on. Short of it, markdown may
            # end the list there (a heading, a quote), so end it, and read
            # nothing from the line either way.
            if _width(line) < text_col:
                under = None
            continue
        label = PAPERCUTS_LINE_RE.match(line)
        if label:
            rest = label.group("rest")
            declared.append(rest)
            under = None if rest.strip() else "await"
            marker = label.group("marker")
            list_floor = len(label.group("indent")) if marker else -1
            # A plain label opens no container, so its list's bullets sit at
            # columns 0-3 whatever its own indent; a bulleted label's sit
            # under its text. Tabs expand from the line's start.
            list_ceiling = (len((label.group("indent") + marker).expandtabs(4)) if marker else 0) + 4
            continue
        if under is not None:
            bullet = BULLET_RE.match(line)
            if bullet:
                indent = len(bullet.group(1).expandtabs(4))
                if under == "await":
                    if not list_floor < indent < list_ceiling:
                        under = None
                        continue
                    under, list_indent = "list", indent
                if indent == list_indent:
                    declared.append(bullet.group(2))
                    text_col = _text_col(line)
                elif indent < list_indent:
                    under = None
            elif not line.strip() and under == "await":
                pass
            else:
                under = None
    return "\n".join(declared)


def build_index(repos, open_prefixes):
    """Returns (index, calls) where index is {prefix: [entry, ...]} and calls
    is {"list": n, "comments": n, "pr_list": n}."""
    raw_index = {}
    calls_list = 0
    calls_comments = 0
    calls_pr_list = 0

    for repo in sorted(repos):
        owner, name = repo.split("/", 1)
        nodes = list_repo_issues(owner, name)
        calls_list += 1

        for issue in nodes:
            body_hits = _extract_prefixes(issue.get("body"), open_prefixes)

            comments = issue.get("comments") or {}
            comment_nodes = comments.get("nodes") or []
            comments_total = comments.get("totalCount") or 0
            if comments_total > len(comment_nodes):
                comment_bodies = fetch_all_comments(owner, name, issue["number"])
                calls_comments += 1
            else:
                comment_bodies = [c.get("body") for c in comment_nodes]

            comment_hits = set()
            for body in comment_bodies:
                comment_hits |= _extract_prefixes(body, open_prefixes)
            comment_hits -= body_hits

            labels = [n["name"] for n in (issue.get("labels") or {}).get("nodes") or []]

            for prefix, source in [(p, "body") for p in body_hits] + [(p, "comment") for p in comment_hits]:
                entry = {
                    "kind": "issue",
                    "repo": repo,
                    "number": issue["number"],
                    "url": issue["url"],
                    "state": issue["state"],
                    "state_reason": issue.get("stateReason"),
                    "labels": labels,
                    "full_id": open_prefixes[prefix],
                    "source": source,
                }
                raw_index.setdefault(prefix, []).append(entry)

        prs = list_repo_merged_prs(owner, name)
        calls_pr_list += 1

        for pr in prs:
            labels = [n["name"] for n in (pr.get("labels") or {}).get("nodes") or []]
            for prefix in _extract_prefixes(declared_papercuts(pr.get("body")), open_prefixes):
                raw_index.setdefault(prefix, []).append(
                    {
                        "kind": "pull_request",
                        "repo": repo,
                        "number": pr["number"],
                        "url": pr["url"],
                        "state": "MERGED",
                        "state_reason": None,
                        "labels": labels,
                        "full_id": open_prefixes[prefix],
                        "source": "papercuts_line",
                    }
                )

    for entries in raw_index.values():
        entries.sort(key=lambda e: (e["repo"], e["number"]))

    index = {prefix: raw_index[prefix] for prefix in sorted(raw_index)}
    return index, {"list": calls_list, "comments": calls_comments, "pr_list": calls_pr_list}


def main():
    if sys.version_info < (3, 11):
        found = ".".join(str(part) for part in sys.version_info[:3])
        print(
            f"papercut_tracked.py: Python 3.11 or newer is required; this python3 is {found}",
            file=sys.stderr,
        )
        return 2

    parser = argparse.ArgumentParser(description="Build the tracked index across registered repos.")
    parser.add_argument("--open", metavar="FILE", help="open-set JSONL file (default: stdin)")
    args = parser.parse_args()

    if args.open:
        with open(args.open, "r", encoding="utf-8") as f:
            open_prefixes = load_open_prefixes(f)
    else:
        open_prefixes = load_open_prefixes(sys.stdin)

    owners = _owners_module()
    try:
        registry = owners.load()
    except owners.OwnersError as exc:
        print(f"papercut_tracked.py: {exc}", file=sys.stderr)
        return 2

    repos = registered_repos(registry)

    try:
        index, calls = build_index(repos, open_prefixes)
    except TrackedError as exc:
        print(f"papercut_tracked.py: {exc}", file=sys.stderr)
        return 1

    print(json.dumps({"index": index, "calls": calls}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
