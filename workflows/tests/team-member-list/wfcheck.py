#!/usr/bin/env python3
"""Helper for the team-member-list tests. Standard library only.

Subcommands:
  json  <file.yml>                 print the file as JSON (small YAML parser)
  run   <file.yml> <step>          print the run: body of a step (step id or name)
  static <wf.yml> <test.yml> <doc.md> [<CODEOWNERS>]
                                   static checks, one "PASS|FAIL <name>" line each
  output <GITHUB_OUTPUT file>      parse a file of the runner output form, print JSON
  docblock <doc.md> <marker>       print the first ```yaml block that holds <marker>

The YAML parser handles the subset that GitHub workflow files of
team-member-list use: block maps, block lists, plain and quoted scalars, {} and simple
[a, b] flow forms, literal blocks (| and |-), comments. It is not a general
YAML parser. cases.sh compares its result with Ruby YAML when Ruby exists.
"""
import json
import re
import sys

KEY_RE = re.compile(r'^([A-Za-z0-9_.\-/$]+|"[^"]*"|\'[^\']*\'):(?:\s+(.*))?$')


def _indent(s):
    return len(s) - len(s.lstrip(' '))


def _is_skip(s):
    t = s.strip()
    return t == '' or t.startswith('#')


def _scalar(v):
    v = v.strip()
    if v == '':
        return None
    if v.startswith("'"):
        end = 1
        out = ''
        while end < len(v):
            if v[end] == "'":
                if end + 1 < len(v) and v[end + 1] == "'":
                    out += "'"
                    end += 2
                    continue
                return out
            out += v[end]
            end += 1
        raise ValueError('open single quote: ' + v)
    if v.startswith('"'):
        m = re.match(r'"((?:[^"\\]|\\.)*)"', v)
        if not m:
            raise ValueError('open double quote: ' + v)
        return json.loads('"' + m.group(1) + '"')
    # plain scalar: cut a trailing comment
    m = re.search(r'\s#', v)
    if m:
        v = v[:m.start()].rstrip()
    if v == '{}':
        return {}
    if v == '[]':
        return []
    if v.startswith('[') and v.endswith(']'):
        return [_scalar(x) for x in v[1:-1].split(',')]
    if v in ('true', 'false'):
        return v == 'true'
    if re.fullmatch(r'-?[0-9]+', v):
        return int(v)
    if v in ('null', '~'):
        return None
    return v


def _literal(lines, i, parent_indent, header):
    keep = header.strip()
    out = []
    content_indent = None
    while i < len(lines):
        s = lines[i]
        if s.strip() == '':
            out.append('')
            i += 1
            continue
        ind = _indent(s)
        if ind <= parent_indent:
            break
        if content_indent is None:
            content_indent = ind
        if ind < content_indent:
            break
        out.append(s[content_indent:])
        i += 1
    while out and out[-1] == '':
        out.pop()
    text = '\n'.join(out)
    if keep == '|':
        text += '\n'
    elif keep != '|-':
        raise ValueError('block form not handled: ' + header)
    return text, i


def _block(lines, i, indent):
    while i < len(lines) and _is_skip(lines[i]):
        i += 1
    if i >= len(lines):
        return None, i
    s = lines[i]
    if s[indent:].startswith('- ') or s[indent:] == '-':
        return _seq(lines, i, indent)
    return _map(lines, i, indent)


def _seq(lines, i, indent):
    out = []
    while i < len(lines):
        if _is_skip(lines[i]):
            i += 1
            continue
        s = lines[i]
        ind = _indent(s)
        if ind < indent:
            break
        if ind != indent or not s[indent:].startswith('-'):
            raise ValueError('bad list line %d: %s' % (i + 1, s))
        rest = s[indent + 2:]
        if KEY_RE.match(rest.strip()):
            lines[i] = ' ' * (indent + 2) + rest
            val, i = _map(lines, i, indent + 2)
        else:
            val = _scalar(rest)
            i += 1
        out.append(val)
    return out, i


def _map(lines, i, indent):
    out = {}
    while i < len(lines):
        if _is_skip(lines[i]):
            i += 1
            continue
        s = lines[i]
        ind = _indent(s)
        if ind < indent:
            break
        if ind > indent:
            raise ValueError('bad indent at line %d: %s' % (i + 1, s))
        if s[indent:].startswith('- '):
            break
        m = KEY_RE.match(s.strip())
        if not m:
            raise ValueError('not a key at line %d: %s' % (i + 1, s))
        key = m.group(1).strip('"\'')
        val = m.group(2) or ''
        i += 1
        if val.strip() in ('|', '|-'):
            out[key], i = _literal(lines, i, indent, val)
        elif _scalar(val) is None and not val.strip().startswith(('"', "'")):
            j = i
            while j < len(lines) and _is_skip(lines[j]):
                j += 1
            if j < len(lines) and (_indent(lines[j]) > indent or
                                   (_indent(lines[j]) == indent and lines[j][indent:].startswith('- '))):
                out[key], i = _block(lines, j, _indent(lines[j]))
            else:
                out[key] = None
        else:
            out[key] = _scalar(val)
    return out, i


def parse(text):
    lines = text.split('\n')
    lines = [l.rstrip('\r') for l in lines]
    if any('\t' in l[:_indent(l) + 1] for l in lines if l.strip()):
        raise ValueError('tab in indent')
    val, i = _block(lines, 0, 0)
    while i < len(lines) and _is_skip(lines[i]):
        i += 1
    if i != len(lines):
        raise ValueError('not parsed from line %d' % (i + 1))
    return val


def load(path):
    with open(path, encoding='utf-8') as f:
        return parse(f.read())


def steps_of(wf):
    for jname, job in (wf.get('jobs') or {}).items():
        for st in job.get('steps') or []:
            yield jname, st


def find_step(wf, ref):
    for _, st in steps_of(wf):
        if st.get('id') == ref or st.get('name') == ref:
            return st
    raise SystemExit('step not found: ' + ref)


# ---------------------------------------------------------------- static
RESULTS = []


def check(name, ok, why=''):
    RESULTS.append((name, bool(ok), why))


def static(wf_path, test_path, doc_path, owners_path=None):
    wf_text = open(wf_path, encoding='utf-8').read()
    wf = parse(wf_text)
    tc = load(test_path)
    doc = open(doc_path, encoding='utf-8').read()

    on = wf.get('on')
    check('S01 shared workflow: trigger is workflow_call only',
          isinstance(on, dict) and list(on.keys()) == ['workflow_call'], repr(on and list(on)))
    code_lines = [l for l in wf_text.split('\n') if not l.strip().startswith('#')]
    check('S02 shared workflow: no pull_request_target outside comments',
          not any('pull_request_target' in l for l in code_lines))
    check('S03 shared workflow: top-level permissions is {}', wf.get('permissions') == {},
          repr(wf.get('permissions')))
    jobs = wf.get('jobs') or {}
    check('S04 shared workflow: one job', len(jobs) == 1, repr(list(jobs)))
    job = jobs.get('list') or {}
    check('S05 shared workflow: job permissions are id-token: write only',
          job.get('permissions') == {'id-token': 'write'}, repr(job.get('permissions')))

    uses = [(st.get('name'), st.get('uses')) for _, st in steps_of(wf) if st.get('uses')]
    raw_uses = re.findall(r'^\s*(?:-\s*)?uses:\s*(\S+)', wf_text, re.M)
    bad = [u for u in raw_uses if not re.fullmatch(r'[^@\s]+@[0-9a-f]{40}', u)]
    check('S06 shared workflow: every uses: is pinned to a 40-hex commit', raw_uses and not bad, repr(bad))
    check('S07 shared workflow: no checkout, artifact, cache or job summary',
          not re.search(r'actions/checkout|upload-artifact|actions/cache|GITHUB_STEP_SUMMARY', wf_text))

    runs = [(st.get('name'), st['run']) for _, st in steps_of(wf) if 'run' in st]
    runs_tc = [(st.get('name'), st['run']) for _, st in steps_of(tc) if 'run' in st]
    expr = [n for n, r in runs + runs_tc if '${{' in r]
    check('S08 both workflows: no ${{ }} inside any run: body', not expr, repr(expr))
    xt = [n for n, r in runs if re.search(r'set\s+-[a-z]*x|set\s+-o\s+xtrace|\bbash\s+-x', r)]
    check('S09 shared workflow: no set -x or xtrace', not xt, repr(xt))
    verbose = [n for n, r in runs if re.search(r'curl[^\n]*\s(-v|--verbose|--trace)', r)]
    check('S10 shared workflow: no curl -v or --trace', not verbose, repr(verbose))
    shells = [n for _, st in steps_of(wf) if 'run' in st for n in [st.get('name')] if st.get('shell') != 'bash']
    check('S11 shared workflow: every run step sets shell: bash', not shells, repr(shells))

    wc = on.get('workflow_call') if isinstance(on, dict) else {}
    ins = (wc or {}).get('inputs') or {}
    outs = (wc or {}).get('outputs') or {}
    check('S12 workflow_call: one input teams, type string, required',
          list(ins) == ['teams'] and ins['teams'].get('type') == 'string' and ins['teams'].get('required') is True,
          repr(ins))
    check('S13 workflow_call: no secrets: block', 'secrets' not in (wc or {}))
    exp_outs = {'teams': '${{ jobs.list.outputs.teams }}', 'refused_count': '${{ jobs.list.outputs.refused_count }}'}
    check('S14 workflow_call outputs map to jobs.list.outputs',
          {k: v.get('value') for k, v in outs.items()} == exp_outs, repr(outs))
    jo = job.get('outputs') or {}
    check('S15 job outputs map to steps.finish.outputs',
          jo == {'teams': '${{ steps.finish.outputs.teams }}', 'refused_count': '${{ steps.finish.outputs.refused_count }}'},
          repr(jo))
    ids = [st.get('id') for _, st in steps_of(wf)]
    check('S16 step ids guard, vault, collect, finish exist in this order',
          [i for i in ids if i] == ['guard', 'vault', 'collect', 'finish'], repr(ids))
    fin = find_step(wf, 'finish')
    check('S17 finish step writes teams= and refused_count= to GITHUB_OUTPUT',
          'teams=' in fin['run'] and 'refused_count=' in fin['run'] and 'GITHUB_OUTPUT' in fin['run'])
    check('S18 finish step: if: always() and reads steps.collect.outcome',
          fin.get('if') == 'always()' and (fin.get('env') or {}).get('COLLECT') == '${{ steps.collect.outcome }}')
    rev = find_step(wf, 'Revoke token')
    check('S19 revoke step: if starts with always() and needs a token',
          str(rev.get('if', '')).startswith('always()') and "steps.vault.outputs.token != ''" in str(rev.get('if')),
          repr(rev.get('if')))
    names = [st.get('name') for _, st in steps_of(wf)]
    check('S20 revoke step runs before the finish step',
          names.index('Revoke token') < names.index('Write outputs'), repr(names))
    g = find_step(wf, 'guard')
    check('S21 guard env: TEAMS from inputs.teams, OWNER and EVENT_NAME from github context',
          (g.get('env') or {}) == {'OWNER': '${{ github.repository_owner }}',
                                   'EVENT_NAME': '${{ github.event_name }}', 'TEAMS': '${{ inputs.teams }}'},
          repr(g.get('env')))
    c = find_step(wf, 'collect')
    check('S22 read step env: GH_TOKEN from steps.vault.outputs.token, ORG fixed',
          (c.get('env') or {}) == {'GH_TOKEN': '${{ steps.vault.outputs.token }}', 'ORG': 'tenstorrent'},
          repr(c.get('env')))
    v = find_step(wf, 'vault')
    check('S23 vault step: role is team-member-list and github-token is team-members-read',
          (v.get('with') or {}) == {'role': 'team-member-list', 'github-token': 'team-members-read'}, repr(v.get('with')))
    tok = [n for n, r in runs if re.search(r'echo[^\n]*GH_TOKEN|printf[^\n]*GH_TOKEN[^\n]*>>', r)
           and 'Authorization' not in r.split('GH_TOKEN')[0][-80:]]
    check('S24 token is never echoed and never written to a file of the runner',
          not tok and not re.search(r'GH_TOKEN[^\n]*(GITHUB_OUTPUT|GITHUB_ENV)', wf_text), repr(tok))
    argv_tok = [n for n, r in runs if re.search(r'Authorization: Bearer \$GH_TOKEN|-u\s+[^\n]*GH_TOKEN|\?access_token', r)]
    tok_lines = [l.strip() for _, r in runs for l in r.split('\n') if 'GH_TOKEN' in l]
    odd = [l for l in tok_lines if l not in (
        '[ -n "$GH_TOKEN" ] || fail "The token is empty."',
        "-H @<(printf 'Authorization: Bearer %s\\n' \"$GH_TOKEN\") \\")]
    check('S25 token used only in an emptiness test and in -H @<(printf ...), never in argv',
          not argv_tok and not odd and tok_lines, repr(argv_tok + odd))
    check('S26 curl never follows redirects (-L)', not any(re.search(r'curl[^\n]*\s-L\b|--location', r) for _, r in runs))
    check('S27 job has timeout-minutes', isinstance(job.get('timeout-minutes'), int))

    # ---- test caller
    check('T01 test caller: trigger is workflow_dispatch only', list((tc.get('on') or {}).keys()) == ['workflow_dispatch'])
    check('T02 test caller: top-level permissions is {}', tc.get('permissions') == {})
    tj = tc.get('jobs') or {}
    tl = tj.get('list') or {}
    check('T03 test caller: calling job gives id-token: write only', tl.get('permissions') == {'id-token': 'write'})
    check('T04 test caller: calling job uses the local shared workflow',
          tl.get('uses') == './.github/workflows/team-member-list.yml', repr(tl.get('uses')))
    check('T05 test caller: with.teams comes from inputs.teams',
          (tl.get('with') or {}) == {'teams': '${{ inputs.teams }}'})
    rp = tj.get('report') or {}
    check('T06 test caller: report needs list, permissions {}', rp.get('needs') == 'list' and rp.get('permissions') == {})
    rs = rp.get('steps') or []
    check('T07 test caller: empty-output check uses needs.list.outputs.teams == \'\'',
          any(s.get('if') == "needs.list.outputs.teams == ''" for s in rs))
    envs = [s.get('env') or {} for s in rs]
    check('T08 test caller: no step takes the teams output in',
          not any('outputs.teams' in json.dumps(e) for e in envs))
    tci = ((tc.get('on') or {}).get('workflow_dispatch') or {}).get('inputs') or {}
    check('T09 test caller: input teams is string and required',
          (tci.get('teams') or {}).get('type') == 'string' and (tci.get('teams') or {}).get('required') is True)

    # ---- documentation against code
    msgs = []
    for _, r in runs:
        msgs += re.findall(r'fail "([^"]*)"', r)
    caps = {}
    for _, r in runs:
        for k, val in re.findall(r'^\s*(team_cap|total_cap)=(\d+)\s*$', r, re.M):
            caps[k] = val
    norm = []
    for mm in msgs:
        mm = mm.replace('$team_cap', caps.get('team_cap', '?')).replace('$total_cap', caps.get('total_cap', '?'))
        mm = mm.replace('$code', '<code>').replace('$1', '<message>')
        norm.append(mm)
    norm = [x for x in norm if x != '<message>']
    missing = [x for x in norm if ('`' + x + '`') not in doc]
    check('D01 every fail message of the workflow is in the doc word for word', norm and not missing, repr(missing))
    fail_sec = doc.split('## Failures', 1)[1].split('\n## ', 1)[0] if '## Failures' in doc else ''
    doc_msgs = re.findall(r'`([A-Z][^`]*\.)`', fail_sec)
    extra = [x for x in doc_msgs if x not in norm]
    check('D02 every message in the doc Failures table exists in the workflow', doc_msgs and not extra, repr(extra))
    gcase = re.search(r'case "\$EVENT_NAME" in\s*\n\s*([^)]*)\)', g['run'])
    evs = sorted(x.strip() for x in gcase.group(1).split('|')) if gcase else []
    ev_sec = doc.split('## Events', 1)[1].split('\n## ', 1)[0] if '## Events' in doc else ''
    doc_yes = []
    for row in ev_sec.split('\n'):
        cells = [x.strip() for x in row.strip().strip('|').split('|')]
        if len(cells) >= 2 and cells[1] == 'Yes':
            doc_yes += re.findall(r'`([a-z_]+)`', cells[0])
    check('D03 allowed events in the guard equal the "Yes" events of the doc',
          evs == sorted(doc_yes) == ['issue_comment', 'workflow_dispatch', 'workflow_run'], repr((evs, doc_yes)))
    gre = re.search(r'test\("\\\\A(.*?)\\\\z"\)', g['run'])
    check('D04 slug pattern of the doc equals the guard pattern',
          gre and ('`^' + gre.group(1) + '$`') in doc, repr(gre and gre.group(1)))
    lim40 = re.search(r'\[ "\$n" -le (\d+) \]', g['run'])
    check('D05 limits in the doc equal the code (40, 500, 2000)',
          lim40 and caps and ('Limits: %s teams, %s members for each team, %s members in total.'
                              % (lim40.group(1), caps.get('team_cap'), caps.get('total_cap'))) in doc.replace('\n', ' ').replace('  ', ' '),
          repr((lim40 and lim40.group(1), caps)))
    check('D06 doc names the input teams and the outputs teams and refused_count',
          '| `teams` | yes |' in doc and '| `teams` | A JSON array' in doc and '| `refused_count` |' in doc)
    check('D07 doc says the organization is fixed and only tenstorrent repositories can call',
          'The organization is always `tenstorrent`.' in doc and 'Only repositories of `tenstorrent` can call this workflow.' in doc)

    if owners_path:
        rules = []
        for line in open(owners_path, encoding='utf-8'):
            line = line.split('#', 1)[0].strip()
            if line:
                parts = line.split()
                rules.append((parts[0], parts[1:]))

        def owned(path):
            hit = None
            for pat, own in rules:
                # Subset of the CODEOWNERS form: '*', '/path', '/dir/', 'name'.
                if pat == '*':
                    rx = '.*'
                elif pat.startswith('/'):
                    rx = '^' + re.escape(pat[1:].rstrip('/')).replace(r'\*', '[^/]*') + '(/|$)'
                else:
                    rx = '(^|/)' + re.escape(pat.rstrip('/')).replace(r'\*', '[^/]*') + '(/|$)'
                if re.search(rx, path):
                    hit = own
            return hit
        new = ['.github/workflows/team-member-list.yml', '.github/workflows/team-member-list-test.yml',
               '.github/workflows/team-member-list-offline-test.yml', 'workflows/team-member-list.md',
               'workflows/tests/team-member-list/cases.sh']
        un = [p for p in new if not owned(p)]
        check('C01 CODEOWNERS has an owner for each new file', not un, 'no owner: ' + repr(un))
        check('C02 CODEOWNERS has the line for the tests folder workflows/tests/team-member-list/',
              any(pat == '/workflows/tests/team-member-list/' and own for pat, own in rules),
              'line missing')

    for name, ok, why in RESULTS:
        print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else '  [' + why + ']'))
    return 0 if all(ok for _, ok, _ in RESULTS) else 1


def parse_output(path):
    data = open(path, encoding='utf-8', newline='').read()
    lines = data.split('\n')
    if lines and lines[-1] == '':
        lines.pop()
    res = {}
    i = 0
    while i < len(lines):
        line = lines[i]
        if '<<' in line and ('=' not in line or line.index('<<') < line.index('=')):
            k, d = line.split('<<', 1)
            j = i + 1
            val = []
            while j < len(lines) and lines[j] != d:
                val.append(lines[j])
                j += 1
            if j >= len(lines):
                raise SystemExit('unterminated delimiter')
            res.setdefault(k, []).append('\n'.join(val))
            i = j + 1
        elif '=' in line:
            k, v = line.split('=', 1)
            res.setdefault(k, []).append(v)
            i += 1
        else:
            raise SystemExit('bad output line %d' % (i + 1))
    print(json.dumps({'keys': res, 'lines': len(lines)}))


def doc_block(path, marker):
    doc = open(path, encoding='utf-8').read()
    for m in re.finditer(r'```yaml\n(.*?)```', doc, re.S):
        if marker in m.group(1):
            sys.stdout.write(m.group(1))
            return
    raise SystemExit('no yaml block with ' + marker)


def main(argv):
    cmd = argv[1]
    if cmd == 'json':
        print(json.dumps(load(argv[2]), sort_keys=True))
    elif cmd == 'jsontext':
        print(json.dumps(parse(sys.stdin.read()), sort_keys=True))
    elif cmd == 'run':
        sys.stdout.write(find_step(load(argv[2]), argv[3])['run'])
    elif cmd == 'runtext':
        sys.stdout.write(find_step(parse(sys.stdin.read()), argv[2])['run'])
    elif cmd == 'static':
        return static(*argv[2:])
    elif cmd == 'output':
        parse_output(argv[2])
    elif cmd == 'docblock':
        doc_block(argv[2], argv[3])
    else:
        raise SystemExit('unknown command')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
